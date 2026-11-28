import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'file_transfer_service.dart';
import 'hash_index.dart';
import 'photo_metadata.dart';
import 'trash.dart';

/// 重複組裡的一份檔案。
class DuplicateFile {
  final String path;
  final int size;

  /// 修改時間（毫秒），掃描時記下，刪除前拿來比對。
  final int mtime;

  const DuplicateFile({
    required this.path,
    required this.size,
    required this.mtime,
  });

  String get folder => p.dirname(path);
}

/// 內容完全相同（SHA-256 一樣）的一組檔案，剛好保留其中 1 份。
class DuplicateGroup {
  final String sha256;
  final List<DuplicateFile> files;
  String keepPath;

  DuplicateGroup({
    required this.sha256,
    required this.files,
    required this.keepPath,
  });

  int get size => files.first.size;

  DuplicateFile get keep => files.firstWhere((f) => f.path == keepPath);

  Iterable<DuplicateFile> get toDelete =>
      files.where((f) => f.path != keepPath);
}

/// 會被移到垃圾桶的一份檔案，以及保留的那份。
class DeleteItem {
  final DuplicateFile file;
  final DuplicateFile keep;
  final String sha256;

  const DeleteItem({
    required this.file,
    required this.keep,
    required this.sha256,
  });
}

enum ScanStage { listing, hashing }

class ScanProgress {
  final ScanStage stage;

  /// 列出的檔案數。
  final int listed;

  /// 其中索引已有、大小和修改時間都沒變的檔案數。
  final int alreadyIndexed;
  final int hashDone;
  final int hashTotal;

  const ScanProgress({
    required this.stage,
    this.listed = 0,
    this.alreadyIndexed = 0,
    this.hashDone = 0,
    this.hashTotal = 0,
  });
}

class ScanCancelled implements Exception {
  const ScanCancelled();
  @override
  String toString() => '已取消掃描';
}

class CancelToken {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
  void throwIfCancelled() {
    if (_cancelled) throw const ScanCancelled();
  }
}

class DuplicateScanResult {
  final String root;
  final List<DuplicateGroup> groups;

  /// 每個資料夾（只算直接放在裡面的）有幾個圖片／影片，用來判斷「整個資料夾都有別份」。
  final Map<String, int> folderFileCounts;
  final int scanned;
  final int alreadyIndexed;
  final int newlyHashed;
  final Duration elapsed;
  final DateTime finishedAt;

  DuplicateScanResult({
    required this.root,
    required this.groups,
    required this.folderFileCounts,
    required this.scanned,
    required this.alreadyIndexed,
    required this.newlyHashed,
    required this.elapsed,
    required this.finishedAt,
  });

  List<DeleteItem> get deleteItems => [
    for (final g in groups)
      for (final f in g.toDelete)
        DeleteItem(file: f, keep: g.keep, sha256: g.sha256),
  ];

  /// 把 [path] 改成它那組保留的那份。
  void setKeep(String path) {
    for (final g in groups) {
      if (g.files.any((f) => f.path == path)) {
        g.keepPath = path;
        return;
      }
    }
  }

  /// 移到垃圾桶之後，把這些檔案從結果拿掉；剩 1 份的組不再算重複。
  void removeDeleted(Set<String> paths) {
    if (paths.isEmpty) return;
    for (final g in groups) {
      g.files.removeWhere((f) => paths.contains(f.path));
    }
    groups.removeWhere((g) => g.files.length < 2);
    for (final path in paths) {
      final folder = p.dirname(path);
      final n = folderFileCounts[folder];
      if (n != null) folderFileCounts[folder] = n - 1;
    }
  }
}

/// 移到垃圾桶時跳過的檔案與原因。
class SkippedFile {
  final String path;
  final String reason;
  const SkippedFile(this.path, this.reason);
}

class TrashReport {
  final Set<String> trashed;
  final int freedBytes;
  final List<SkippedFile> skipped;
  const TrashReport({
    required this.trashed,
    required this.freedBytes,
    required this.skipped,
  });
}

