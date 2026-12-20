import 'dart:convert';

import '../database/diary_queries.dart';
import '../database/task_queries.dart';

enum SyncKind {
  diary('diary_entries'),
  task('tasks');

  const SyncKind(this.table);
  final String table;
}

/// A saved snapshot with the version IDs it was based on.
final class SyncRevision {
  const SyncRevision(this.id, this.kind, this.parents, this.fields);

  factory SyncRevision.fromJson(Object? value) {
    final map = value as Map<String, dynamic>;
    final kind = SyncKind.values.byName(map['kind'] as String);
    final fields = Map<String, Object?>.from(map['fields'] as Map);
    final revision = SyncRevision(
      map['id'] as String,
      kind,
      (map['parents'] as List).cast<String>(),
      fields,
    );
    revision.validate();
    return revision;
  }

  final String id;
  final SyncKind kind;
  final List<String> parents;
  final Map<String, Object?> fields;
  String get recordId => fields['id']! as String;
  String get label =>
      (fields['title'] as String?) ??
      (fields['diary_date'] as String?) ??
      '无标题';
  String? get date => fields['diary_date'] as String?;
  bool get deleted => fields['deleted_at'] != null;

  static bool validId(String value) => RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  ).hasMatch(value);

  void validate() {
    const common = {'id', 'title', 'created_at', 'updated_at', 'deleted_at'};
    final keys = switch (kind) {
      SyncKind.diary => {...common, 'diary_date', 'body'},
      SyncKind.task => {
        ...common,
        'notes',
        'task_type',
        'period_start',
        'period_end_exclusive',
        'is_completed',
        'completed_at',
      },
    };
    if (!validId(id) ||
        !validId(recordId) ||
        parents.contains(id) ||
        parents.any((parent) => !validId(parent)) ||
        parents.toSet().length != parents.length ||
        fields.length != keys.length ||
        !fields.keys.every(keys.contains)) {
      throw const FormatException('Invalid revision');
    }
    if (kind == SyncKind.diary) {
      DiaryQueries.decode(fields);
    } else {
      final task = TaskQueries.decode(fields);
      final flag = fields['is_completed'];
      if (task.title.trim().isEmpty ||
          (flag != 0 && flag != 1) ||
          (task.isCompleted != (task.completedAt != null))) {
        throw const FormatException('Invalid task revision');
      }
    }
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.name,
    'parents': parents,
    'fields': fields,
  };

  factory SyncRevision.fromRow(Map<String, Object?> row) =>
      SyncRevision.fromJson(jsonDecode(row['snapshot']! as String));
}

final class SyncConflict {
  const SyncConflict({
    required this.versions,
    required this.current,
    this.blockedDate,
  });

  final List<SyncRevision> versions;
  final SyncRevision? current;
  final String? blockedDate;
}
