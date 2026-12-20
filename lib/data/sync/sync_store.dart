import 'dart:convert';

import 'package:sqflite_common/sqlite_api.dart';
import 'package:uuid/uuid.dart';

import 'sync_revision.dart';

/// Stores versions independently of the network and projects accepted versions
/// into the same tables used by the local repositories.
final class SyncStore {
  const SyncStore(this._db);

  final Database _db;

  static Future<void> createTables(Database db) async {
    await db.execute('''
      CREATE TABLE sync_versions (
        sequence INTEGER PRIMARY KEY,
        id TEXT NOT NULL UNIQUE,
        kind TEXT NOT NULL,
        record_id TEXT NOT NULL,
        snapshot TEXT NOT NULL
      )
    ''');
    await db.execute('''
      CREATE INDEX sync_record ON sync_versions(kind, record_id)
    ''');
    await db.execute('''
      CREATE TABLE sync_parents (
        parent TEXT NOT NULL REFERENCES sync_versions(id),
        child TEXT NOT NULL REFERENCES sync_versions(id),
        PRIMARY KEY(parent, child)
      )
    ''');
    await db.execute('''
      CREATE TABLE sync_applied (
        kind TEXT NOT NULL,
        record_id TEXT NOT NULL,
        version TEXT NOT NULL REFERENCES sync_versions(id),
        PRIMARY KEY(kind, record_id)
      )
    ''');
    await db.execute('''
      CREATE TABLE sync_status (
        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
        last_success INTEGER NOT NULL
      )
    ''');
    for (final kind in SyncKind.values) {
      for (final row in await db.query(kind.table, columns: ['id'])) {
        await recordLocal(db, kind, row['id']! as String);
      }
    }
  }

  /// Called by repositories in the same transaction as the business write.
  static Future<void> recordLocal(
    DatabaseExecutor tx,
    SyncKind kind,
    String recordId,
  ) async {
    final version = await _applied(tx, kind, recordId);
    final fields = (await tx.query(
      kind.table,
      where: 'id = ?',
      whereArgs: [recordId],
    )).single;
    final revision = SyncRevision(const Uuid().v4(), kind, [
      if (version != null) version.id,
    ], fields);
    await _insert(tx, revision);
    await _markApplied(tx, revision);
  }

  Future<List<String>> versionIds() async => (await _db.query(
    'sync_versions',
    columns: ['id'],
    orderBy: 'sequence',
  )).map((row) => row['id']! as String).toList();

  Future<List<SyncRevision>> readVersions(List<String> ids) async {
    if (ids.isEmpty) return [];
    final rows = await _db.query(
      'sync_versions',
      columns: ['id', 'snapshot'],
      where: 'id IN (${List.filled(ids.length, '?').join(',')})',
      whereArgs: ids,
    );
    final byId = {for (final row in rows) row['id']: SyncRevision.fromRow(row)};
    return ids.map((id) => byId[id]!).toList();
  }

  /// The sender lists each parent before its children. Each page is durable,
  /// even when another sync is needed to finish the exchange.
  Future<int> receive(List<SyncRevision> incoming) => _db.transaction((
    tx,
  ) async {
    var count = 0;
    for (final revision in incoming) {
      final existing = await _find(tx, revision.id);
      if (existing != null) {
        if (existing.kind != revision.kind ||
            !_sameFields(existing.fields, revision.fields) ||
            existing.parents.length != revision.parents.length ||
            !existing.parents.toSet().containsAll(revision.parents)) {
          throw const FormatException('Version ID reused for different data');
        }
        continue;
      }
      await _insert(tx, revision);
      count++;
    }
    return count;
  });

  Future<List<SyncConflict>> reconcile() => _db.transaction(_reconcile);

  Future<DateTime?> lastSync() async {
    final rows = await _db.query('sync_status', columns: ['last_success']);
    return rows.isEmpty
        ? null
        : DateTime.fromMillisecondsSinceEpoch(
            rows.single['last_success']! as int,
          );
  }

