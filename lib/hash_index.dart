import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

/// 索引裡一個檔案的紀錄。
class IndexEntry {
  final String path;
  final String folder;
  final int size;

  /// 修改時間（毫秒）。
  final int mtime;
  final String? quickHash;
  final String? sha256;

  const IndexEntry({
    required this.path,
    required this.folder,
    required this.size,
    required this.mtime,
    this.quickHash,
    this.sha256,
  });
}

/// 找重複檔案用的 hash 索引，存成一個 SQLite 檔（放在 App 自己的資料夾，不寫進照片資料夾）。
///
/// 表 `files`：path（主鍵）、folder、size、mtime、quick_hash、sha256、last_seen。
/// size 或 mtime 變了，quick_hash 和 sha256 會清掉，下次掃描重算。
class HashIndex {
  final Database _db;

  HashIndex._(this._db) {
    _db.execute('''
      CREATE TABLE IF NOT EXISTS files (
        path TEXT PRIMARY KEY,
        folder TEXT NOT NULL,
        size INTEGER NOT NULL,
        mtime INTEGER NOT NULL,
        quick_hash TEXT,
        sha256 TEXT,
        last_seen INTEGER NOT NULL DEFAULT 0
      )
    ''');
    _db.execute('CREATE INDEX IF NOT EXISTS files_size ON files(size)');
    _db.execute('CREATE INDEX IF NOT EXISTS files_sha256 ON files(sha256)');
    _db.execute('CREATE INDEX IF NOT EXISTS files_folder ON files(folder)');
  }

  factory HashIndex.open(String dbPath) {
    final db = sqlite3.open(dbPath);
    db.execute('PRAGMA journal_mode = WAL');
    db.execute('PRAGMA synchronous = NORMAL');
    return HashIndex._(db);
  }

  factory HashIndex.inMemory() => HashIndex._(sqlite3.openInMemory());

  void close() => _db.close();

  /// 路徑在 [root] 底下（含子資料夾）的 SQL 條件，搭配 [_rootArgs]。
  static const _underRoot = 'substr(path, 1, ?) = ?';

  static List<Object> _rootArgs(String root) {
    final prefix = rootPrefix(root);
    return [prefix.length, prefix];
  }

  /// [root] 加上結尾的路徑分隔符號，用來比對「在這個資料夾底下」。
  static String rootPrefix(String root) {
    final normalized = p.normalize(root);
    return normalized.endsWith(p.separator)
        ? normalized
        : '$normalized${p.separator}';
  }

  IndexEntry? get(String path) {
    final rows = _db.select(
      'SELECT path, folder, size, mtime, quick_hash, sha256 FROM files WHERE path = ?',
      [path],
    );
    return rows.isEmpty ? null : _entry(rows.first);
  }

  /// [root] 底下所有已建索引的檔案：path → (size, mtime)。
  Map<String, (int, int)> statsUnder(String root) {
    final rows = _db.select(
      'SELECT path, size, mtime FROM files WHERE $_underRoot',
      _rootArgs(root),
    );
    return {
      for (final r in rows)
        r['path'] as String: (r['size'] as int, r['mtime'] as int),
    };
  }

  /// 記錄掃描看到的檔案。size 或 mtime 跟索引不同時清掉舊的 hash。
  void upsertSeen(
    Iterable<({String path, int size, int mtime})> files,
    int seenAt,
  ) {
    final stmt = _db.prepare('''
      INSERT INTO files (path, folder, size, mtime, last_seen)
      VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(path) DO UPDATE SET
        quick_hash = CASE WHEN files.size = excluded.size AND files.mtime = excluded.mtime
                          THEN files.quick_hash ELSE NULL END,
        sha256 = CASE WHEN files.size = excluded.size AND files.mtime = excluded.mtime
                      THEN files.sha256 ELSE NULL END,
        folder = excluded.folder,
        size = excluded.size,
        mtime = excluded.mtime,
        last_seen = excluded.last_seen
    ''');
    _transaction(() {
      for (final f in files) {
        stmt.execute([f.path, p.dirname(f.path), f.size, f.mtime, seenAt]);
      }
    });
    stmt.close();
  }