/// 計算 hash 的函式：回傳 path → hash，讀不到的檔案回傳 null。測試可注入。
typedef BatchHasher =
    Future<Map<String, String?>> Function(List<String> paths, bool full);

/// 預設 hash 函式：在背景 isolate 計算。
Future<Map<String, String?>> hashInIsolate(List<String> paths, bool full) =>
    Isolate.run(() => hashFilesSync(paths, full));

/// quick_hash 讀檔案開頭和結尾各 64 KB。
const quickHashChunk = 64 * 1024;

/// 同步計算一批檔案的 hash（給背景 isolate 用）。
/// [full] 為 true 算完整 SHA-256，否則算 quick_hash（開頭 64 KB＋結尾 64 KB）。
Map<String, String?> hashFilesSync(List<String> paths, bool full) {
  final result = <String, String?>{};
  for (final path in paths) {
    RandomAccessFile? raf;
    try {
      raf = File(path).openSync();
      final length = raf.lengthSync();
      final out = _DigestCollector();
      final sink = sha256.startChunkedConversion(out);
      if (full) {
        while (true) {
          final chunk = raf.readSync(1024 * 1024);
          if (chunk.isEmpty) break;
          sink.add(chunk);
        }
      } else {
        sink.add(raf.readSync(quickHashChunk));
        if (length > quickHashChunk) {
          final tailStart = length - quickHashChunk;
          raf.setPositionSync(
            tailStart > quickHashChunk ? tailStart : quickHashChunk,
          );
          sink.add(raf.readSync(quickHashChunk));
        }
      }
      sink.close();
      result[path] = out.value.toString();
    } catch (_) {
      result[path] = null;
    } finally {
      raf?.closeSync();
    }
  }
  return result;
}

class _DigestCollector implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

/// 讀照片／影片內容裡的拍攝時間（EXIF 或 QuickTime），讀不到回傳 null。
/// 同一組重複檔案內容相同，所以每組只要讀一份。
Future<Map<String, DateTime?>> contentDatesInIsolate(List<String> paths) =>
    Isolate.run(() async {
      final out = <String, DateTime?>{};
      for (final path in paths) {
        final file = File(path);
        out[path] = isVideoPath(path)
            ? await readQuickTimeCreationDate(file)
            : await readExifDate(file);
      }
      return out;
    });

typedef ContentDateReader =
    Future<Map<String, DateTime?>> Function(List<String> paths);

// --- 預設保留順序 ---

final _renameSuffix = RegExp(r'^(.+)_([1-9]\d{0,2})$');
final _iphoneStyleName = RegExp(r'_\d{4}$');

/// 檔名有沒有轉移時加上的改名後綴（`${baseName}_$counter$ext`，例如 `IMG_4821_1.HEIC`）。
///
/// 同組有別份叫 `IMG_4821.HEIC` 時一定算；否則去掉後綴後仍像 iPhone 檔名（結尾 _4 位數字）
/// 才算，避免把 `IMG_4821` 本身的 `_4821` 誤認成後綴。
bool hasRenameSuffix(String path, Iterable<String> groupPaths) {
  final stem = p.basenameWithoutExtension(path);
  final m = _renameSuffix.firstMatch(stem);
  if (m == null) return false;
  final original = m.group(1)!.toLowerCase();
  for (final other in groupPaths) {
    if (other == path) continue;
    if (p.basenameWithoutExtension(other).toLowerCase() == original) {
      return true;
    }
  }
  return _iphoneStyleName.hasMatch(original);
}

final _yearDir = RegExp(r'^\d{4}$');
final _monthDir = RegExp(r'^\d{2}$');

/// 檔案所在資料夾是 `年/月`（例如 2025/07）時回傳 (年, 月)。
(int, int)? folderYearMonth(String path) {
  final month = p.basename(p.dirname(path));
  final year = p.basename(p.dirname(p.dirname(path)));
  if (!_yearDir.hasMatch(year) || !_monthDir.hasMatch(month)) return null;
  final m = int.parse(month);
  if (m < 1 || m > 12) return null;
  return (int.parse(year), m);
}

