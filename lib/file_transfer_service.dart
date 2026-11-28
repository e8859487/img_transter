import 'dart:async';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:intl/intl.dart';

import 'photo_metadata.dart';
import 'trash.dart';

/// 掃描時略過的系統資料夾（不分大小寫）。轉移監控和找重複檔案共用。
const skippedDirNames = {
  r'$recycle.bin',
  'system volume information',
  '_duplicates',
};

/// 遞迴列出資料夾內的檔案（包含子資料夾，例如 DCIM/100APPLE）。
///
/// 略過：隱藏檔案與資料夾、系統資料夾、[skipDir] 回傳 true 的資料夾。
/// 無法讀取的資料夾只透過 [onError] 回報，不會中斷整個掃描。
Stream<File> walkFiles(
  Directory dir, {
  bool Function(String path)? skipDir,
  void Function(String message)? onError,
}) async* {
  final List<FileSystemEntity> entries;
  try {
    entries = await dir.list(followLinks: false).toList();
  } catch (e) {
    onError?.call('無法讀取資料夾 ${dir.path}: $e');
    return;
  }
  final subDirs = <Directory>[];
  for (final entity in entries) {
    final name = p.basename(entity.path);
    if (name.startsWith('.')) continue;
    if (entity is File) {
      yield entity;
    } else if (entity is Directory) {
      if (skippedDirNames.contains(name.toLowerCase())) continue;
      if (skipDir != null && skipDir(entity.path)) continue;
      subDirs.add(entity);
    }
  }
  for (final sub in subDirs) {
    yield* walkFiles(sub, skipDir: skipDir, onError: onError);
  }
}

class FileTransferService {
  FileTransferService({TrashFunction? trash}) : _trash = trash ?? moveToTrash;

  /// 移到垃圾桶的函式（測試可注入）。
  final TrashFunction _trash;

  /// Max tasks in queue at any time.
  static const int _maxQueueSize = 30;

  /// Number of concurrent transfer workers.
  static const int _concurrency = 3;

  Timer? _timer;
  String? _targetPath;
  final Map<String, int> _previousSizes = {};

  /// Task queue for worker pool
  final List<_TransferTask> _taskQueue = [];
  bool _poolActive = false;
  bool _paused = false;

  /// Tracks paths already queued or transferred to avoid duplicates.
  final Set<String> _transferredPaths = {};
  final Set<String> _queuedPaths = {};

  /// 原況照片配對：照片轉移時記下拍攝時間，讓同名影片放到同一個月份。
  final Map<String, DateTime> _pairDates = {};

  /// 正在寫入中的目標路徑。
  final Set<String> _reservedDest = {};

  // --- Callbacks ---

  void Function(String message)? onLog;
  void Function(String sourcePath)? onFileTransferred;
  void Function(String? fileName, double progress)? onTransferProgress;

  /// Parameters: queueSize, remainingFiles (in source, not yet transferred)
  void Function(int queueSize, int remainingFiles)? onQueueStatus;

  /// 轉移並驗證成功：目標檔的路徑、大小、修改時間（毫秒）、SHA-256，用來寫進 hash 索引。
  void Function(String destPath, int size, int mtime, String sha256)?
  onFileVerified;

  void start({
    required String sourcePath,
    required String targetPath,
    required bool deleteAfterTransfer,
    Duration scanInterval = const Duration(seconds: 2),
  }) {
    stop();
    _previousSizes.clear();
    _paused = false;
    _targetPath = targetPath;
    _log('開始監控: $sourcePath');

    _startWorkerPool(
      targetPath: targetPath,
      deleteAfterTransfer: deleteAfterTransfer,
    );

    _timer = Timer.periodic(scanInterval, (_) {
      _scan(sourcePath: sourcePath);
    });
  }

  void pause() {
    _paused = true;
    _log('已暫停');
  }

  void resume() {
    _paused = false;
    _log('已恢復');
  }

  bool get isPaused => _paused;

  void _startWorkerPool({
    required String targetPath,
    required bool deleteAfterTransfer,
  }) {
    _stopWorkerPool();
    _poolActive = true;

    for (var i = 0; i < _concurrency; i++) {
      _workerLoop(
        workerId: i + 1,
        targetPath: targetPath,
        deleteAfterTransfer: deleteAfterTransfer,
      );
    }

    _log('已啟動 $_concurrency 個 worker');
  }

