import 'dart:async';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';
import '../models.dart';

class DbService {
  static final DbService _i = DbService._();
  factory DbService() => _i;
  DbService._();

  Database? _db;

  Future<Database> get _database async {
    _db ??= await _open();
    return _db!;
  }

  Future<Database> _open() async {
    final dir = await getDatabasesPath();
    final path = p.join(dir, 'field_monitor.db');
    return openDatabase(
      path,
      version: 2,
      onCreate: (db, _) async {
        await _v1(db);
        await _v2(db);
      },
      onUpgrade: (db, oldV, newV) async {
        if (oldV < 2) await _v2(db);
      },
    );
  }

  Future<void> _v1(Database db) async {
    await db.execute('''
      CREATE TABLE positions (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        agent_id    TEXT NOT NULL,
        agent_name  TEXT NOT NULL,
        mission_code TEXT NOT NULL,
        lat         REAL NOT NULL,
        lon         REAL NOT NULL,
        accuracy    REAL DEFAULT 0,
        heading     REAL DEFAULT 0,
        speed       REAL DEFAULT 0,
        source      TEXT DEFAULT 'gps',
        timestamp   TEXT NOT NULL,
        synced      INTEGER DEFAULT 0
      )
    ''');
    await db.execute('CREATE INDEX idx_synced ON positions(synced)');
  }

  // v2: outgoing alert queue. SOS, check-in, anything we POST to /api/alerts
  // hits this first so it survives connection drops.
  Future<void> _v2(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS pending_alerts (
        id           INTEGER PRIMARY KEY AUTOINCREMENT,
        agent_id     TEXT NOT NULL,
        agent_name   TEXT NOT NULL,
        mission_code TEXT NOT NULL,
        alert_type   TEXT NOT NULL,
        message      TEXT NOT NULL,
        lat          REAL DEFAULT 0,
        lon          REAL DEFAULT 0,
        queued_at    TEXT DEFAULT (strftime('%Y-%m-%dT%H:%M:%SfZ','now'))
      )
    ''');
  }

  Future<void> insertPosition(PositionRecord r) async {
    final db = await _database;
    await db.insert('positions', {
      ...r.toMap(),
      'synced': 0,
    });
  }

  /// Returns up to [limit] unsynced records, oldest first.
  Future<List<PositionRecord>> getUnsynced({int limit = 50}) async {
    final db = await _database;
    final rows = await db.query(
      'positions',
      where: 'synced = 0',
      orderBy: 'id ASC',
      limit: limit,
    );
    return rows.map(PositionRecord.fromMap).toList();
  }

  Future<void> markSynced(List<int> ids) async {
    if (ids.isEmpty) return;
    final db = await _database;
    final placeholders = List.filled(ids.length, '?').join(',');
    await db.rawUpdate(
      'UPDATE positions SET synced=1 WHERE id IN ($placeholders)',
      ids.map((e) => e).toList(),
    );
  }

  /// Mark the N oldest unsynced rows as synced (matches upload batch order).
  Future<void> markOldestNSynced(int n) async {
    if (n <= 0) return;
    final db = await _database;
    await db.rawUpdate(
      'UPDATE positions SET synced=1 WHERE id IN '
      '(SELECT id FROM positions WHERE synced=0 ORDER BY id ASC LIMIT ?)',
      [n],
    );
  }

  /// Remove synced records older than 24 h to keep DB small.
  Future<void> pruneOld() async {
    final db = await _database;
    final cutoff = DateTime.now().subtract(const Duration(hours: 24));
    await db.delete(
      'positions',
      where: 'synced=1 AND timestamp < ?',
      whereArgs: [cutoff.toUtc().toIso8601String()],
    );
  }

  Future<int> unsyncedCount() async {
    final db = await _database;
    final r = await db.rawQuery('SELECT COUNT(*) AS c FROM positions WHERE synced=0');
    return (r.first['c'] as int?) ?? 0;
  }

  // ── Alert queue ─────────────────────────────────────────────────────────
  Future<void> queueAlert({
    required String agentId,
    required String agentName,
    required String missionCode,
    required String alertType,
    required String message,
    double lat = 0,
    double lon = 0,
  }) async {
    final db = await _database;
    await db.insert('pending_alerts', {
      'agent_id': agentId,
      'agent_name': agentName,
      'mission_code': missionCode,
      'alert_type': alertType,
      'message': message,
      'lat': lat,
      'lon': lon,
    });
  }

  Future<List<Map<String, dynamic>>> pendingAlerts({int limit = 20}) async {
    final db = await _database;
    return db.query('pending_alerts', orderBy: 'id ASC', limit: limit);
  }

  Future<void> deleteAlert(int id) async {
    final db = await _database;
    await db.delete('pending_alerts', where: 'id=?', whereArgs: [id]);
  }

  Future<int> pendingAlertCount() async {
    final db = await _database;
    final r = await db.rawQuery('SELECT COUNT(*) AS c FROM pending_alerts');
    return (r.first['c'] as int?) ?? 0;
  }
}
