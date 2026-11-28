import 'package:path/path.dart' as p;

import 'duplicate_finder.dart';

enum FolderSort { bySize, byPath }

/// 結果樹的一個資料夾。數字含子資料夾加總。
class FolderNode {
  /// 唯一識別（展開狀態用）。
  final String key;

  /// 資料夾的完整路徑。
  final String path;

  /// 顯示名稱；只有一個子資料夾的層會合併，例如 `DCIM/100APPLE`。
  String name;
  final List<FolderNode> children = [];

  /// 直接放在這個資料夾、會被刪除的檔案。
  final List<DeleteItem> files = [];

  /// 會被刪除的份數（含子資料夾）。
  int count = 0;

  /// 可省空間（含子資料夾）。
  int bytes = 0;

  /// 資料夾（含子資料夾）裡每個檔案在別處都有一份。
  bool whole = false;

  FolderNode({required this.key, required this.path, required this.name});

  /// 這個資料夾和它的子資料夾裡所有會被刪除的檔案。
  List<DeleteItem> get allItems => [
    ...files,
    for (final c in children) ...c.allItems,
  ];
}

class DuplicateTree {
  /// 最上層的資料夾列。
  final List<FolderNode> top;
  final int totalCount;
  final int totalBytes;

  /// 直接放有會被刪除檔案的資料夾數。
  final int folderCount;

  const DuplicateTree({
    required this.top,
    required this.totalCount,
    required this.totalBytes,
    required this.folderCount,
  });

  static const empty = DuplicateTree(
    top: [],
    totalCount: 0,
    totalBytes: 0,
    folderCount: 0,
  );
}

/// 把會被刪除的檔案依資料夾分組成樹，跟磁碟上的路徑一樣。
DuplicateTree buildDuplicateTree(DuplicateScanResult result, FolderSort sort) {
  final root = p.normalize(result.root);
  final items = result.deleteItems;
  if (items.isEmpty) return DuplicateTree.empty;

  final rootNode = FolderNode(key: root, path: root, name: p.basename(root));
  final nodes = <String, FolderNode>{root: rootNode};

  FolderNode nodeFor(String folder) {
    final existing = nodes[folder];
    if (existing != null) return existing;
    final parentPath = p.dirname(folder);
    final parent = (parentPath == folder || !p.isWithin(root, folder))
        ? rootNode
        : nodeFor(parentPath);
    final node = FolderNode(
      key: folder,
      path: folder,
      name: p.basename(folder),
    );
    parent.children.add(node);
    nodes[folder] = node;
    return node;
  }

  final folders = <String>{};
  for (final item in items) {
    final folder = p.normalize(item.file.folder);
    folders.add(folder);
    nodeFor(folder).files.add(item);
  }

  // 每個資料夾（含子資料夾）總共有幾個檔案，用來判斷「整個資料夾都有別份」
  final subtreeTotals = <String, int>{};
  result.folderFileCounts.forEach((folder, n) {
    var f = p.normalize(folder);
    while (true) {
      if (nodes.containsKey(f)) {
        subtreeTotals[f] = (subtreeTotals[f] ?? 0) + n;
      }
      if (f == root) break;
      final parent = p.dirname(f);
      if (parent == f || !(p.isWithin(root, parent) || parent == root)) break;
      f = parent;
    }
  });

  void aggregate(FolderNode n) {
    var count = n.files.length;
    var bytes = 0;
    for (final item in n.files) {
      bytes += item.file.size;
    }
    for (final c in n.children) {
      aggregate(c);
      count += c.count;
      bytes += c.bytes;
    }
    n.count = count;
    n.bytes = bytes;
    n.whole = count > 0 && count >= (subtreeTotals[n.path] ?? 0);
  }

  aggregate(rootNode);

  // 沒有直接放檔案、只有一個子資料夾的層合併成一列
  FolderNode compress(FolderNode n) {
    for (var i = 0; i < n.children.length; i++) {
      n.children[i] = compress(n.children[i]);
    }
    if (n != rootNode && n.files.isEmpty && n.children.length == 1) {
      final child = n.children.first;
      child.name = '${n.name}/${child.name}';
      return child;
    }
    return n;
  }

  compress(rootNode);

  void sortNode(FolderNode n) {
    n.children.sort(
      sort == FolderSort.bySize
          ? (a, b) {
              final c = b.bytes.compareTo(a.bytes);
              return c != 0 ? c : a.path.compareTo(b.path);
            }
          : (a, b) => a.path.compareTo(b.path),
    );
    n.files.sort(
      sort == FolderSort.bySize
          ? (a, b) {
              final c = b.file.size.compareTo(a.file.size);
              return c != 0 ? c : a.file.path.compareTo(b.file.path);
            }
          : (a, b) => a.file.path.compareTo(b.file.path),
    );
    for (final c in n.children) {
      sortNode(c);
    }
  }

  sortNode(rootNode);

  final top = <FolderNode>[];
  // 掃描資料夾本身直接放的檔案，另外成一列
  if (rootNode.files.isNotEmpty) {
    final self = FolderNode(key: '$root#self', path: root, name: '（掃描資料夾本身）')
      ..files.addAll(rootNode.files);
    for (final item in self.files) {
      self.bytes += item.file.size;
    }
    self.count = self.files.length;
    self.whole = self.count >= (result.folderFileCounts[root] ?? 0);
    top.add(self);
  }
  top.addAll(rootNode.children);
  if (sort == FolderSort.bySize) {
    top.sort((a, b) => b.bytes.compareTo(a.bytes));
  }

  return DuplicateTree(
    top: top,
    totalCount: rootNode.count,
    totalBytes: rootNode.bytes,
    folderCount: folders.length,
  );
}

enum TreeRowKind { folder, file, more }

/// 畫面上的一列（資料夾、檔案、或「再顯示 200 份」）。
class TreeRow {
  final TreeRowKind kind;
  final int depth;
  final FolderNode node;
  final DeleteItem? item;

  const TreeRow(this.kind, this.depth, this.node, [this.item]);
}

/// 每次展開一個資料夾載入的份數。
const pageSize = 200;

/// 依展開狀態攤平成畫面上的列；只走展開的資料夾，檔案一次最多 [shown] 份。
List<TreeRow> visibleRows(
  DuplicateTree tree,
  Set<String> expanded,
  Map<String, int> shown,
) {
  final rows = <TreeRow>[];
  void walk(FolderNode n, int depth) {
    rows.add(TreeRow(TreeRowKind.folder, depth, n));
    if (!expanded.contains(n.key)) return;
    for (final c in n.children) {
      walk(c, depth + 1);
    }
    final limit = shown[n.key] ?? pageSize;
    for (final item in n.files.take(limit)) {
      rows.add(TreeRow(TreeRowKind.file, depth + 1, n, item));
    }
    if (n.files.length > limit) {
      rows.add(TreeRow(TreeRowKind.more, depth + 1, n));
    }
  }

  for (final n in tree.top) {
    walk(n, 0);
  }
  return rows;
}
