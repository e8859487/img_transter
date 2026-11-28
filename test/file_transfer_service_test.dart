import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:iphone_img_transfer/file_transfer_service.dart';
import 'package:iphone_img_transfer/photo_metadata.dart';
import 'package:path/path.dart' as p;

void main() {
  group('FileTransferService Tests', () {
    late FileTransferService service;
    late Directory tempDir;
    late String sourcePath;
    late String targetPath;

    setUp(() async {
      service = FileTransferService();
      tempDir = await Directory.systemTemp.createTemp('transfer_test_');
      sourcePath = p.join(tempDir.path, 'source');
      targetPath = p.join(tempDir.path, 'target');
      await Directory(sourcePath).create();
      await Directory(targetPath).create();
    });

    tearDown(() async {
      service.stop();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    // --- Feature 1: Auto Monitoring ---
    group('Feature 1: Auto Monitoring', () {
      test(
        '1.1: Detects and transfers new files created after start',
        () async {
          service.start(
            sourcePath: sourcePath,
            targetPath: targetPath,
            deleteAfterTransfer: false,
            scanInterval: const Duration(milliseconds: 100),
          );

          await Future.delayed(
            const Duration(milliseconds: 200),
          ); // First scan empty

          // Create file
          final file = File(p.join(sourcePath, 'new.jpg'));
          await file.writeAsString('content');

          await Future.delayed(
            const Duration(milliseconds: 300),
          ); // Allow scan to pick it up

          expect(
            File(p.join(targetPath, _year(), _month(), 'new.jpg')).existsSync(),
            isTrue,
          );
        },
      );
    });

    // --- Feature 2: Smart Classification ---
    group('Feature 2: Smart Classification', () {
      test(
        '2.1: Organizes files by Year/Month based on modification time',
        () async {
          final file = File(p.join(sourcePath, 'old.jpg'));
          await file.writeAsString('content');
          // Set date to 2022-11-15
          await file.setLastModified(DateTime(2022, 11, 15));

          service.start(
            sourcePath: sourcePath,
            targetPath: targetPath,
            deleteAfterTransfer: false,
            scanInterval: const Duration(milliseconds: 50),
          );
          await Future.delayed(const Duration(milliseconds: 400));

          expect(
            File(p.join(targetPath, '2022', '11', 'old.jpg')).existsSync(),
            isTrue,
          );
        },
      );
    });

    // --- Feature 3: Flexible Deletion ---
    group('Feature 3: Flexible Deletion', () {
      test('3.1: Deletes source file if deleteAfterTransfer is true', () async {
        final file = File(p.join(sourcePath, 'del.jpg'));
        await file.writeAsString('content');

        service.start(
          sourcePath: sourcePath,
          targetPath: targetPath,
          deleteAfterTransfer: true,
          scanInterval: const Duration(milliseconds: 50),
        );
        await Future.delayed(const Duration(milliseconds: 400));

        // Source should be gone
        expect(file.existsSync(), isFalse);
        // Target should exist
        expect(
          File(p.join(targetPath, _year(), _month(), 'del.jpg')).existsSync(),
          isTrue,
        );
      });

      test(
        '3.2: deleteFiles (One-click delete) moves source files to the trash',
        () async {
          // 注入假的垃圾桶：記下路徑並把檔案搬走
          final trashed = <String>[];
          final trashService = FileTransferService(
            trash: (path) async {
              trashed.add(path);
              await File(path).delete();
            },
          );
          final f1 = File(p.join(sourcePath, 'f1.jpg'));
          final f2 = File(p.join(sourcePath, 'f2.jpg'));
          await f1.writeAsString('c1');
          await f2.writeAsString('c2');

          final count = await trashService.deleteFiles([f1.path, f2.path]);

          expect(count, equals(2));
          expect(trashed, [f1.path, f2.path]);
          expect(f1.existsSync(), isFalse);
          expect(f2.existsSync(), isFalse);
        },
      );

      test('3.3: deleteFiles keeps the file when the trash fails', () async {
        final failing = FileTransferService(
          trash: (path) async => throw const FileSystemException('no trash'),
        );
        final f1 = File(p.join(sourcePath, 'f1.jpg'));
        await f1.writeAsString('c1');

        final count = await failing.deleteFiles([f1.path]);

        expect(count, 0);
        expect(f1.existsSync(), isTrue);
      });
    });

    // --- Feature 4: Progress Reporting ---
    group('Feature 4: Progress Reporting', () {
      test('4.1: onTransferProgress reports filename and progress', () async {
        final file = File(p.join(sourcePath, 'prog.jpg'));
        await file.writeAsString('content' * 100);

        final progressUpdates = <double>[];
        String? reportedName;

        service.onTransferProgress = (name, progress) {
          if (name != null) reportedName = name;
          progressUpdates.add(progress);
        };

        service.start(
          sourcePath: sourcePath,
          targetPath: targetPath,
          deleteAfterTransfer: false,
          scanInterval: const Duration(milliseconds: 50),
        );
        await Future.delayed(const Duration(milliseconds: 400));

        expect(reportedName, equals('prog.jpg'));
        expect(progressUpdates, contains(1.0)); // Should reach 100%
        expect(progressUpdates.first, equals(0.0));
      });
    });

    // --- Feature 5: Logging ---
    group('Feature 5: Logging', () {
      test('5.1: onLog receives messages', () async {
        final logs = <String>[];
        service.onLog = (msg) => logs.add(msg);

        service.start(
          sourcePath: sourcePath,
          targetPath: targetPath,
          deleteAfterTransfer: false,
          // Long interval to avoid scan logs interfering with check, though start log is immediate
          scanInterval: const Duration(milliseconds: 1000),
        );

        // Check for "Start monitoring" log
        expect(logs.any((l) => l.contains('開始監控')), isTrue);
      });
    });

    // --- Feature 7: Filtering ---
    group('Feature 7: Filtering', () {
      test('7.1: Ignores unsupported file extensions (e.g. .txt)', () async {
        final txt = File(p.join(sourcePath, 'ignore.txt'));
        await txt.writeAsString('content');

        service.start(
          sourcePath: sourcePath,
          targetPath: targetPath,
          deleteAfterTransfer: false,
          scanInterval: const Duration(milliseconds: 50),
        );
        await Future.delayed(const Duration(milliseconds: 400));

        final targetDir = Directory(targetPath);
        expect(targetDir.listSync().isEmpty, isTrue);
      });

      test('7.2: Ignores hidden files (starting with dot)', () async {
        final hidden = File(p.join(sourcePath, '.hidden.jpg'));
        await hidden.writeAsString('content');

        service.start(
          sourcePath: sourcePath,
          targetPath: targetPath,
          deleteAfterTransfer: false,
          scanInterval: const Duration(milliseconds: 50),
        );
        await Future.delayed(const Duration(milliseconds: 400));

        final targetDir = Directory(targetPath);
        expect(targetDir.listSync().isEmpty, isTrue);
      });
    });

    // --- Feature 8: Security ---
    group('Feature 8: Security', () {
      test('8.1: Verifies file content size match after transfer', () async {
        final file = File(p.join(sourcePath, 'sec.jpg'));
        await file.writeAsString('important content');

        service.start(
          sourcePath: sourcePath,
          targetPath: targetPath,
          deleteAfterTransfer: false,
          scanInterval: const Duration(milliseconds: 50),
        );
        await Future.delayed(const Duration(milliseconds: 400));

        final targetFile = File(
          p.join(targetPath, _year(), _month(), 'sec.jpg'),
        );
        expect(targetFile.existsSync(), isTrue);
        expect(await targetFile.length(), equals(await file.length()));
      });
    });

    // --- Step 1: 子資料夾、拍攝時間、原況照片、SHA-256 ---
    group('Recursive scan', () {
      test('transfers photos inside nested folders (DCIM/100APPLE)', () async {
        final nested = Directory(p.join(sourcePath, 'DCIM', '100APPLE'));
        await nested.create(recursive: true);
        final file = File(p.join(nested.path, 'IMG_0001.JPG'));
        await file.writeAsString('nested');
        await file.setLastModified(DateTime(2023, 4, 5));

        _start(service, sourcePath, targetPath);
        await _waitFor(
          () => File(
            p.join(targetPath, '2023', '04', 'IMG_0001.JPG'),
          ).existsSync(),
        );
      });

      test('skips hidden folders and system folders', () async {
        for (final dir in ['.thumbnails', r'$RECYCLE.BIN', '_duplicates']) {
          final d = Directory(p.join(sourcePath, dir));
          await d.create();
          await File(p.join(d.path, 'x.jpg')).writeAsString(dir);
        }
        _start(service, sourcePath, targetPath);
        await Future.delayed(const Duration(milliseconds: 400));
        expect(Directory(targetPath).listSync(), isEmpty);
      });

      test(
        'does not rescan a target folder located inside the source',
        () async {
          final innerTarget = p.join(sourcePath, 'organized');
          final file = File(p.join(sourcePath, 'a.jpg'));
          await file.writeAsString('a');
          await file.setLastModified(DateTime(2022, 1, 1));

          _start(service, sourcePath, innerTarget);
          final dest = File(p.join(innerTarget, '2022', '01', 'a.jpg'));
          await _waitFor(() => dest.existsSync());
          await Future.delayed(const Duration(milliseconds: 400));

          final copies = Directory(
            innerTarget,
          ).listSync(recursive: true).whereType<File>().toList();
          expect(copies.map((f) => p.basename(f.path)), ['a.jpg']);
        },
      );

      test(
        'same file name in two sub folders: both kept, none overwritten',
        () async {
          for (final (dir, content) in [
            ('100APPLE', 'phone A'),
            ('101APPLE', 'phone B'),
          ]) {
            final d = Directory(p.join(sourcePath, dir));
            await d.create();
            final f = File(p.join(d.path, 'IMG_0001.JPG'));
            await f.writeAsString(content);
            await f.setLastModified(DateTime(2021, 6, 1));
          }
          _start(service, sourcePath, targetPath);
          final month = Directory(p.join(targetPath, '2021', '06'));
          await _waitFor(
            () => month.existsSync() && month.listSync().length == 2,
          );
          await Future.delayed(const Duration(milliseconds: 300));

          final contents = month
              .listSync()
              .whereType<File>()
              .map((f) => f.readAsStringSync())
              .toSet();
          expect(contents, {'phone A', 'phone B'});
        },
      );
    });

    group('Capture date', () {
      test('uses EXIF DateTimeOriginal instead of modified time', () async {
        final file = File(p.join(sourcePath, 'exif.jpg'));
        await file.writeAsBytes(_jpegWithExifDate('2019:08:20 10:11:12'));
        await file.setLastModified(DateTime(2024, 1, 1));

        _start(service, sourcePath, targetPath);
        await _waitFor(
          () => File(p.join(targetPath, '2019', '08', 'exif.jpg')).existsSync(),
        );
      });

      test('uses QuickTime creation time for videos', () async {
        final file = File(p.join(sourcePath, 'clip.mov'));
        await file.writeAsBytes(
          _movWithCreation(DateTime.utc(2020, 7, 15, 12)),
        );
        await file.setLastModified(DateTime(2024, 1, 1));

        _start(service, sourcePath, targetPath);
        await _waitFor(
          () => File(p.join(targetPath, '2020', '07', 'clip.mov')).existsSync(),
        );
      });

      test(
        'Live Photo video follows its photo, even with delete enabled',
        () async {
          final photo = File(p.join(sourcePath, 'IMG_5000.JPG'));
          await photo.writeAsBytes(_jpegWithExifDate('2018:12:31 23:59:00'));
          final video = File(p.join(sourcePath, 'IMG_5000.MOV'));
          await video.writeAsString('no mvhd box here');
          await photo.setLastModified(DateTime(2024, 1, 1));
          await video.setLastModified(DateTime(2024, 1, 1));

          _start(service, sourcePath, targetPath, delete: true);
          await _waitFor(
            () =>
                File(
                  p.join(targetPath, '2018', '12', 'IMG_5000.JPG'),
                ).existsSync() &&
                File(
                  p.join(targetPath, '2018', '12', 'IMG_5000.MOV'),
                ).existsSync(),
          );
        },
      );

      test('parseExifDateTime handles valid and empty values', () {
        expect(
          parseExifDateTime('2024:05:12 14:33:21'),
          DateTime(2024, 5, 12, 14, 33, 21),
        );
        expect(parseExifDateTime('0000:00:00 00:00:00'), isNull);
        expect(parseExifDateTime('garbage'), isNull);
        expect(parseExifDateTime(null), isNull);
      });
    });

    group('SHA-256 verification', () {
      test(
        'same name and size but different content is renamed, not skipped',
        () async {
          final existing = File(p.join(targetPath, '2022', '02', 'same.jpg'));
          await existing.create(recursive: true);
          await existing.writeAsString('AAAA');
          final file = File(p.join(sourcePath, 'same.jpg'));
          await file.writeAsString('BBBB');
          await file.setLastModified(DateTime(2022, 2, 2));

          _start(service, sourcePath, targetPath, delete: true);
          final renamed = File(p.join(targetPath, '2022', '02', 'same_1.jpg'));
          await _waitFor(() => renamed.existsSync() && !file.existsSync());
          expect(existing.readAsStringSync(), 'AAAA');
          expect(renamed.readAsStringSync(), 'BBBB');
        },
      );

      test('identical content at destination is skipped', () async {
        final existing = File(p.join(targetPath, '2022', '02', 'dup.jpg'));
        await existing.create(recursive: true);
        await existing.writeAsString('SAME');
        final file = File(p.join(sourcePath, 'dup.jpg'));
        await file.writeAsString('SAME');
        await file.setLastModified(DateTime(2022, 2, 2));

        final transferred = <String>[];
        service.onFileTransferred = transferred.add;
        _start(service, sourcePath, targetPath);
        await _waitFor(() => transferred.isNotEmpty);
        expect(
          Directory(p.join(targetPath, '2022', '02')).listSync().length,
          1,
        );
      });

      test('keeps the original modified time on the copy', () async {
        final file = File(p.join(sourcePath, 'time.jpg'));
        await file.writeAsString('t');
        final when = DateTime(2020, 3, 3, 3, 3, 3);
        await file.setLastModified(when);

        _start(service, sourcePath, targetPath);
        final dest = File(p.join(targetPath, '2020', '03', 'time.jpg'));
        await _waitFor(() => dest.existsSync());
        await Future.delayed(const Duration(milliseconds: 100));
        expect(
          dest.lastModifiedSync().difference(when).inSeconds.abs(),
          lessThan(2),
        );
      });

      test(
        'reports the verified SHA-256 so it can go into the hash index',
        () async {
          final file = File(p.join(sourcePath, 'idx.jpg'));
          await file.writeAsString('index me');
          final verified = <(String, int, int, String)>[];
          service.onFileVerified = (path, size, mtime, sha) =>
              verified.add((path, size, mtime, sha));

          _start(service, sourcePath, targetPath);
          await _waitFor(() => verified.isNotEmpty);

          final (path, size, mtime, sha) = verified.single;
          final dest = File(path);
          expect(p.basename(path), 'idx.jpg');
          expect(size, dest.lengthSync());
          expect(mtime, dest.lastModifiedSync().millisecondsSinceEpoch);
          expect(sha, await sha256OfFile(dest));
        },
      );
    });
  });
}

String _year() => DateTime.now().year.toString();
String _month() => DateTime.now().month.toString().padLeft(2, '0');

void _start(
  FileTransferService s,
  String source,
  String target, {
  bool delete = false,
}) {
  s.start(
    sourcePath: source,
    targetPath: target,
    deleteAfterTransfer: delete,
    scanInterval: const Duration(milliseconds: 50),
  );
}

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final end = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(end)) {
      fail('condition not met within $timeout');
    }
    await Future.delayed(const Duration(milliseconds: 20));
  }
}

