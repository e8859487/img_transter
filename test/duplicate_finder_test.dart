import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:iphone_img_transfer/duplicate_finder.dart';
import 'package:iphone_img_transfer/duplicate_provider.dart';
import 'package:iphone_img_transfer/duplicate_tree.dart';
import 'package:iphone_img_transfer/hash_index.dart';
import 'package:iphone_img_transfer/transfer_provider.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory tempDir;
  late String root;
  late HashIndex index;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('dup_test_');
    root = tempDir.path;
    index = HashIndex.inMemory();
  });

  tearDown(() async {
    index.close();
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  Future<File> write(String rel, List<int> bytes, {DateTime? modified}) async {
    final f = File(p.join(root, rel));
    await f.parent.create(recursive: true);
    await f.writeAsBytes(bytes);
    if (modified != null) await f.setLastModified(modified);
    return f;
  }

  List<int> bytesOf(String s, [int repeat = 1]) => (s * repeat).codeUnits;

  /// 記下每次被要求 hash 的路徑，再交給真正的 hash 函式。
  ({List<String> hashed, BatchHasher hasher}) countingHasher() {
    final hashed = <String>[];
    return (
      hashed: hashed,
      hasher: (paths, full) async {
        hashed.addAll(paths);
        return hashFilesSync(paths, full);
      },
    );
  }

  Future<Map<String, DateTime?>> noDates(List<String> paths) async => {
    for (final path in paths) path: null,
  };

  group('三段篩', () {
    test('大小相同但內容不同不能算重複；內容相同、檔名不同算重複', () async {
      final a = await write('a/IMG_0001.JPG', bytesOf('A', 1000));
      await write('a/IMG_0002.JPG', bytesOf('B', 1000)); // 同大小、不同內容
      final c = await write('b/copy.JPG', bytesOf('A', 1000)); // 同內容、不同檔名
      await write('b/other.JPG', bytesOf('C', 500)); // 大小不同
      await write('b/note.txt', bytesOf('A', 1000)); // 不是圖片影片
      await write('b/empty.JPG', []); // 0 byte 不算
      await write('b/empty2.JPG', []);

      final finder = DuplicateFinder(index, readDates: noDates);
      final result = await finder.scan(root);

      expect(result.scanned, 4);
      expect(result.groups, hasLength(1));
      expect(result.groups.single.files.map((f) => f.path).toSet(), {
        a.path,
        c.path,
      });
    });

    test('開頭結尾一樣、中間不同：quick_hash 相同但 SHA-256 不同，不算重複', () async {
      final size = quickHashChunk * 3;
      final x = List<int>.filled(size, 1);
      final y = List<int>.filled(size, 1)..[size ~/ 2] = 2;
      final fx = await write('x.MOV', x);
      final fy = await write('y.MOV', y);

      final finder = DuplicateFinder(index, readDates: noDates);
      final result = await finder.scan(root);

      expect(result.groups, isEmpty);
      final ex = index.get(fx.path)!;
      final ey = index.get(fy.path)!;
      expect(ex.quickHash, ey.quickHash);
      expect(ex.sha256, isNotNull);
      expect(ex.sha256, isNot(ey.sha256));
    });

    test('大小沒有跟別人一樣的檔案不會讀內容', () async {
      await write('one.JPG', bytesOf('A', 10));
      await write('two.JPG', bytesOf('B', 20));
      final counter = countingHasher();
      final finder = DuplicateFinder(
        index,
        hasher: counter.hasher,
        readDates: noDates,
      );
      await finder.scan(root);
      expect(counter.hashed, isEmpty);
    });
  });

  group('索引', () {
    test('重掃只算 size 或 mtime 變了的檔案；沒看到的路徑從索引刪掉', () async {
      final a = await write('a/1.JPG', bytesOf('A', 1000));
      await write('b/1.JPG', bytesOf('A', 1000));
      final c = await write('c/1.JPG', bytesOf('A', 1000));
      final gone = await write('d/1.JPG', bytesOf('Z', 77));

      final counter = countingHasher();
      final finder = DuplicateFinder(
        index,
        hasher: counter.hasher,
        readDates: noDates,
      );
      final first = await finder.scan(root);
      expect(first.groups.single.files, hasLength(3));
      expect(first.newlyHashed, 3);

      // 沒有變：完全不用再算
      counter.hashed.clear();
      final second = await finder.scan(root);
      expect(counter.hashed, isEmpty);
      expect(second.newlyHashed, 0);
      expect(second.alreadyIndexed, 4);

      // 改一個檔案、刪一個檔案：只重算改過的那個
      await c.writeAsBytes(bytesOf('B', 1000));
      await c.setLastModified(DateTime(2020, 1, 1));
      await gone.delete();
      counter.hashed.clear();
      final third = await finder.scan(root);
      expect(counter.hashed.toSet(), {c.path});
      expect(third.groups.single.files, hasLength(2));
      expect(index.get(gone.path), isNull);
      expect(index.get(a.path)!.sha256, isNotNull);
    });

    test('轉移時算好的 SHA-256 直接寫進索引，掃描不用再算完整 SHA-256', () async {
      final a = await write('2025/07/IMG_0001.JPG', bytesOf('A', 1000));
      final b = await write('backup/IMG_0001.JPG', bytesOf('A', 1000));
      final sha = hashFilesSync([a.path], true)[a.path]!;
      for (final f in [a, b]) {
        index.recordFile(
          path: f.path,
          size: await f.length(),
          mtime: (await f.lastModified()).millisecondsSinceEpoch,
          sha256: sha,
        );
      }

      final fullHashed = <String>[];
      final finder = DuplicateFinder(
        index,
        hasher: (paths, full) async {
          if (full) fullHashed.addAll(paths);
          return hashFilesSync(paths, full);
        },
        readDates: noDates,
      );
      final result = await finder.scan(root);
      expect(fullHashed, isEmpty);
      expect(result.groups.single.sha256, sha);
    });

    test('取消掃描：丟出 ScanCancelled', () async {
      await write('a.JPG', bytesOf('A', 100));
      await write('b.JPG', bytesOf('A', 100));
      final cancel = CancelToken()..cancel();
      final finder = DuplicateFinder(index, readDates: noDates);
      expect(
        () => finder.scan(root, cancel: cancel),
        throwsA(isA<ScanCancelled>()),
      );
    });
  });

  group('預設保留順序', () {
    DuplicateFile f(String path, {int mtime = 1000}) =>
        DuplicateFile(path: path, size: 10, mtime: mtime);

    test('① 檔名沒有改名後綴優先（即使修改時間較晚、路徑較長）', () {
      final keep = chooseKeep([
        f('/r/2025/07/IMG_4821_1.HEIC', mtime: 1),
        f('/r/some/long/folder/IMG_4821.HEIC', mtime: 999),
      ]);
      expect(keep, '/r/some/long/folder/IMG_4821.HEIC');
    });

    test('改名後綴的判斷：IMG_4821 本身不算有後綴', () {
      expect(
        hasRenameSuffix('/a/IMG_4821.HEIC', ['/b/IMG_4821.HEIC']),
        isFalse,
      );
      expect(hasRenameSuffix('/a/IMG_4821_1.HEIC', ['/b/x.HEIC']), isTrue);
      expect(hasRenameSuffix('/a/photo_2.JPG', ['/b/photo.JPG']), isTrue);
      expect(hasRenameSuffix('/a/photo_2.JPG', ['/b/other.JPG']), isFalse);
    });

    test('② 放在跟拍攝月份相符的 年/月 資料夾優先', () {
      final keep = chooseKeep([
        f('/r/backup/IMG_0001.HEIC', mtime: 1),
        f('/r/2024/01/IMG_0001.HEIC', mtime: 2),
        f('/r/2025/07/IMG_0001.HEIC', mtime: 3),
      ], captureDate: DateTime(2025, 7, 10));
      expect(keep, '/r/2025/07/IMG_0001.HEIC');
    });

    test('② 沒有拍攝時間時用檔案自己的修改時間比對', () {
      final keep = chooseKeep([
        f('/r/a/IMG_0001.JPG', mtime: DateTime(2020).millisecondsSinceEpoch),
        f(
          '/r/2025/07/IMG_0001.JPG',
          mtime: DateTime(2025, 7, 3).millisecondsSinceEpoch,
        ),
      ]);
      expect(keep, '/r/2025/07/IMG_0001.JPG');
    });

    test('③ 修改時間最早', () {
      final keep = chooseKeep([
        f('/r/a/IMG_0001.JPG', mtime: 300),
        f('/r/bb/IMG_0001.JPG', mtime: 100),
      ]);
      expect(keep, '/r/bb/IMG_0001.JPG');
    });

    test('④ 路徑最短', () {
      final keep = chooseKeep([
        f('/r/longer/IMG_0001.JPG'),
        f('/r/a/IMG_0001.JPG'),
      ]);
      expect(keep, '/r/a/IMG_0001.JPG');
    });
  });

  test('原況照片：MOV 保留跟 HEIC 保留那份同資料夾、同檔名的那份', () async {
    final heic = bytesOf('H', 2000);
    final mov = bytesOf('M', 3000);
    final july = DateTime(2025, 7, 10);
    await write('2025/07/IMG_0001.HEIC', heic, modified: july);
    await write('backup/IMG_0001.HEIC', heic, modified: DateTime(2026, 1, 1));
    // 只看 MOV 自己的話，backup 的修改時間較早，會被保留
    await write('2025/07/IMG_0001.MOV', mov, modified: DateTime(2026, 2, 1));
    await write('backup/IMG_0001.MOV', mov, modified: DateTime(2020, 1, 1));

    final finder = DuplicateFinder(index, readDates: noDates);
    final result = await finder.scan(root);

    final keeps = {
      for (final g in result.groups) p.extension(g.keepPath): g.keepPath,
    };
    expect(keeps['.HEIC'], p.join(root, '2025', '07', 'IMG_0001.HEIC'));
    expect(keeps['.MOV'], p.join(root, '2025', '07', 'IMG_0001.MOV'));
  });

  group('資料夾樹', () {
    test('數字含子資料夾加總；整個資料夾都有別份；單一子資料夾合併', () async {
      final data = <String, List<int>>{
        'p1': bytesOf('1', 100),
        'p2': bytesOf('2', 200),
        'p3': bytesOf('3', 300),
      };
      final early = DateTime(2020, 1, 1);
      final late = DateTime(2024, 1, 1);
      // 保留的那份都在 keep/（修改時間較早）
      await write('keep/1.JPG', data['p1']!, modified: early);
      await write('keep/2.JPG', data['p2']!, modified: early);
      await write('keep/3.JPG', data['p3']!, modified: early);
      await write('keep/unique.JPG', bytesOf('U', 50), modified: early);
      // old/DCIM/100APPLE：全部都有別份
      await write('old/DCIM/100APPLE/1.JPG', data['p1']!, modified: late);
      await write('old/DCIM/100APPLE/2.JPG', data['p2']!, modified: late);
      // mixed：一份重複、一份獨有；子資料夾 sub 有一份重複
      await write('mixed/3.JPG', data['p3']!, modified: late);
      await write('mixed/only.JPG', bytesOf('O', 70), modified: late);
      await write('mixed/sub/1.JPG', data['p1']!, modified: late);

      final finder = DuplicateFinder(index, readDates: noDates);
      final result = await finder.scan(root);
      final tree = buildDuplicateTree(result, FolderSort.bySize);

      expect(tree.totalCount, 4);
      expect(tree.totalBytes, 100 + 200 + 300 + 100);
      expect(tree.folderCount, 3);

      final byName = {for (final n in tree.top) n.name: n};
      expect(byName.keys.toSet(), {'old/DCIM/100APPLE', 'mixed'});

      final old = byName['old/DCIM/100APPLE']!;
      expect(old.count, 2);
      expect(old.bytes, 300);
      expect(old.whole, isTrue);

      final mixed = byName['mixed']!;
      expect(mixed.count, 2); // 含子資料夾 sub
      expect(mixed.bytes, 400);
      expect(mixed.whole, isFalse); // only.JPG 沒有別份
      expect(mixed.children.single.name, 'sub');
      expect(mixed.children.single.whole, isTrue);
      expect(mixed.allItems, hasLength(2));

      // 依可省空間排序：mixed (400) 在 old (300) 前面
      expect(tree.top.first.name, 'mixed');
      // 依路徑排序
      final byPath = buildDuplicateTree(result, FolderSort.byPath);
      expect(byPath.top.first.name, 'mixed');
      expect(byPath.top.last.name, 'old/DCIM/100APPLE');

      // 每份旁邊寫保留的那份
      for (final item in mixed.allItems) {
        expect(p.dirname(item.keep.path), p.join(root, 'keep'));
      }
    });

    test('改成保留另一份：原本保留的那份換成被刪除，同組一定留 1 份', () async {
      final a = await write(
        'a/1.JPG',
        bytesOf('A', 10),
        modified: DateTime(2020),
      );
      final b = await write(
        'b/1.JPG',
        bytesOf('A', 10),
        modified: DateTime(2021),
      );
      final finder = DuplicateFinder(index, readDates: noDates);
      final result = await finder.scan(root);
      expect(result.groups.single.keepPath, a.path);

      result.setKeep(b.path);
      final items = result.deleteItems;
      expect(items.single.file.path, a.path);
      expect(items.single.keep.path, b.path);
    });

    test('展開時一次 200 份，再顯示 200 份', () async {
      final result = DuplicateScanResult(
        root: '/r',
        groups: [
          for (var i = 0; i < 450; i++)
            DuplicateGroup(
              sha256: '$i',
              files: [
                DuplicateFile(path: '/r/keep/$i.JPG', size: 1, mtime: 0),
                DuplicateFile(path: '/r/old/$i.JPG', size: 1, mtime: 1),
              ],
              keepPath: '/r/keep/$i.JPG',
            ),
        ],
        folderFileCounts: {'/r/keep': 450, '/r/old': 450},
        scanned: 900,
        alreadyIndexed: 0,
        newlyHashed: 900,
        elapsed: Duration.zero,
        finishedAt: DateTime.now(),
      );
      final tree = buildDuplicateTree(result, FolderSort.bySize);
      final key = tree.top.single.key;

      expect(visibleRows(tree, {}, {}), hasLength(1));
      var rows = visibleRows(tree, {key}, {});
      expect(rows.where((r) => r.kind == TreeRowKind.file), hasLength(200));
      expect(rows.last.kind, TreeRowKind.more);
      rows = visibleRows(tree, {key}, {key: 400});
      expect(rows.where((r) => r.kind == TreeRowKind.file), hasLength(400));
      rows = visibleRows(tree, {key}, {key: 600});
      expect(rows.where((r) => r.kind == TreeRowKind.file), hasLength(450));
      expect(rows.last.kind, TreeRowKind.file);
    });
  });

  group('移到垃圾桶', () {
    test('刪除前內容變了或檔案不見了要跳過，其他移到垃圾桶並從索引移除', () async {
      final keep = await write(
        'a/1.JPG',
        bytesOf('A', 100),
        modified: DateTime(2020),
      );
      final dup1 = await write(
        'b/1.JPG',
        bytesOf('A', 100),
        modified: DateTime(2021),
      );
      final dup2 = await write(
        'c/1.JPG',
        bytesOf('A', 100),
        modified: DateTime(2022),
      );
      final dup3 = await write(
        'd/1.JPG',
        bytesOf('A', 100),
        modified: DateTime(2023),
      );

      final finder = DuplicateFinder(index, readDates: noDates);
      final result = await finder.scan(root);
      expect(result.groups.single.keepPath, keep.path);

      // 掃描後：dup2 內容變了（大小一樣），dup3 不見了
      await dup2.writeAsBytes(bytesOf('X', 100));
      await dup2.setLastModified(DateTime(2025));
      await dup3.delete();

      final trashed = <String>[];
      final logs = <String>[];
      final report = await finder.trashItems(
        result.deleteItems,
        trash: (path) async {
          trashed.add(path);
          await File(path).delete();
        },
        onLog: logs.add,
      );

      expect(trashed, [dup1.path]);
      expect(report.trashed, {dup1.path});
      expect(report.freedBytes, 100);
      expect(
        {for (final s in report.skipped) s.path: s.reason},
        {dup2.path: '掃描後內容變了', dup3.path: '檔案不見了'},
      );
      expect(index.get(dup1.path), isNull);
      expect(keep.existsSync(), isTrue);
      expect(
        logs.any((l) => l.contains('已移到垃圾桶') && l.contains(dup1.path)),
        isTrue,
      );
    });

    test('修改時間變了但內容沒變：重算 SHA-256 後照樣移到垃圾桶', () async {
      await write('a/1.JPG', bytesOf('A', 100), modified: DateTime(2020));
      final dup = await write(
        'b/1.JPG',
        bytesOf('A', 100),
        modified: DateTime(2021),
      );
      final finder = DuplicateFinder(index, readDates: noDates);
      final result = await finder.scan(root);

      await dup.setLastModified(DateTime(2024));
      final trashed = <String>[];
      final report = await finder.trashItems(
        result.deleteItems,
        trash: (path) async => trashed.add(path),
      );
      expect(trashed, [dup.path]);
      expect(report.skipped, isEmpty);
    });

    test('保留的那份不見了就不刪', () async {
      final keep = await write(
        'a/1.JPG',
        bytesOf('A', 100),
        modified: DateTime(2020),
      );
      await write('b/1.JPG', bytesOf('A', 100), modified: DateTime(2021));
      final finder = DuplicateFinder(index, readDates: noDates);
      final result = await finder.scan(root);
      await keep.delete();

      final trashed = <String>[];
      final report = await finder.trashItems(
        result.deleteItems,
        trash: (path) async => trashed.add(path),
      );
      expect(trashed, isEmpty);
      expect(report.skipped.single.reason, '保留的那份不見了或內容變了');
    });
  });

  group('DuplicateNotifier', () {
    late ProviderContainer container;
    late List<String> trashed;

    setUp(() async {
      SharedPreferences.setMockInitialValues({'target_path': root});
      final prefs = await SharedPreferences.getInstance();
      trashed = [];
      container = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          hashIndexProvider.overrideWithValue(index),
          trashFunctionProvider.overrideWithValue((path) async {
            trashed.add(path);
            await File(path).delete();
          }),
        ],
      );
    });

    tearDown(() => container.dispose());

    test('監控中不能掃描', () async {
      await write('a.JPG', bytesOf('A', 10));
      await write('b.JPG', bytesOf('A', 10));
      container.read(monitoringProvider.notifier).state = true;
      final notifier = container.read(duplicateProvider.notifier);

      expect(notifier.scanBlockedReason(), contains('監控中'));
      final reason = await notifier.startScan();
      expect(reason, contains('監控中'));
      expect(container.read(duplicateProvider).phase, DuplicatePhase.idle);
      expect(container.read(duplicateProvider).result, isNull);
    });

    test('預設掃目標資料夾；刪除走注入的移到垃圾桶函式；日誌寫摘要', () async {
      await write('a/1.JPG', bytesOf('A', 10), modified: DateTime(2020));
      final dup = await write(
        'b/1.JPG',
        bytesOf('A', 10),
        modified: DateTime(2021),
      );
      final notifier = container.read(duplicateProvider.notifier);

      expect(await notifier.startScan(), isNull);
      var state = container.read(duplicateProvider);
      expect(state.phase, DuplicatePhase.done);
      expect(state.result!.root, root);
      expect(state.tree.totalCount, 1);

      await notifier.trash(state.tree.top.expand((n) => n.allItems).toList());
      state = container.read(duplicateProvider);
      expect(trashed, [dup.path]);
      expect(state.lastTrash!.trashed, {dup.path});
      expect(state.tree.totalCount, 0);

      final logs = container.read(transferLogsProvider);
      expect(
        logs.first,
        allOf(
          contains('重複檔案摘要'),
          contains('掃描 2 檔'),
          contains('刪除 1 份'),
          contains('跳過 0'),
        ),
      );
    });
  });
}
