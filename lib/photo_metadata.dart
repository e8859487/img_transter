import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:exif/exif.dart';
import 'package:path/path.dart' as p;

/// 照片與影片的副檔名（小寫）。
const imageExtensions = {
  '.jpg',
  '.jpeg',
  '.png',
  '.heic',
  '.heif',
  '.gif',
  '.bmp',
  '.tiff',
  '.webp',
};
const videoExtensions = {
  '.mp4',
  '.mov',
  '.avi',
  '.mkv',
  '.wmv',
  '.flv',
  '.m4v',
};

/// 能從檔案內容讀出拍攝時間的格式。
const _exifExtensions = {
  '.jpg',
  '.jpeg',
  '.heic',
  '.heif',
  '.tiff',
  '.png',
  '.webp',
};
const _quickTimeExtensions = {'.mov', '.mp4', '.m4v'};

bool isImagePath(String path) =>
    imageExtensions.contains(p.extension(path).toLowerCase());
bool isVideoPath(String path) =>
    videoExtensions.contains(p.extension(path).toLowerCase());
bool isMediaPath(String path) => isImagePath(path) || isVideoPath(path);

/// 用來分類的時間是從哪裡取得的。
enum DateSource { exif, video, livePhoto, modified }

class CaptureDate {
  final DateTime date;
  final DateSource source;
  const CaptureDate(this.date, this.source);

  String get sourceLabel => switch (source) {
    DateSource.exif => '拍攝時間',
    DateSource.video => '影片建立時間',
    DateSource.livePhoto => '原況照片配對',
    DateSource.modified => '修改時間',
  };
}

/// 原況照片配對用的 key：同資料夾、同主檔名（不分大小寫）。
/// 例如 `IMG_1234.HEIC` 與 `IMG_1234.MOV` 會得到相同的 key。
String pairKey(String path) =>
    p.join(p.dirname(path), p.basenameWithoutExtension(path)).toLowerCase();

/// 取得照片／影片用來分類的時間。
///
/// 優先順序：
/// 1. 影片若同資料夾有同名照片（原況照片），使用照片的拍攝時間
/// 2. 照片的 EXIF 拍攝時間（DateTimeOriginal）
/// 3. 影片的 QuickTime 建立時間
/// 4. 檔案修改時間
Future<CaptureDate> resolveCaptureDate(File file) async {
  final path = file.path;

  if (isVideoPath(path)) {
    final companion = await findCompanionImage(path);
    if (companion != null) {
      final d = await readExifDate(companion);
      if (d != null) return CaptureDate(d, DateSource.livePhoto);
    }
    final v = await readQuickTimeCreationDate(file);
    if (v != null) return CaptureDate(v, DateSource.video);
  } else {
    final d = await readExifDate(file);
    if (d != null) return CaptureDate(d, DateSource.exif);
  }

  return CaptureDate(await file.lastModified(), DateSource.modified);
}

/// 找出與影片同資料夾、同主檔名的照片（原況照片的另一半）。
Future<File?> findCompanionImage(String videoPath) async {
  final dir = p.dirname(videoPath);
  final base = p.basenameWithoutExtension(videoPath);
  for (final ext in const [
    '.heic',
    '.HEIC',
    '.jpg',
    '.JPG',
    '.jpeg',
    '.JPEG',
  ]) {
    final f = File(p.join(dir, '$base$ext'));
    if (await f.exists()) return f;
  }
  return null;
}

/// 讀取 EXIF 拍攝時間，讀不到回傳 null。
Future<DateTime?> readExifDate(File file) async {
  if (!_exifExtensions.contains(p.extension(file.path).toLowerCase())) {
    return null;
  }
  try {
    final tags = await readExifFromFile(file, details: false);
    for (final key in const [
      'EXIF DateTimeOriginal',
      'EXIF DateTimeDigitized',
      'Image DateTime',
    ]) {
      final d = parseExifDateTime(tags[key]?.printable);
      if (d != null) return d;
    }
  } catch (_) {
    // 格式不支援或檔案損毀：交給下一個來源處理
  }
  return null;
}

