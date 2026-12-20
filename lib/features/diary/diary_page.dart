import 'package:flutter/material.dart';

import '../../data/repositories/diary_repository.dart';
import '../../models/diary_entry.dart';
import '../../models/local_date.dart';
import 'diary_editor_page.dart';
import 'diary_list_model.dart';
import 'diary_trash_detail_page.dart';
import 'diary_txt_exporter.dart';

class DiaryPage extends StatefulWidget {
  const DiaryPage({
    super.key,
    required this.repository,
    this.deleted = false,
    this.refreshToken = 0,
  });
  final DiaryRepository repository;
  final bool deleted;

  final int refreshToken;

  @override
  State<DiaryPage> createState() => _DiaryPageState();
}

class _DiaryPageState extends State<DiaryPage> {
  late final DiaryListModel _model;
  bool _opening = false;
  bool _exporting = false;

  @override
  void initState() {
    super.initState();
    _model = DiaryListModel(widget.repository, deleted: widget.deleted)..load();
  }

  @override
  void didUpdateWidget(covariant DiaryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.refreshToken != oldWidget.refreshToken) _model.load();
  }

  @override
  void dispose() {
    _model.dispose();
    super.dispose();
  }

  Future<void> _openDate(
    LocalDate date, {
    DiaryEntry? entry,
    bool remind = false,
  }) async {
    if (_opening) return;
    setState(() => _opening = true);
    try {
      final existing = entry ?? await widget.repository.findByDate(date);
      if (!mounted) return;
      if (existing != null && remind) {
        final open = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('该日期已有日记'),
            content: const Text('每天可以写一篇日记。是否打开已有日记继续编辑？'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('打开已有日记'),
              ),
            ],
          ),
        );
        if (!mounted || open != true) return;
      }
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => DiaryEditorPage(
            repository: widget.repository,
            date: date,
            entry: existing,
          ),
        ),
      );
      if (mounted) await _model.load();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('打开日记失败，请重试。')));
      }
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  Future<void> _newDiary() async {
    final selected = await showDatePicker(
      context: context,
      initialDate: DateTime.now(),
      firstDate: DateTime(1),
      lastDate: DateTime(9999, 12, 31),
    );
    if (mounted && selected != null) {
      await _openDate(LocalDate.fromDateTime(selected), remind: true);
    }
  }

  Future<void> _openDeleted(DiaryEntry entry) async {
    if (_opening) return;
    setState(() => _opening = true);
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) =>
              DiaryTrashDetailPage(repository: widget.repository, entry: entry),
        ),
      );
      if (mounted) await _model.load();
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  Future<void> _exportTxt() async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      final entries = await widget.repository.listActive();
      if (!mounted) return;
      if (entries.isEmpty) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('没有可导出的日记。')));
        return;
      }

      final result = await const DiaryTxtExporter().export(entries);
      if (!mounted || result == null) return;

      final message = result.failed == 0
          ? '已导出 ${result.written} 篇日记。'
          : '已导出 ${result.written} 篇日记，${result.failed} 篇写入失败。';
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('导出 TXT'),
          content: SelectableText('$message\n\n${result.location}'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('无法导出日记，请检查目录权限或重试。')));
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(widget.deleted ? '日记回收站' : '日记'),
      actions: [
        if (!widget.deleted)
          IconButton(
            tooltip: '新建日记',
            icon: const Icon(Icons.add),
            onPressed: _opening ? null : _newDiary,
          ),
        if (!widget.deleted)
          IconButton(
            tooltip: _exporting ? '正在导出 TXT' : '导出 TXT',
            icon: _exporting
                ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.download_outlined),
            onPressed: _exporting ? null : _exportTxt,
          ),
        if (!widget.deleted)
          IconButton(
            tooltip: '回收站',
            icon: const Icon(Icons.delete_outline),
            onPressed: () async {
              await Navigator.of(context).push<void>(
                MaterialPageRoute(
                  builder: (_) =>
                      DiaryPage(repository: widget.repository, deleted: true),
                ),
              );
              if (mounted) await _model.load();
            },
          ),
        IconButton(
          tooltip: '刷新',
          onPressed: _model.load,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    floatingActionButton: widget.deleted
        ? null
        : FloatingActionButton(
            heroTag: 'diary-write-today',
            onPressed: _opening
                ? null
                : () => _openDate(LocalDate.fromDateTime(DateTime.now())),
            tooltip: '写今天',
            child: const Icon(Icons.edit_outlined),
          ),
    body: ListenableBuilder(
      listenable: _model,
      builder: (context, _) {
        if (_model.loading) {
          return const Center(child: CircularProgressIndicator());
        }
        if (_model.error != null) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(_model.error!),
                TextButton(onPressed: _model.load, child: const Text('重试')),
              ],
            ),
          );
        }
        if (_model.entries.isEmpty) {
          return Center(child: Text(widget.deleted ? '回收站为空' : '暂无日记'));
        }
        return Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 880),
            child: ListView.builder(
              itemCount: _model.entries.length,
              itemBuilder: (context, index) {
                final entry = _model.entries[index];
                final hasTitle = entry.title?.trim().isNotEmpty ?? false;
                final preview = entry.body.trim().isEmpty ? '暂无正文' : entry.body;
                var subtitle = hasTitle ? '${entry.date}\n$preview' : preview;
                if (widget.deleted) {
                  final deletedAt = entry.deletedAt!.toLocal();
                  final localizations = MaterialLocalizations.of(context);
                  final deletedLabel =
                      '${localizations.formatCompactDate(deletedAt)} ${localizations.formatTimeOfDay(TimeOfDay.fromDateTime(deletedAt), alwaysUse24HourFormat: true)}';
                  subtitle = '删除于：$deletedLabel\n$subtitle';
                }
                return ListTile(
                  onTap: _opening
                      ? null
                      : widget.deleted
                      ? () => _openDeleted(entry)
                      : () => _openDate(entry.date, entry: entry),
                  title: Text(hasTitle ? entry.title! : entry.date.toString()),
                  subtitle: Text(
                    subtitle,
                    maxLines: widget.deleted || hasTitle ? 3 : 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  isThreeLine: widget.deleted || hasTitle,
                );
              },
            ),
          ),
        );
      },
    ),
  );
}
