import 'package:sqlite3/sqlite3.dart';

/// SQLite storage: reading positions, chat history, vector index.
class AppDatabase {
  AppDatabase._(this.db);

  final Database db;

  static const int schemaVersion = 2;

  static AppDatabase open(String path) => _open(sqlite3.open(path));

  static AppDatabase inMemory() => _open(sqlite3.openInMemory());

  static AppDatabase _open(Database connection) {
    final database = AppDatabase._(connection);
    try {
      database._migrate();
      return database;
    } catch (_) {
      connection.close();
      rethrow;
    }
  }

  bool _inTransaction = false;

  T transaction<T>(T Function() action) {
    if (_inTransaction) return action();
    db.execute('BEGIN IMMEDIATE');
    _inTransaction = true;
    try {
      final result = action();
      db.execute('COMMIT');
      return result;
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    } finally {
      _inTransaction = false;
    }
  }

  void _migrate() {
    db.execute('PRAGMA journal_mode=WAL;');
    db.execute('PRAGMA synchronous=NORMAL;');
    db.execute('PRAGMA busy_timeout=5000;');
    db.execute('PRAGMA foreign_keys=ON;');
    db.execute('PRAGMA temp_store=MEMORY;');
    db.execute('CREATE TABLE IF NOT EXISTS schema_meta (key TEXT PRIMARY KEY, value TEXT)');
    transaction(() {
      final versionRows = db.select("SELECT value FROM schema_meta WHERE key='schema_version'");
      final version = versionRows.isEmpty ? 0 : int.parse(versionRows.single['value'] as String);
      if (version > schemaVersion) throw StateError('文档数据库版本过高：$version');
      if (version == schemaVersion) return;
      db.execute('''
CREATE TABLE IF NOT EXISTS reading_position (
  lib_id TEXT, version_id TEXT, page_path TEXT,
  anchor TEXT, offset_ratio REAL, updated_at INTEGER,
  PRIMARY KEY (lib_id, version_id, page_path)
);
CREATE TABLE IF NOT EXISTS chunk (
  id INTEGER PRIMARY KEY,
  lib_id TEXT, version_id TEXT, page_path TEXT, lang TEXT,
  anchor TEXT, breadcrumb TEXT, text TEXT,
  content_hash TEXT, embed_model TEXT, dim INTEGER,
  vector BLOB,
  updated_at INTEGER
);
CREATE INDEX IF NOT EXISTS idx_chunk_scope ON chunk(lib_id, version_id);
CREATE UNIQUE INDEX IF NOT EXISTS idx_chunk_key ON chunk(lib_id, version_id, page_path, lang, anchor, content_hash);
CREATE TABLE IF NOT EXISTS chat_session (
  id TEXT PRIMARY KEY, title TEXT, scope TEXT,
  created_at INTEGER, updated_at INTEGER
);
CREATE TABLE IF NOT EXISTS chat_message (
  id INTEGER PRIMARY KEY, session_id TEXT, role TEXT,
  content TEXT, citations TEXT,
  created_at INTEGER
);
CREATE INDEX IF NOT EXISTS idx_msg_session ON chat_message(session_id);
''');
      db.execute('''
ALTER TABLE chat_message ADD COLUMN stable_id TEXT;
ALTER TABLE chat_message ADD COLUMN reasoning TEXT NOT NULL DEFAULT '';
UPDATE chat_message SET stable_id=lower(hex(randomblob(16))) WHERE stable_id IS NULL;
CREATE UNIQUE INDEX idx_chat_message_stable ON chat_message(stable_id);
CREATE TABLE library_reading_position (
  library_id TEXT NOT NULL, document_id TEXT NOT NULL, anchor TEXT,
  offset_ratio REAL NOT NULL, updated_at INTEGER NOT NULL, op_id TEXT NOT NULL,
  PRIMARY KEY (library_id, document_id)
);
CREATE TABLE library_activity_outbox (
  sequence INTEGER PRIMARY KEY, op_id TEXT NOT NULL UNIQUE,
  kind TEXT NOT NULL, payload TEXT NOT NULL
);
CREATE TABLE library_activity_hidden_session (id TEXT PRIMARY KEY);
''');
      db.execute(
        "INSERT OR REPLACE INTO schema_meta(key, value) VALUES('schema_version', ?)",
        [schemaVersion.toString()],
      );
    });
  }

  // ---- reading position ----

  void saveReadingPosition(String lib, String ver, String page, String? anchor, double ratio) {
    db.execute(
      'INSERT OR REPLACE INTO reading_position VALUES(?,?,?,?,?,?)',
      [lib, ver, page, anchor, ratio, DateTime.now().millisecondsSinceEpoch],
    );
  }

  ({String? anchor, double ratio})? readingPosition(String lib, String ver, String page) {
    final rs = db.select(
      'SELECT anchor, offset_ratio FROM reading_position WHERE lib_id=? AND version_id=? AND page_path=?',
      [lib, ver, page],
    );
    if (rs.isEmpty) return null;
    final row = rs.first;
    return (anchor: row['anchor'] as String?, ratio: (row['offset_ratio'] as num?)?.toDouble() ?? 0);
  }

  /// Flushes WAL pages into the main database file cleanly.
  void checkpoint({bool truncate = false}) {
    try {
      db.execute(truncate ? 'PRAGMA wal_checkpoint(TRUNCATE);' : 'PRAGMA wal_checkpoint(PASSIVE);');
    } catch (_) {}
  }

  void close() {
    checkpoint();
    db.close();
  }
}