/// 最小的 JPEG：SOI + APP1(EXIF, 只有 DateTimeOriginal) + EOI。
List<int> _jpegWithExifDate(String date) {
  final tiff = BytesBuilder();
  void u16(int v) => tiff.add([v & 0xff, v >> 8]);
  void u32(int v) =>
      tiff.add([v & 0xff, (v >> 8) & 0xff, (v >> 16) & 0xff, v >> 24]);
  tiff.add('II*\x00'.codeUnits);
  u32(8); // IFD0 offset
  // IFD0: 1 entry -> ExifIFD pointer
  u16(1);
  u16(0x8769);
  u16(4);
  u32(1);
  u32(26);
  u32(0);
  // ExifIFD at 26: 1 entry -> DateTimeOriginal
  u16(1);
  u16(0x9003);
  u16(2);
  u32(20);
  u32(44);
  u32(0);
  tiff.add([...date.codeUnits, 0]); // at 44, 20 bytes
  final payload = [...'Exif\x00\x00'.codeUnits, ...tiff.toBytes()];
  final len = payload.length + 2;
  return [0xFF, 0xD8, 0xFF, 0xE1, len >> 8, len & 0xff, ...payload, 0xFF, 0xD9];
}

/// 最小的 MOV：ftyp + moov(mvhd v0)。
List<int> _movWithCreation(DateTime utc) {
  final secs = utc.difference(DateTime.utc(1904)).inSeconds;
  List<int> box(String type, List<int> body) {
    final size = body.length + 8;
    return [
      size >> 24,
      (size >> 16) & 0xff,
      (size >> 8) & 0xff,
      size & 0xff,
      ...type.codeUnits,
      ...body,
    ];
  }

  final mvhd = List<int>.filled(100, 0);
  mvhd[4] = (secs >> 24) & 0xff;
  mvhd[5] = (secs >> 16) & 0xff;
  mvhd[6] = (secs >> 8) & 0xff;
  mvhd[7] = secs & 0xff;
  return [
    ...box('ftyp', 'qt  \x00\x00\x00\x00qt  '.codeUnits),
    ...box('moov', box('mvhd', mvhd)),
  ];
}