  Future<List<SyncConflict>> completeSync() => _db.transaction((tx) async {
    final conflicts = await _reconcile(tx);
    await tx.insert('sync_status', {
      'singleton': 1,
      'last_success': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    return conflicts;
  });

  Future<List<SyncConflict>> chooseVersion(
    SyncConflict conflict,
    SyncRevision selected,
  ) => _db.transaction((tx) async {
    final tips = await _tips(
      tx,
      kind: selected.kind,
      recordId: selected.recordId,
    );
    final expected = conflict.versions.map((version) => version.id).toSet();
    if (tips.length != expected.length ||
        !tips.every((tip) => expected.contains(tip.id))) {
      throw StateError('冲突已经变化，请重新查看');
    }
    final current = await _applied(tx, selected.kind, selected.recordId);
    if (!expected.contains(selected.id) && selected.id != current?.id) {
      throw StateError('当前版本已经变化，请重新查看');
    }
    if (await _blockedDate(tx, selected) != null) {
      throw StateError('该日期已有日记，请先修改日期或移入回收站');
    }
    final resolved = SyncRevision(
      const Uuid().v4(),
      selected.kind,
      tips.map((tip) => tip.id).toList(),
      selected.fields,
    );
    await _insert(tx, resolved);
    await _apply(tx, resolved);
    return _reconcile(tx);
  });

  static Future<List<SyncConflict>> _reconcile(Transaction tx) async {
    final groups = <(SyncKind, String), List<SyncRevision>>{};
    for (final tip in await _tips(tx)) {
      groups.putIfAbsent((tip.kind, tip.recordId), () => []).add(tip);
    }
    final candidates = <SyncRevision>[];
    final conflicts = <SyncConflict>[];
    for (final versions in groups.values) {
      final first = versions.first;
      final current = await _applied(tx, first.kind, first.recordId);
      if (versions.length == 1) {
        if (current?.id != first.id) candidates.add(first);
      } else {
        conflicts.add(SyncConflict(versions: versions, current: current));
      }
    }

    // Applying a move or deletion may make a date available for another record.
    var pending = candidates;
    while (pending.isNotEmpty) {
      final blocked = <SyncRevision>[];
      for (final revision in pending) {
        if (await _blockedDate(tx, revision) == null) {
          await _apply(tx, revision);
        } else {
          blocked.add(revision);
        }
      }
      if (blocked.length == pending.length) {
        for (final revision in blocked) {
          conflicts.add(
            SyncConflict(
              versions: [revision],
              current: await _applied(tx, revision.kind, revision.recordId),
              blockedDate: revision.date,
            ),
          );
        }
        break;
      }
      pending = blocked;
    }
    return conflicts;
  }

  static bool _sameFields(Map<String, Object?> a, Map<String, Object?> b) =>
      a.length == b.length &&
      a.entries.every(
        (entry) => b.containsKey(entry.key) && b[entry.key] == entry.value,
      );

  static Future<List<SyncRevision>> _tips(
    DatabaseExecutor tx, {
    SyncKind? kind,
    String? recordId,
  }) async => (await tx.rawQuery(
    '''
    SELECT snapshot FROM sync_versions v
    WHERE NOT EXISTS (SELECT 1 FROM sync_parents p WHERE p.parent = v.id)
    ${kind == null ? '' : 'AND kind = ? AND record_id = ?'}
    ORDER BY kind, record_id, sequence
  ''',
    [
      if (kind != null) ...[kind.name, recordId],
    ],
  )).map(SyncRevision.fromRow).toList();

  static Future<SyncRevision?> _find(DatabaseExecutor tx, String id) async {
    final rows = await tx.query(
      'sync_versions',
      columns: ['snapshot'],
      where: 'id = ?',
      whereArgs: [id],
    );
    return rows.isEmpty ? null : SyncRevision.fromRow(rows.single);
  }

  static Future<SyncRevision?> _applied(
    DatabaseExecutor tx,
    SyncKind kind,
    String id,
  ) async {
    final rows = await tx.rawQuery(
      '''
      SELECT v.snapshot FROM sync_applied a JOIN sync_versions v
      ON a.version = v.id WHERE a.kind = ? AND a.record_id = ?
    ''',
      [kind.name, id],
    );
    return rows.isEmpty ? null : SyncRevision.fromRow(rows.single);
  }

  static Future<void> _insert(
    DatabaseExecutor tx,
    SyncRevision revision,
  ) async {
    for (final id in revision.parents) {
      final rows = await tx.query(
        'sync_versions',
        columns: ['kind', 'record_id'],
        where: 'id = ?',
        whereArgs: [id],
      );
      if (rows.isEmpty ||
          rows.single['kind'] != revision.kind.name ||
          rows.single['record_id'] != revision.recordId) {
        throw const FormatException('Unknown parent version');
      }
    }
    await tx.insert('sync_versions', {
      'id': revision.id,
      'kind': revision.kind.name,
      'record_id': revision.recordId,
      'snapshot': jsonEncode(revision.toJson()),
    });
    for (final id in revision.parents) {
      await tx.insert('sync_parents', {'parent': id, 'child': revision.id});
    }
  }

  static Future<String?> _blockedDate(
    DatabaseExecutor tx,
    SyncRevision revision,
  ) async {
    if (revision.kind != SyncKind.diary || revision.deleted) return null;
    final occupied = await tx.query(
      'diary_entries',
      columns: ['id'],
      where: 'diary_date = ? AND deleted_at IS NULL AND id != ?',
      whereArgs: [revision.date, revision.recordId],
      limit: 1,
    );
    return occupied.isEmpty ? null : revision.date;
  }

  static Future<void> _markApplied(
    DatabaseExecutor tx,
    SyncRevision revision,
  ) async {
    await tx.insert('sync_applied', {
      'kind': revision.kind.name,
      'record_id': revision.recordId,
      'version': revision.id,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> _apply(DatabaseExecutor tx, SyncRevision revision) async {
    final updated = await tx.update(
      revision.kind.table,
      revision.fields,
      where: 'id = ?',
      whereArgs: [revision.recordId],
    );
    if (updated == 0) await tx.insert(revision.kind.table, revision.fields);
    await _markApplied(tx, revision);
  }
}