/// 依預設保留順序挑出要保留的那份：
/// ① 檔名沒有改名後綴 ② 放在跟拍攝月份相符的 年/月 資料夾 ③ 修改時間最早 ④ 路徑最短。
///
/// [captureDate] 是這組內容的拍攝時間，null 時用各檔案自己的修改時間。
/// [preferred] 不為空時優先從裡面挑（原況照片配對用）。
String chooseKeep(
  List<DuplicateFile> files, {
  DateTime? captureDate,
  Set<String>? preferred,
}) {
  final paths = [for (final f in files) f.path];
  bool inMonthFolder(DuplicateFile f) {
    final ym = folderYearMonth(f.path);
    if (ym == null) return false;
    final d = captureDate ?? DateTime.fromMillisecondsSinceEpoch(f.mtime);
    return ym.$1 == d.year && ym.$2 == d.month;
  }

  int flag(bool good) => good ? 0 : 1;
  final sorted = [...files]
    ..sort((a, b) {
      if (preferred != null && preferred.isNotEmpty) {
        final c =
            flag(preferred.contains(a.path)) - flag(preferred.contains(b.path));
        if (c != 0) return c;
      }
      var c =
          flag(!hasRenameSuffix(a.path, paths)) -
          flag(!hasRenameSuffix(b.path, paths));
      if (c != 0) return c;
      c = flag(inMonthFolder(a)) - flag(inMonthFolder(b));
      if (c != 0) return c;
      c = a.mtime.compareTo(b.mtime);
      if (c != 0) return c;
      c = a.path.length.compareTo(b.path.length);
      if (c != 0) return c;
      return a.path.compareTo(b.path);
    });
  return sorted.first.path;
}

/// 找重複照片／影片：三段篩（大小 → 開頭結尾 quick_hash → 完整 SHA-256），結果存在 [HashIndex]。
class DuplicateFinder {
  final HashIndex index;
  final BatchHasher _hasher;
  final ContentDateReader _readDates;

  /// 同時計算 hash 的背景 isolate 數（跟轉移 worker 數一樣）。
  static const concurrency = 3;

  /// 每個 isolate 一次處理的檔案數。
  static const batchSize = 32;

  DuplicateFinder(
    this.index, {
    BatchHasher? hasher,
    ContentDateReader? readDates,
  }) : _hasher = hasher ?? hashInIsolate,
       _readDates = readDates ?? contentDatesInIsolate;

  /// 掃描 [root]（含子資料夾）。取消時丟出 [ScanCancelled]，已算好的 hash 留在索引。
  Future<DuplicateScanResult> scan(
    String root, {
    void Function(ScanProgress progress)? onProgress,
    CancelToken? cancel,
    void Function(String message)? onLog,
  }) async {
    final stopwatch = Stopwatch()..start();
    cancel ??= CancelToken();
    final seenAt = DateTime.now().millisecondsSinceEpoch;

    // 1. 列出檔案，跟索引比對大小與修改時間
    final known = index.statsUnder(root);
    final seen = <String>{};
    final pending = <({String path, int size, int mtime})>[];
    var listed = 0;
    var unchanged = 0;

    void flush() {
      index.upsertSeen(pending, seenAt);
      pending.clear();
    }

    await for (final file in walkFiles(Directory(root), onError: onLog)) {
      cancel.throwIfCancelled();
      if (!isMediaPath(file.path)) continue;
      final FileStat stat;
      try {
        stat = await file.stat();
      } catch (_) {
        continue;
      }
      if (stat.type != FileSystemEntityType.file || stat.size == 0) continue;
      final mtime = stat.modified.millisecondsSinceEpoch;
      seen.add(file.path);
      listed++;
      final old = known[file.path];
      if (old != null && old.$1 == stat.size && old.$2 == mtime) unchanged++;
      pending.add((path: file.path, size: stat.size, mtime: mtime));
      if (pending.length >= 1000) flush();
      if (listed % 200 == 0) {
        onProgress?.call(
          ScanProgress(
            stage: ScanStage.listing,
            listed: listed,
            alreadyIndexed: unchanged,
          ),
        );
      }
    }
    flush();
    cancel.throwIfCancelled();

    // 這次沒看到的路徑從索引刪掉
    index.removeAll(known.keys.where((path) => !seen.contains(path)));

    // 2. 大小相同才算 quick_hash；3. quick_hash 也相同才算完整 SHA-256
    final hashed = <String>{};
    final quick = index.quickHashCandidates(root);
    var hashDone = 0;
    var hashTotal = quick.length;
    void report() => onProgress?.call(
      ScanProgress(
        stage: ScanStage.hashing,
        listed: listed,
        alreadyIndexed: unchanged,
        hashDone: hashDone,
        hashTotal: hashTotal,
      ),
    );
    report();
    await _hashAll(quick, false, cancel, (batch) {
      index.setQuickHashes(_nonNull(batch));
      hashed.addAll(batch.keys);
      hashDone += batch.length;
      report();
    });

    final full = index.fullHashCandidates(root);
    hashTotal += full.length;
    report();
    await _hashAll(full, true, cancel, (batch) {
      index.setSha256s(_nonNull(batch));
      hashed.addAll(batch.keys);
      hashDone += batch.length;
      report();
    });
    cancel.throwIfCancelled();

    // 4. 分組、決定預設保留哪一份
    final groups = await _buildGroups(root, cancel);

    stopwatch.stop();
    return DuplicateScanResult(
      root: root,
      groups: groups,
      folderFileCounts: index.fileCountByFolder(root),
      scanned: listed,
      alreadyIndexed: unchanged,
      newlyHashed: hashed.length,
      elapsed: stopwatch.elapsed,
      finishedAt: DateTime.now(),
    );
  }

