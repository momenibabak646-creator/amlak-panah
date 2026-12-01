import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart' as sq;
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;

/// Local, account-partitioned cache and durable outbox for offline record edits.
///
/// Only properties, customers and followups are cached. Profiles, private notes,
/// manager financials and shared consultant properties are not cached for
/// consultant accounts. The server's RLS remains the final authority.
class LocalStore {
  LocalStore._();

  static sq.Database? _database;
  static bool _ffiInitialized = false;
  static const supportedTables = <String>{'properties', 'customers', 'followups'};

  static Future<void> initialize({String? databasePath}) async {
    if (_database != null) return;

    if (Platform.isWindows || Platform.isLinux) {
      if (!_ffiInitialized) {
        ffi.sqfliteFfiInit();
        sq.databaseFactory = ffi.databaseFactoryFfi;
        _ffiInitialized = true;
      }
    }

    final resolvedPath = databasePath ??
        path.join((await getApplicationSupportDirectory()).path, 'amlak_panah.db');
    await Directory(path.dirname(resolvedPath)).create(recursive: true);

    _database = await sq.openDatabase(
      resolvedPath,
      version: 2,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE local_rows (
            user_id TEXT NOT NULL,
            table_name TEXT NOT NULL,
            row_id TEXT NOT NULL,
            payload TEXT NOT NULL,
            base_payload TEXT,
            remote_exists INTEGER NOT NULL DEFAULT 1,
            updated_at TEXT NOT NULL,
            PRIMARY KEY (user_id, table_name, row_id)
          )
        ''');
        await db.execute('''
          CREATE TABLE sync_queue (
            user_id TEXT NOT NULL,
            table_name TEXT NOT NULL,
            row_id TEXT NOT NULL,
            operation TEXT NOT NULL,
            payload TEXT,
            base_payload TEXT,
            remote_exists INTEGER NOT NULL DEFAULT 0,
            status TEXT NOT NULL DEFAULT 'pending',
            attempts INTEGER NOT NULL DEFAULT 0,
            last_error TEXT,
            created_at TEXT NOT NULL,
            PRIMARY KEY (user_id, table_name, row_id)
          )
        ''');
        await db.execute(
          'CREATE INDEX sync_queue_user_status_idx ON sync_queue(user_id, status, created_at)',
        );
        await db.execute('''
          CREATE TABLE cached_profiles (
            user_id TEXT PRIMARY KEY,
            payload TEXT NOT NULL,
            verified_at TEXT NOT NULL
          )
        ''');
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await db.execute('''
            CREATE TABLE IF NOT EXISTS cached_profiles (
              user_id TEXT PRIMARY KEY,
              payload TEXT NOT NULL,
              verified_at TEXT NOT NULL
            )
          ''');
        }
      },
    );
  }

  static Future<sq.Database> get _db async {
    if (_database == null) await initialize();
    return _database!;
  }

  static String newUuid() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes.map((value) => value.toRadixString(16).padLeft(2, '0')).join();
    return hex.substring(0, 8) +
        '-' + hex.substring(8, 12) +
        '-' + hex.substring(12, 16) +
        '-' + hex.substring(16, 20) +
        '-' + hex.substring(20, 32);
  }

  static String _json(Map<String, dynamic> value) => jsonEncode(value);

  static Map<String, dynamic> _decode(Object? value) {
    if (value == null) return <String, dynamic>{};
    return Map<String, dynamic>.from(jsonDecode(value.toString()) as Map);
  }

  static Future<void> cacheRemoteRows(
    String userId,
    String table,
    List<Map<String, dynamic>> rows, {
    bool includeShared = false,
  }) async {
    if (!supportedTables.contains(table)) return;
    final db = await _db;
    final visibleIds = <String>{};

    await db.transaction((txn) async {
      for (final row in rows) {
        final id = row['id']?.toString();
        final ownerId = row['owner_id']?.toString();
        if (id == null || ownerId == null) continue;
        if (!includeShared && ownerId != userId) continue;

        visibleIds.add(id);
        final queued = await txn.query(
          'sync_queue',
          columns: <String>['row_id'],
          where: 'user_id = ? AND table_name = ? AND row_id = ?',
          whereArgs: <Object>[userId, table, id],
          limit: 1,
        );
        if (queued.isNotEmpty) continue;

        final encoded = _json(row);
        await txn.insert(
          'local_rows',
          <String, Object?>{
            'user_id': userId,
            'table_name': table,
            'row_id': id,
            'payload': encoded,
            'base_payload': encoded,
            'remote_exists': 1,
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          },
          conflictAlgorithm: sq.ConflictAlgorithm.replace,
        );
      }

      // Remove stale remote cache rows after a successful online read. Pending
      // local edits are preserved, and a consultant's old shared cache is purged.
      final cached = await txn.query(
        'local_rows',
        where: 'user_id = ? AND table_name = ?',
        whereArgs: <Object>[userId, table],
      );
      for (final item in cached) {
        final id = item['row_id'].toString();
        if (visibleIds.contains(id)) continue;
        final queued = await txn.query(
          'sync_queue',
          columns: <String>['row_id'],
          where: 'user_id = ? AND table_name = ? AND row_id = ?',
          whereArgs: <Object>[userId, table, id],
          limit: 1,
        );
        if (queued.isEmpty) {
          await txn.delete(
            'local_rows',
            where: 'user_id = ? AND table_name = ? AND row_id = ?',
            whereArgs: <Object>[userId, table, id],
          );
        }
      }
    });
  }

  static Future<List<Map<String, dynamic>>> readRows(
    String userId,
    String table,
  ) async {
    if (!supportedTables.contains(table)) return <Map<String, dynamic>>[];
    final db = await _db;
    final stored = await db.query(
      'local_rows',
      where: 'user_id = ? AND table_name = ?',
      whereArgs: <Object>[userId, table],
    );
    final output = <Map<String, dynamic>>[];
    for (final item in stored) {
      final row = _decode(item['payload']);
      // Offline fallback is deliberately limited to records owned by this
      // account, even if a manager previously cached shared properties.
      if (table == 'properties' && row['owner_id']?.toString() != userId) continue;
      final queue = await db.query(
        'sync_queue',
        columns: <String>['status'],
        where: 'user_id = ? AND table_name = ? AND row_id = ?',
        whereArgs: <Object>[userId, table, item['row_id'].toString()],
        limit: 1,
      );
      if (queue.isNotEmpty) row['_sync_state'] = queue.first['status'];
      output.add(row);
    }
    output.sort((a, b) => (b['created_at'] ?? '').toString().compareTo(
          (a['created_at'] ?? '').toString(),
        ));
    return output;
  }

  static Future<Map<String, dynamic>?> getRow(
    String userId,
    String table,
    String rowId,
  ) async {
    final db = await _db;
    final rows = await db.query(
      'local_rows',
      where: 'user_id = ? AND table_name = ? AND row_id = ?',
      whereArgs: <Object>[userId, table, rowId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final row = _decode(rows.first['payload']);
    final queue = await db.query(
      'sync_queue',
      columns: <String>['status'],
      where: 'user_id = ? AND table_name = ? AND row_id = ?',
      whereArgs: <Object>[userId, table, rowId],
      limit: 1,
    );
    if (queue.isNotEmpty) row['_sync_state'] = queue.first['status'];
    return row;
  }

  static Future<List<Map<String, dynamic>>> overlayPendingRows(
    String userId,
    String table,
    List<Map<String, dynamic>> remoteRows,
  ) async {
    final db = await _db;
    final output = remoteRows.map((row) => Map<String, dynamic>.from(row)).toList();
    final queued = await db.query(
      'sync_queue',
      where: "user_id = ? AND table_name = ? AND status IN ('pending', 'error', 'conflict')",
      whereArgs: <Object>[userId, table],
      orderBy: 'created_at ASC',
    );
    for (final item in queued) {
      final id = item['row_id'].toString();
      final index = output.indexWhere((row) => row['id']?.toString() == id);
      if (item['operation'] == 'delete') {
        if (index >= 0) output.removeAt(index);
        continue;
      }
      final local = await getRow(userId, table, id);
      if (local == null) continue;
      if (index >= 0) {
        output[index] = local;
      } else {
        output.insert(0, local);
      }
    }
    return output;
  }

  static Future<void> queueUpsert(
    String userId,
    String table,
    Map<String, dynamic> payload,
  ) async {
    if (!supportedTables.contains(table)) {
      throw ArgumentError('این جدول برای ذخیره آفلاین پشتیبانی نمی‌شود: ' + table);
    }
    final id = payload['id']?.toString();
    if (id == null || id.isEmpty) throw ArgumentError('شناسه رکورد الزامی است.');

    final db = await _db;
    await db.transaction((txn) async {
      final localRows = await txn.query(
        'local_rows',
        where: 'user_id = ? AND table_name = ? AND row_id = ?',
        whereArgs: <Object>[userId, table, id],
        limit: 1,
      );
      final queueRows = await txn.query(
        'sync_queue',
        where: 'user_id = ? AND table_name = ? AND row_id = ?',
        whereArgs: <Object>[userId, table, id],
        limit: 1,
      );
      final local = localRows.isEmpty ? null : localRows.first;
      final queued = queueRows.isEmpty ? null : queueRows.first;
      final remoteExists = (queued?['remote_exists'] ?? local?['remote_exists'] ?? 0) as int;
      final basePayload = queued?['base_payload']?.toString() ??
          local?['base_payload']?.toString();
      final now = DateTime.now().toUtc().toIso8601String();

      await txn.insert(
        'local_rows',
        <String, Object?>{
          'user_id': userId,
          'table_name': table,
          'row_id': id,
          'payload': _json(payload),
          'base_payload': basePayload,
          'remote_exists': remoteExists,
          'updated_at': now,
        },
        conflictAlgorithm: sq.ConflictAlgorithm.replace,
      );
      await txn.insert(
        'sync_queue',
        <String, Object?>{
          'user_id': userId,
          'table_name': table,
          'row_id': id,
          'operation': 'upsert',
          'payload': _json(payload),
          'base_payload': basePayload,
          'remote_exists': remoteExists,
          'status': 'pending',
          'attempts': 0,
          'last_error': null,
          'created_at': now,
        },
        conflictAlgorithm: sq.ConflictAlgorithm.replace,
      );
    });
  }

  static Future<void> queueDelete(String userId, String table, String rowId) async {
    if (!supportedTables.contains(table)) {
      throw ArgumentError('حذف آفلاین برای این جدول پشتیبانی نمی‌شود: ' + table);
    }
    final db = await _db;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'local_rows',
        where: 'user_id = ? AND table_name = ? AND row_id = ?',
        whereArgs: <Object>[userId, table, rowId],
        limit: 1,
      );
      if (rows.isEmpty) {
        throw StateError('برای حذف آفلاین، رکورد باید قبلاً در دستگاه بارگذاری شده باشد.');
      }
      final row = rows.first;
      final remoteExists = row['remote_exists'] == 1;
      if (!remoteExists) {
        await txn.delete(
          'sync_queue',
          where: 'user_id = ? AND table_name = ? AND row_id = ?',
          whereArgs: <Object>[userId, table, rowId],
        );
        await txn.delete(
          'local_rows',
          where: 'user_id = ? AND table_name = ? AND row_id = ?',
          whereArgs: <Object>[userId, table, rowId],
        );
        return;
      }

      final now = DateTime.now().toUtc().toIso8601String();
      await txn.insert(
        'sync_queue',
        <String, Object?>{
          'user_id': userId,
          'table_name': table,
          'row_id': rowId,
          'operation': 'delete',
          'payload': null,
          'base_payload': row['base_payload'],
          'remote_exists': 1,
          'status': 'pending',
          'attempts': 0,
          'last_error': null,
          'created_at': now,
        },
        conflictAlgorithm: sq.ConflictAlgorithm.replace,
      );
      await txn.delete(
        'local_rows',
        where: 'user_id = ? AND table_name = ? AND row_id = ?',
        whereArgs: <Object>[userId, table, rowId],
      );
    });
  }

  static Future<List<Map<String, dynamic>>> pendingItems(String userId) async {
    final db = await _db;
    final rows = await db.query(
      'sync_queue',
      where: "user_id = ? AND status = 'pending'",
      whereArgs: <Object>[userId],
      orderBy: 'created_at ASC',
    );
    return rows.map((item) {
      final result = Map<String, dynamic>.from(item);
      result['payload'] = item['payload'] == null ? null : _decode(item['payload']);
      result['base_payload'] =
          item['base_payload'] == null ? null : _decode(item['base_payload']);
      return result;
    }).toList();
  }

  static Future<void> markSyncedUpsert(
    String userId,
    String table,
    String rowId,
    Map<String, dynamic> saved,
  ) async {
    final db = await _db;
    final encoded = _json(saved);
    await db.transaction((txn) async {
      await txn.insert(
        'local_rows',
        <String, Object?>{
          'user_id': userId,
          'table_name': table,
          'row_id': rowId,
          'payload': encoded,
          'base_payload': encoded,
          'remote_exists': 1,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        },
        conflictAlgorithm: sq.ConflictAlgorithm.replace,
      );
      await txn.delete(
        'sync_queue',
        where: 'user_id = ? AND table_name = ? AND row_id = ?',
        whereArgs: <Object>[userId, table, rowId],
      );
    });
  }

  static Future<void> markSyncedDelete(
    String userId,
    String table,
    String rowId,
  ) async {
    final db = await _db;
    await db.transaction((txn) async {
      await txn.delete(
        'local_rows',
        where: 'user_id = ? AND table_name = ? AND row_id = ?',
        whereArgs: <Object>[userId, table, rowId],
      );
      await txn.delete(
        'sync_queue',
        where: 'user_id = ? AND table_name = ? AND row_id = ?',
        whereArgs: <Object>[userId, table, rowId],
      );
    });
  }

  static Future<void> markConflict(
    String userId,
    String table,
    String rowId,
    String reason,
  ) async {
    final db = await _db;
    await db.update(
      'sync_queue',
      <String, Object?>{'status': 'conflict', 'last_error': reason},
      where: 'user_id = ? AND table_name = ? AND row_id = ?',
      whereArgs: <Object>[userId, table, rowId],
    );
  }

  static Future<void> markFailure(
    String userId,
    String table,
    String rowId,
    String reason,
  ) async {
    final db = await _db;
    await db.rawUpdate(
      '''
      UPDATE sync_queue
      SET status = 'error', attempts = attempts + 1, last_error = ?
      WHERE user_id = ? AND table_name = ? AND row_id = ?
      ''',
      <Object>[reason, userId, table, rowId],
    );
  }

  static Future<void> retryFailed(String userId) async {
    final db = await _db;
    await db.update(
      'sync_queue',
      <String, Object?>{'status': 'pending', 'last_error': null},
      where: "user_id = ? AND status = 'error'",
      whereArgs: <Object>[userId],
    );
  }

  static Future<Map<String, int>> counts(String userId) async {
    final db = await _db;
    final rows = await db.rawQuery(
      'SELECT status, COUNT(*) AS total FROM sync_queue WHERE user_id = ? GROUP BY status',
      <Object>[userId],
    );
    final result = <String, int>{'pending': 0, 'error': 0, 'conflict': 0};
    for (final row in rows) {
      result[row['status'].toString()] = (row['total'] as num).toInt();
    }
    return result;
  }

  static Future<void> saveCachedProfile(
    String userId,
    Map<String, dynamic> profile,
  ) async {
    final db = await _db;
    await db.insert(
      'cached_profiles',
      <String, Object?>{
        'user_id': userId,
        'payload': _json(profile),
        'verified_at': DateTime.now().toUtc().toIso8601String(),
      },
      conflictAlgorithm: sq.ConflictAlgorithm.replace,
    );
  }

  static Future<Map<String, dynamic>?> getCachedProfile(
    String userId, {
    Duration maxAge = const Duration(hours: 8),
  }) async {
    final db = await _db;
    final rows = await db.query(
      'cached_profiles',
      where: 'user_id = ?',
      whereArgs: <Object>[userId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final verifiedAt = DateTime.tryParse(rows.first['verified_at'].toString());
    if (verifiedAt == null || DateTime.now().toUtc().difference(verifiedAt) > maxAge) {
      return null;
    }
    return _decode(rows.first['payload']);
  }

  static Future<void> close() async {
    await _database?.close();
    _database = null;
  }

  static Future<void> clearForTesting() async {
    final db = await _db;
    await db.delete('sync_queue');
    await db.delete('local_rows');
  }
}