  Future<void> _workerLoop({
    required int workerId,
    required String targetPath,
    required bool deleteAfterTransfer,
  }) async {
    while (_poolActive) {
      if (_paused || _taskQueue.isEmpty) {
        await Future.delayed(const Duration(milliseconds: 100));
        continue;
      }

      final task = _taskQueue.removeAt(0);
      onQueueStatus?.call(_taskQueue.length, -1);

      try {
        await _transferFile(
          file: task.file,
          targetPath: targetPath,
          deleteAfterTransfer: deleteAfterTransfer,
          workerId: workerId,
        ).timeout(const Duration(minutes: 5));
      } on TimeoutException {
        _log('[W$workerId] 逾時 (5分鐘)，跳過: ${p.basename(task.file.path)}');
        _queuedPaths.remove(task.file.path);
        onTransferProgress?.call(null, 0.0);
      }
    }
  }

  void _stopWorkerPool() {
    _poolActive = false;
    _taskQueue.clear();
    _queuedPaths.clear();
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _stopWorkerPool();
    _previousSizes.clear();
    _pairDates.clear();
    _paused = false;
  }

  bool get isRunning => _timer != null;

  List<String> get transferredPaths => _transferredPaths.toList();

  void clearTransferredPaths() {
    _transferredPaths.clear();
  }

  Future<void> _scan({required String sourcePath}) async {
    if (_paused) return;
    if (_taskQueue.length >= _maxQueueSize) return;

    final sourceDir = Directory(sourcePath);
    if (!await sourceDir.exists()) return;

    final currentFiles = <String, int>{};
    int remainingCount = 0;

    try {
      await for (final entity in _walk(sourceDir)) {
        if (!isMediaPath(entity.path)) continue;
        if (_transferredPaths.contains(entity.path)) continue;

        remainingCount++;

        if (_queuedPaths.contains(entity.path)) continue;

        try {
          final size = await entity.length();
          currentFiles[entity.path] = size;

          if (size > 0 &&
              _previousSizes.containsKey(entity.path) &&
              _previousSizes[entity.path] == size) {
            if (_taskQueue.length < _maxQueueSize) {
              _taskQueue.add(_TransferTask(entity));
              _queuedPaths.add(entity.path);
            } else {
              break;
            }
          }
        } catch (_) {}
      }
    } catch (e) {
      _log('掃描錯誤: $e');
    }

    onQueueStatus?.call(_taskQueue.length, remainingCount);

    _previousSizes.clear();
    _previousSizes.addAll(currentFiles);
  }

  /// 遞迴列出來源資料夾內的檔案，略過位於來源資料夾內的目標資料夾。
  Stream<File> _walk(Directory dir) =>
      walkFiles(dir, skipDir: _isTargetDir, onError: _log);

  bool _isTargetDir(String path) {
    final target = _targetPath;
    if (target == null) return false;
    return p.equals(p.normalize(path), p.normalize(target));
  }

  Future<CaptureDate> _captureDate(File file) async {
    final key = pairKey(file.path);
    if (isVideoPath(file.path)) {
      final cached = _pairDates[key];
      if (cached != null) return CaptureDate(cached, DateSource.livePhoto);
    }
    final result = await resolveCaptureDate(file);
    if (isImagePath(file.path) && result.source == DateSource.exif) {
      _pairDates[key] = result.date;
    }
    return result;
  }