  /// 轉移成功時呼叫：已經算好 SHA-256，直接寫進索引，以後不用再算。
  void recordFile({
    required String path,
    required int size,
    required int mtime,
    required String sha256,
  }) {
    _db.execute(
      '''
      INSERT INTO files (path, folder, size, mtime, sha256)
      VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(path) DO UPDATE SET
        folder = excluded.folder, size = excluded.size, mtime = excluded.mtime,
        quick_hash = NULL, sha256 = excluded.sha256
      ''',
      [path, p.dirname(path), size, mtime, sha256],
    );
  }

  void setQuickHashes(Map<String, String> hashes) =>
      _setColumn('quick_hash', hashes);

  void setSha256s(Map<String, String> hashes) => _setColumn('sha256', hashes);

  void _setColumn(String column, Map<String, String> values) {
    if (values.isEmpty) return;
    final stmt = _db.prepare('UPDATE files SET $column = ? WHERE path = ?');
    _transaction(() {
      values.forEach((path, value) => stmt.execute([value, path]));
    });
    stmt.close();
  }

  void remove(String path) =>
      _db.execute('DELETE FROM files WHERE path = ?', [path]);

  void removeAll(Iterable<String> paths) {
    final stmt = _db.prepare('DELETE FROM files WHERE path = ?');
    _transaction(() {
      for (final path in paths) {
        stmt.execute([path]);
      }
    });
    stmt.close();
  }

  /// 第 2 段候選：大小跟別的檔案相同、還沒有 quick_hash 的檔案。
  List<String> quickHashCandidates(String root) {
    final args = _rootArgs(root);
    final rows = _db.select(
      '''
      SELECT path FROM files
      WHERE $_underRoot AND quick_hash IS NULL AND size IN (
        SELECT size FROM files WHERE $_underRoot GROUP BY size HAVING COUNT(*) > 1
      )
      ''',
      [...args, ...args],
    );
    return [for (final r in rows) r['path'] as String];
  }

  /// 第 3 段候選：大小和 quick_hash 都跟別的檔案相同、還沒有 SHA-256 的檔案。
  List<String> fullHashCandidates(String root) {
    final args = _rootArgs(root);
    final rows = _db.select(
      '''
      SELECT f.path AS path FROM files f
      WHERE substr(f.path, 1, ?) = ? AND f.sha256 IS NULL AND f.quick_hash IS NOT NULL
        AND EXISTS (
          SELECT 1 FROM files g
          WHERE substr(g.path, 1, ?) = ? AND g.size = f.size
            AND g.quick_hash = f.quick_hash AND g.path <> f.path
        )
      ''',
      [...args, ...args],
    );
    return [for (final r in rows) r['path'] as String];
  }

  /// 重複組：[root] 底下 sha256 出現 2 次以上的檔案，依 sha256 排好。
  List<IndexEntry> duplicateEntries(String root) {
    final args = _rootArgs(root);
    final rows = _db.select(
      '''
      SELECT path, folder, size, mtime, quick_hash, sha256 FROM files
      WHERE $_underRoot AND sha256 IN (
        SELECT sha256 FROM files
        WHERE $_underRoot AND sha256 IS NOT NULL
        GROUP BY sha256 HAVING COUNT(*) > 1
      )
      ORDER BY sha256, path
      ''',
      [...args, ...args],
    );
    return [for (final r in rows) _entry(r)];
  }

  /// [root] 底下每個資料夾（只算直接放在裡面的）有幾個檔案。
  Map<String, int> fileCountByFolder(String root) {
    final rows = _db.select(
      'SELECT folder, COUNT(*) AS n FROM files WHERE $_underRoot GROUP BY folder',
      _rootArgs(root),
    );
    return {for (final r in rows) r['folder'] as String: r['n'] as int};
  }

  /// [root] 底下所有檔案的路徑。
  List<String> pathsUnder(String root) {
    final rows = _db.select(
      'SELECT path FROM files WHERE $_underRoot',
      _rootArgs(root),
    );
    return [for (final r in rows) r['path'] as String];
  }

  int get count =>
      _db.select('SELECT COUNT(*) AS n FROM files').first['n'] as int;

  void _transaction(void Function() body) {
    _db.execute('BEGIN');
    try {
      body();
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  static IndexEntry _entry(Row r) => IndexEntry(
    path: r['path'] as String,
    folder: r['folder'] as String,
    size: r['size'] as int,
    mtime: r['mtime'] as int,
    quickHash: r['quick_hash'] as String?,
    sha256: r['sha256'] as String?,
  );
}
