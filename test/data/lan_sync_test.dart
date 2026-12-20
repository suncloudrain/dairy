import 'dart:io';

import 'package:dairy/app/app_dependencies.dart';
import 'package:dairy/data/database/schema.dart';
import 'package:dairy/data/sync/lan_sync.dart';
import 'package:dairy/data/sync/sync_store.dart';
import 'package:dairy/models/local_date.dart';
import 'package:dairy/models/task_period.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

import '../support/test_database.dart';

void main() {
  final date = LocalDate(2026, 12, 18);
  late AppDependencies a;
  late AppDependencies b;
  late SyncStore aStore;
  late SyncStore bStore;

  setUp(() async {
    a = AppDependencies(await openTestDatabase());
    b = AppDependencies(await openTestDatabase());
    aStore = SyncStore(a.database.connection);
    bStore = SyncStore(b.database.connection);
  });

  tearDown(() async {
    await a.close();
    await b.close();
  });

  Future<(LanSyncResult, LanSyncResult)> exchange() async {
    final host = await LanSync(aStore).host(InternetAddress.loopbackIPv4);
    try {
      final invite = LanInvite.parse(await host.invite.code());
      final received = await LanSync(bStore).sync(invite);
      return ((await host.result)!, received);
    } finally {
      await host.close();
    }
  }

  test(
    'bidirectional transfer, multiple pages, deletion and restore',
    () async {
      final diaryId = a.diaries.newId();
      final diary = await a.diaries.save(
        id: diaryId,
        date: date,
        body: '你好\n🍃',
      );
      final taskId = b.tasks.newId();
      await b.tasks.save(
        id: taskId,
        title: '电池',
        period: TaskPeriod.custom(date, 10),
      );
      await b.tasks.setCompleted(taskId, true);
      for (var i = 0; i < 34; i++) {
        await a.diaries.save(id: diaryId, date: date, body: '你好\n🍃$i');
      }

      final (host, guest) = await exchange();
      expect(host.received, 2);
      expect(guest.received, 35);
      final synced = (await b.diaries.findById(diaryId))!;
      expect(synced.body, '你好\n🍃33');
      expect(
        synced.createdAt,
        DateTime.fromMillisecondsSinceEpoch(
          diary.createdAt.millisecondsSinceEpoch,
          isUtc: true,
        ),
      );
      expect((await a.tasks.findById(taskId))!.isCompleted, isTrue);

      final (repeatHost, repeatGuest) = await exchange();
      expect(repeatHost.received, 0);
      expect(repeatGuest.received, 0);
      await a.diaries.softDelete(diaryId);
      await a.tasks.setCompleted(taskId, false);
      await exchange();
      expect(await b.diaries.listActive(), isEmpty);
      expect((await b.diaries.listDeleted()).single.id, diaryId);
      expect((await b.tasks.findById(taskId))!.completedAt, isNull);
      await b.diaries.restore(diaryId);
      await b.tasks.softDelete(taskId);
      await exchange();
      expect((await a.diaries.listActive()).single.id, diaryId);
      expect(await a.tasks.findById(taskId), isNull);
    },
  );

  test(
    'conflicting edit and deletion preserve both sides until chosen',
    () async {
      final id = a.diaries.newId();
      await a.diaries.save(id: id, date: date, body: '原文');
      await exchange();
      await a.diaries.softDelete(id);
      await b.diaries.save(id: id, date: date, body: '离线编辑');
      final (host, guest) = await exchange();
      expect((await a.diaries.listDeleted()).single.body, '原文');
      expect((await b.diaries.listActive()).single.body, '离线编辑');
      expect(guest.conflicts, hasLength(1));
      final conflict = host.conflicts.single;
      final edited = conflict.versions.singleWhere(
        (version) => !version.deleted,
      );
      expect(await aStore.chooseVersion(conflict, edited), isEmpty);

      final (finalHost, finalGuest) = await exchange();
      expect(finalHost.conflicts, isEmpty);
      expect(finalGuest.conflicts, isEmpty);
      expect((await a.diaries.listActive()).single.body, '离线编辑');
      expect((await b.diaries.listActive()).single.body, '离线编辑');
    },
  );

  test('two independent diaries for the same date stay recoverable', () async {
    final aId = a.diaries.newId();
    final bId = b.diaries.newId();
    await a.diaries.save(id: aId, date: date, body: '甲');
    await b.diaries.save(id: bId, date: date, body: '乙');
    final (host, guest) = await exchange();
    expect(host.conflicts.single.blockedDate, date.toString());
    expect(host.conflicts.single.versions.single.fields['body'], '乙');
    expect(guest.conflicts.single.versions.single.fields['body'], '甲');
    expect((await a.diaries.listActive()).single.id, aId);
    expect((await b.diaries.listActive()).single.id, bId);

    await a.diaries.save(id: aId, date: date.addDays(1), body: '甲');
    await exchange();
    expect((await a.diaries.listActive()).map((entry) => entry.body), [
      '甲',
      '乙',
    ]);
    expect((await b.diaries.listActive()).map((entry) => entry.body), [
      '甲',
      '乙',
    ]);
  });

  test(
    'wrong invitation key does not transfer records or consume valid code',
    () async {
      final id = a.diaries.newId();
      await a.diaries.save(id: id, date: date, body: '私密日记');
      final host = await LanSync(aStore).host(InternetAddress.loopbackIPv4);
      try {
        final code = await host.invite.code();
        final start = code.lastIndexOf('/') + 1;
        final changed = code.replaceRange(
          start,
          start + 1,
          code[start] == 'A' ? 'B' : 'A',
        );
        await expectLater(
          LanSync(bStore).sync(LanInvite.parse(changed)),
          throwsFormatException,
        );
        expect(await b.diaries.listActive(), isEmpty);
        expect((await LanSync(bStore).sync(LanInvite.parse(code))).received, 1);
        expect((await host.result)!.received, 0);
      } finally {
        await host.close();
      }
    },
  );

  test(
    'a retry resumes a partly received history and records success',
    () async {
      final id = a.diaries.newId();
      await a.diaries.save(id: id, date: date, body: 'draft');
      await a.diaries.save(id: id, date: date, body: 'final');
      final ids = await aStore.versionIds();
      expect(
        await bStore.receive(await aStore.readVersions(ids.take(1).toList())),
        1,
      );
      expect(await bStore.lastSync(), isNull);
      expect(await b.diaries.listActive(), isEmpty);

      final (_, guest) = await exchange();
      expect(guest.received, 1);
      expect((await b.diaries.listActive()).single.body, 'final');
      expect(await aStore.lastSync(), isNotNull);
      expect(await bStore.lastSync(), isNotNull);
    },
  );

  test(
    'v1 to v2 gives pre-existing records versions and keeps timestamps',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'dairy-migration-',
      );
      try {
        final filename = path.join(directory.path, 'old.sqlite');
        final old = await databaseFactoryFfiNoIsolate.openDatabase(
          filename,
          options: OpenDatabaseOptions(version: 1, onCreate: Schema.create),
        );
        final diaryId = const Uuid().v4();
        final taskId = const Uuid().v4();
        final diary = {
          'id': diaryId,
          'title': null,
          'body': '旧版本',
          'diary_date': date.toString(),
          'created_at': 1200,
          'updated_at': 1500,
          'deleted_at': null,
        };
        final task = {
          'id': taskId,
          'title': '已删除任务',
          'notes': null,
          'task_type': 'DAY',
          'period_start': date.toString(),
          'period_end_exclusive': date.addDays(1).toString(),
          'is_completed': 1,
          'completed_at': 1250,
          'created_at': 1200,
          'updated_at': 1500,
          'deleted_at': 1500,
        };
        await old.insert('diary_entries', diary);
        await old.insert('tasks', task);
        await old.close();

        final upgraded = await openTestDatabase(path: filename);
        try {
          expect(
            (await upgraded.connection.query('diary_entries')).single,
            diary,
          );
          expect((await upgraded.connection.query('tasks')).single, task);
          final store = SyncStore(upgraded.connection);
          final ids = await store.versionIds();
          expect(ids, hasLength(2));
          expect((await store.readVersions(ids)).map((r) => r.recordId), [
            diaryId,
            taskId,
          ]);
          expect(await store.reconcile(), isEmpty);
        } finally {
          await upgraded.close();
        }
      } finally {
        await directory.delete(recursive: true);
      }
    },
  );
}