  Future<void> _transferFile({
    required File file,
    required String targetPath,
    required bool deleteAfterTransfer,
    required int workerId,
  }) async {
    final fileName = p.basename(file.path);
    String? reservedPath;
    try {
      final capture = await _captureDate(file);
      final sourceModified = await file.lastModified();

      onTransferProgress?.call(fileName, 0.0);

      final yearStr = DateFormat('yyyy').format(capture.date);
      final monthStr = DateFormat('MM').format(capture.date);
      final destDir = p.join(targetPath, yearStr, monthStr);

      final destDirectory = Directory(destDir);
      if (!await destDirectory.exists()) {
        await destDirectory.create(recursive: true);
      }

      final sourceSize = await file.length();
      final originalDest = p.join(destDir, fileName);
      var destPath = originalDest;
      var destFile = File(destPath);

      // Duplicate detection：同名且內容（SHA-256）完全相同才算重複
      if (!_reservedDest.contains(destPath) && await destFile.exists()) {
        final existingSize = await destFile.length();
        if (existingSize == sourceSize &&
            await sha256OfFile(destFile) == await sha256OfFile(file)) {
          _transferredPaths.add(file.path);
          _queuedPaths.remove(file.path);
          onFileTransferred?.call(file.path);
          onTransferProgress?.call(null, 0.0);
          if (deleteAfterTransfer) {
            await file.delete();
            _log('[W$workerId] 跳過 (已有相同檔案) 並刪除來源: $fileName');
          } else {
            _log('[W$workerId] 跳過 (目的地已有相同檔案): $fileName');
          }
          return;
        }
      }

      // 保留目標路徑：避免兩個 worker 同時寫入同一個檔名
      // （例如不同子資料夾裡都有 IMG_0001.JPG）
      final baseName = p.basenameWithoutExtension(fileName);
      final ext = p.extension(fileName);
      var counter = 1;
      while (true) {
        if (!_reservedDest.contains(destPath) &&
            !await destFile.exists() &&
            // await 之後再檢查一次，確保檢查與保留之間沒有其他 worker 插入
            !_reservedDest.contains(destPath)) {
          _reservedDest.add(destPath);
          reservedPath = destPath;
          break;
        }
        destPath = p.join(destDir, '${baseName}_$counter$ext');
        destFile = File(destPath);
        counter++;
      }
      if (destPath != originalDest) {
        _log('[W$workerId] 同名但內容不同，重新命名: $fileName -> ${p.basename(destPath)}');
      }

      // Chunked copy（同時計算來源的 SHA-256）
      final String sourceHash;
      try {
        final input = file.openRead();
        final output = destFile.openWrite();
        final hasher = Sha256Accumulator();
        int bytesTransferred = 0;

        await for (final chunk in input) {
          output.add(chunk);
          hasher.add(chunk);
          bytesTransferred += chunk.length;
          final progress = sourceSize > 0 ? bytesTransferred / sourceSize : 0.0;
          onTransferProgress?.call(fileName, progress);
        }

        await output.close();
        sourceHash = hasher.close();
      } catch (e) {
        if (await destFile.exists()) await destFile.delete();
        _log('[W$workerId] 寫入失敗 $fileName: $e');
        onTransferProgress?.call(null, 0.0);
        _queuedPaths.remove(file.path);
        return;
      }

      // Verify：重新讀取目標檔，比對大小與 SHA-256
      final destSize = await destFile.length();
      if (destSize != sourceSize) {
        _log(
          '[W$workerId] 驗證失敗，大小不符: $fileName (來源: $sourceSize, 目標: $destSize)',
        );
        if (await destFile.exists()) await destFile.delete();
        onTransferProgress?.call(null, 0.0);
        _queuedPaths.remove(file.path);
        return;
      }
      final destHash = await sha256OfFile(destFile);
      if (destHash != sourceHash) {
        _log('[W$workerId] 驗證失敗，內容不符 (SHA-256): $fileName');
        if (await destFile.exists()) await destFile.delete();
        onTransferProgress?.call(null, 0.0);
        _queuedPaths.remove(file.path);
        return;
      }

      // 保留原始修改時間
      try {
        await destFile.setLastModified(sourceModified);
      } catch (_) {}

      // 已經算好 SHA-256，寫進找重複檔案的索引
      try {
        final mtime = (await destFile.lastModified()).millisecondsSinceEpoch;
        onFileVerified?.call(destFile.path, destSize, mtime, destHash);
      } catch (_) {}

      _transferredPaths.add(file.path);
      _queuedPaths.remove(file.path);
      onFileTransferred?.call(file.path);
      onTransferProgress?.call(null, 0.0);

      if (deleteAfterTransfer) {
        await file.delete();
        _log(
          '[W$workerId] 已轉移並刪除: $fileName -> $yearStr/$monthStr/ (${capture.sourceLabel})',
        );
      } else {
        _log(
          '[W$workerId] 已轉移: $fileName -> $yearStr/$monthStr/ (${capture.sourceLabel})',
        );
      }
    } catch (e) {
      _log('[W$workerId] 轉移失敗 $fileName: $e');
      onTransferProgress?.call(null, 0.0);
      _queuedPaths.remove(file.path);
    } finally {
      if (reservedPath != null) _reservedDest.remove(reservedPath);
    }
  }

  /// 一鍵刪除來源：移到垃圾桶（可還原）。回傳處理成功的檔案數（已不存在的也算）。
  Future<int> deleteFiles(List<String> paths) async {
    int deleted = 0;
    for (final path in paths) {
      try {
        final file = File(path);
        if (await file.exists()) {
          await _trash(path);
          deleted++;
          _log('已移到垃圾桶 (來源): ${p.basename(path)}');
        } else {
          deleted++;
        }
      } catch (e) {
        _log('刪除失敗 ${p.basename(path)}: $e');
      }
    }
    return deleted;
  }

  void _log(String message) {
    final time = DateFormat('HH:mm:ss').format(DateTime.now());
    onLog?.call('[$time] $message');
  }

  void dispose() {
    stop();
  }
}

class _TransferTask {
  final File file;
  _TransferTask(this.file);
}