/// 解析 EXIF 時間字串，例如 `2024:05:12 14:33:21`。EXIF 沒有時區，視為當地時間。
DateTime? parseExifDateTime(String? value) {
  if (value == null) return null;
  final m = RegExp(
    r'^(\d{4}):(\d{2}):(\d{2})[ T](\d{2}):(\d{2}):(\d{2})',
  ).firstMatch(value.trim());
  if (m == null) return null;
  final parts = [for (var i = 1; i <= 6; i++) int.parse(m.group(i)!)];
  if (parts[0] < 1900 || parts[1] < 1 || parts[1] > 12 || parts[2] < 1) {
    return null; // 例如 0000:00:00 00:00:00
  }
  return DateTime(parts[0], parts[1], parts[2], parts[3], parts[4], parts[5]);
}

/// 讀取 MOV/MP4 的 `moov/mvhd` 建立時間（UTC，自 1904-01-01 起算的秒數），
/// 轉成本地時間回傳。讀不到回傳 null。
Future<DateTime?> readQuickTimeCreationDate(File file) async {
  if (!_quickTimeExtensions.contains(p.extension(file.path).toLowerCase())) {
    return null;
  }
  RandomAccessFile? raf;
  try {
    raf = await file.open();
    final length = await raf.length();
    final moov = await _findBox(raf, 0, length, 'moov');
    if (moov == null) return null;
    final mvhd = await _findBox(raf, moov.$1, moov.$2, 'mvhd');
    if (mvhd == null) return null;

    await raf.setPosition(mvhd.$1);
    final header = await raf.read(12);
    if (header.length < 12) return null;
    final bd = ByteData.sublistView(Uint8List.fromList(header));
    final version = bd.getUint8(0);
    final int seconds;
    if (version == 1) {
      seconds = bd.getUint64(4);
    } else {
      seconds = bd.getUint32(4);
    }
    if (seconds == 0) return null;
    final date = DateTime.utc(1904).add(Duration(seconds: seconds));
    if (date.year < 1971) return null;
    return date.toLocal();
  } catch (_) {
    return null;
  } finally {
    await raf?.close();
  }
}

/// 在 [start, end) 範圍內找指定類型的 box，回傳其內容的 (start, end)。
Future<(int, int)?> _findBox(
  RandomAccessFile raf,
  int start,
  int end,
  String type,
) async {
  var pos = start;
  while (pos + 8 <= end) {
    await raf.setPosition(pos);
    final h = await raf.read(16);
    if (h.length < 8) return null;
    final bd = ByteData.sublistView(Uint8List.fromList(h));
    var size = bd.getUint32(0);
    final boxType = ascii.decode(h.sublist(4, 8), allowInvalid: true);
    var headerSize = 8;
    if (size == 1) {
      if (h.length < 16) return null;
      size = bd.getUint64(8);
      headerSize = 16;
    } else if (size == 0) {
      size = end - pos; // 延伸到檔案結尾
    }
    if (size < headerSize) return null;
    if (boxType == type) return (pos + headerSize, pos + size);
    pos += size;
  }
  return null;
}

/// 計算整個檔案的 SHA-256（分塊讀取，不會一次載入記憶體）。
Future<String> sha256OfFile(File file) async =>
    (await sha256.bind(file.openRead()).first).toString();

/// 一邊收資料一邊計算 SHA-256 的 sink。
class Sha256Accumulator {
  late final ByteConversionSink _input;
  Digest? _digest;

  Sha256Accumulator() {
    _input = sha256.startChunkedConversion(_DigestSink((d) => _digest = d));
  }

  void add(List<int> chunk) => _input.add(chunk);

  String close() {
    _input.close();
    return _digest!.toString();
  }
}

class _DigestSink implements Sink<Digest> {
  final void Function(Digest) _onDigest;
  _DigestSink(this._onDigest);
  @override
  void add(Digest data) => _onDigest(data);
  @override
  void close() {}
}
