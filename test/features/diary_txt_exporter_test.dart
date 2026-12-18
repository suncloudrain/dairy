import 'dart:io';

import 'package:dairy/data/repositories/diary_repository.dart';
import 'package:dairy/features/diary/diary_txt_exporter.dart';
import 'package:dairy/models/local_date.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

import '../support/test_database.dart';

void main() {
  test('exports active diary snapshots as separate UTF-8 files', () async {
    final root = await Directory.systemTemp.createTemp('dairy-txt-test-');
    addTearDown(() => root.delete(recursive: true));
    final database = await openTestDatabase();
    addTearDown(database.close);
    final repository = DiaryRepository(database);
    final titledId = repository.newId();
    final date = LocalDate(2026, 12, 17);
    await repository.save(
      id: titledId,
      date: date,
      title: '旅行',
      body: '你好\n📝\n',
    );
    await repository.save(
      id: repository.newId(),
      date: LocalDate(2026, 12, 16),
      title: null,
      body: '无标题',
    );
    final deletedId = repository.newId();
    await repository.save(
      id: deletedId,
      date: LocalDate(2026, 12, 15),
      title: null,
      body: '在回收站',
    );
    await repository.softDelete(deletedId);

    final exporter = DiaryTxtExporter(pickDirectory: () async => root.path);
    final first = (await exporter.export(await repository.listActive()))!;
    expect(first.written, 2);
    expect(first.failed, 0);
    final titled = File(path.join(first.location, '2026-12-17.txt'));
    expect(await titled.readAsString(), '2026-12-17\n旅行\n\n你好\n📝\n');
    expect(
      await File(path.join(first.location, '2026-12-16.txt')).readAsString(),
      '2026-12-16\n\n无标题',
    );
    expect(await Directory(first.location).list().length, 2);

    await repository.save(id: titledId, date: date, title: '旅行', body: '已修改');
    final second = (await exporter.export(await repository.listActive()))!;
    expect(second.location, isNot(first.location));
    expect(await titled.readAsString(), contains('你好'));
    expect(
      await File(path.join(second.location, '2026-12-17.txt')).readAsString(),
      endsWith('已修改'),
    );

    final canceled = DiaryTxtExporter(pickDirectory: () async => null);
    expect(await canceled.export(await repository.listActive()), isNull);
    expect(await Directory(root.path).list().length, 2);
  });
}