  static Map<String, String> _nonNull(Map<String, String?> m) => {
    for (final e in m.entries)
      if (e.value != null) e.key: e.value!,
  };

  /// 用 [concurrency] 個背景 isolate 分批計算 hash，每批算完就呼叫 [onBatch]。
  Future<void> _hashAll(
    List<String> paths,
    bool full,
    CancelToken cancel,
    void Function(Map<String, String?> batch) onBatch,
  ) async {
    var next = 0;
    Future<void> worker() async {
      while (!cancel.isCancelled && next < paths.length) {
        final end = (next + batchSize).clamp(0, paths.length);
        final batch = paths.sublist(next, end);
        next = end;
        onBatch(await _hasher(batch, full));
      }
    }

    await Future.wait([for (var i = 0; i < concurrency; i++) worker()]);
    cancel.throwIfCancelled();
  }

  Future<List<DuplicateGroup>> _buildGroups(
    String root,
    CancelToken cancel,
  ) async {
    final entries = index.duplicateEntries(root);
    final bySha = <String, List<DuplicateFile>>{};
    for (final e in entries) {
      bySha
          .putIfAbsent(e.sha256!, () => [])
          .add(DuplicateFile(path: e.path, size: e.size, mtime: e.mtime));
    }

    // 規則 ② 要拍攝時間：只有 ① 分不出勝負、而且有份放在 年/月 資料夾的組才讀
    final needDate = <String, String>{}; // sha256 → 拿來讀時間的那份
    bySha.forEach((sha, files) {
      final paths = [for (final f in files) f.path];
      final noSuffix = files
          .where((f) => !hasRenameSuffix(f.path, paths))
          .toList();
      final tied = noSuffix.isEmpty ? files : noSuffix;
      if (tied.length > 1 && tied.any((f) => folderYearMonth(f.path) != null)) {
        needDate[sha] = tied.first.path;
      }
    });
    final dates = <String, DateTime?>{};
    final datePaths = needDate.values.toList();
    for (var i = 0; i < datePaths.length; i += 64) {
      cancel.throwIfCancelled();
      dates.addAll(
        await _readDates(
          datePaths.sublist(i, (i + 64).clamp(0, datePaths.length)),
        ),
      );
    }

    final groups = <DuplicateGroup>[];
    bySha.forEach((sha, files) {
      final date = needDate[sha] == null ? null : dates[needDate[sha]];
      groups.add(
        DuplicateGroup(
          sha256: sha,
          files: files,
          keepPath: chooseKeep(files, captureDate: date),
        ),
      );
    });

    // 原況照片：影片保留跟「保留下來的照片」同資料夾、同檔名的那份
    final deletedImageKeys = <String>{
      for (final g in groups)
        for (final f in g.toDelete)
          if (isImagePath(f.path)) pairKey(f.path),
    };
    final keptImageKeys = <String>{
      for (final path in index.pathsUnder(root))
        if (isImagePath(path)) pairKey(path),
    }..removeAll(deletedImageKeys);
    for (final g in groups) {
      if (!isVideoPath(g.files.first.path)) continue;
      final preferred = {
        for (final f in g.files)
          if (keptImageKeys.contains(pairKey(f.path))) f.path,
      };
      if (preferred.isEmpty || preferred.length == g.files.length) continue;
      g.keepPath = chooseKeep(
        g.files,
        captureDate: needDate[g.sha256] == null
            ? null
            : dates[needDate[g.sha256]],
        preferred: preferred,
      );
    }
    return groups;
  }

  /// 把 [items] 移到垃圾桶。
  ///
  /// 每份刪除前再比一次大小和修改時間，跟索引不同就重算 SHA-256；
  /// 檔案不見、內容變了、或保留的那份不見／變了就跳過。成功的從索引移除。
  Future<TrashReport> trashItems(
    List<DeleteItem> items, {
    required TrashFunction trash,
    void Function(int done, int total)? onProgress,
    void Function(String message)? onLog,
  }) async {
    final trashed = <String>{};
    final skipped = <SkippedFile>[];
    var freed = 0;
    var done = 0;
    for (final item in items) {
      final reason = await _checkBeforeTrash(item);
      if (reason != null) {
        skipped.add(SkippedFile(item.file.path, reason));
        onLog?.call('跳過 ($reason): ${item.file.path}');
      } else {
        try {
          await trash(item.file.path);
          trashed.add(item.file.path);
          freed += item.file.size;
          index.remove(item.file.path);
          onLog?.call('已移到垃圾桶 (重複): ${item.file.path}');
        } catch (e) {
          skipped.add(SkippedFile(item.file.path, '移到垃圾桶失敗'));
          onLog?.call('移到垃圾桶失敗 ${item.file.path}: $e');
        }
      }
      done++;
      onProgress?.call(done, items.length);
    }
    return TrashReport(trashed: trashed, freedBytes: freed, skipped: skipped);
  }

  /// 回傳 null 表示可以刪；否則回傳跳過的原因。
  Future<String?> _checkBeforeTrash(DeleteItem item) async {
    if (!await _sameContent(item.file, item.sha256)) {
      return await File(item.file.path).exists() ? '掃描後內容變了' : '檔案不見了';
    }
    if (!await _sameContent(item.keep, item.sha256)) {
      return '保留的那份不見了或內容變了';
    }
    return null;
  }

  /// 檔案還在、而且內容仍是 [sha]。大小和修改時間都沒變就直接相信索引。
  Future<bool> _sameContent(DuplicateFile f, String sha) async {
    final FileStat stat;
    try {
      stat = await File(f.path).stat();
    } catch (_) {
      return false;
    }
    if (stat.type != FileSystemEntityType.file) return false;
    if (stat.size != f.size) return false;
    if (stat.modified.millisecondsSinceEpoch == f.mtime) return true;
    final hashes = await _hasher([f.path], true);
    return hashes[f.path] == sha;
  }
}

// --- 顯示用的格式 ---

String formatBytes(int bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  if (unit == 0) return '$bytes B';
  return '${value.toStringAsFixed(1)} ${units[unit]}';
}

String formatCount(int n) {
  final s = n.toString();
  final buf = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    if (i > 0 && (s.length - i) % 3 == 0) buf.write(',');
    buf.write(s[i]);
  }
  return buf.toString();
}

String formatElapsed(Duration d) {
  final minutes = d.inMinutes;
  final seconds = d.inSeconds % 60;
  return minutes > 0 ? '$minutes 分 $seconds 秒' : '$seconds 秒';
}
