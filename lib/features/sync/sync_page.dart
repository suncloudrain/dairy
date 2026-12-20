import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../data/sync/lan_sync.dart';
import '../../data/sync/sync_revision.dart';
import '../../data/sync/sync_store.dart';
import '../../models/local_date.dart';

class SyncPage extends StatefulWidget {
  const SyncPage({super.key, required this.store});

  final SyncStore store;

  @override
  State<SyncPage> createState() => _SyncPageState();
}

class _SyncPageState extends State<SyncPage> {
  final _input = TextEditingController();
  late final _lan = LanSync(widget.store);
  LanSyncHost? _host;
  String? _invite;
  String? _status;
  DateTime? _lastSync;
  List<SyncConflict> _conflicts = [];
  bool _busy = false;
  bool _error = false;

  @override
  void initState() {
    super.initState();
    unawaited(_run(_loadConflicts));
  }

  @override
  void dispose() {
    final host = _host;
    if (host != null) unawaited(host.close());
    _input.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = null;
      _error = false;
    });
    try {
      await action();
    } on FormatException catch (error) {
      if (mounted) _message(error.message.toString(), error: true);
    } on StateError catch (error) {
      if (mounted) _message(error.message.toString(), error: true);
    } catch (_) {
      if (mounted) {
        _message('操作失败。请检查两台设备的网络、VPN 或防火墙，再重试。', error: true);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _message(String message, {bool error = false}) => setState(() {
    _status = message;
    _error = error;
  });

  Future<void> _loadConflicts() async {
    final conflicts = await widget.store.reconcile();
    final lastSync = await widget.store.lastSync();
    if (mounted) {
      setState(() {
        _conflicts = conflicts;
        _lastSync = lastSync;
      });
    }
  }

  Future<void> _startHost() => _run(() async {
    final addresses = await lanAddresses();
    if (!mounted) return;
    if (addresses.isEmpty) throw const FormatException('未找到局域网 IPv4 地址。');
    final address = addresses.length == 1
        ? addresses.single
        : await showDialog<InternetAddress>(
            context: context,
            builder: (context) => SimpleDialog(
              title: const Text('选择与另一台设备互通的地址'),
              children: [
                for (final ip in addresses)
                  SimpleDialogOption(
                    onPressed: () => Navigator.pop(context, ip),
                    child: Text(ip.address),
                  ),
              ],
            ),
          );
    if (address == null || !mounted) return;
    final host = await _lan.host(address);
    final invite = await host.invite.code();
    if (!mounted) {
      await host.close();
      return;
    }
    setState(() {
      _host = host;
      _invite = invite;
    });
    unawaited(_showHostResult(host));
  });

  Future<void> _showHostResult(LanSyncHost host) async {
    final result = await host.result;
    if (!mounted || _host != host) return;
    setState(() {
      _host = null;
      _invite = null;
    });
    if (result == null) {
      _message('配对码已关闭或过期。');
      return;
    }
    _showResult(result);
  }

  Future<void> _stopHost() => _run(() async {
    await _host?.close();
    if (mounted) await _loadConflicts();
  });

  Future<void> _connect() => _run(() async {
    final invite = LanInvite.parse(_input.text);
    _input.clear();
    FocusManager.instance.primaryFocus?.unfocus();
    final result = await _lan.sync(invite);
    if (mounted) _showResult(result);
  });

  void _showResult(LanSyncResult result) => setState(() {
    _conflicts = result.conflicts;
    _lastSync = DateTime.now();
    _error = false;
    _status =
        '同步完成，收到 ${result.received} 个版本，'
        '${result.conflicts.length} 项冲突待处理。';
  });

  void _openConflict(SyncConflict conflict) {
    showDialog<SyncRevision>(
      context: context,
      builder: (context) => _ConflictDialog(conflict: conflict),
    ).then((chosen) {
      if (!mounted || chosen == null) return;
      unawaited(
        _run(() async {
          final conflicts = await widget.store.chooseVersion(conflict, chosen);
          if (!mounted) return;
          setState(() => _conflicts = conflicts);
          _message('已选定版本。下次同步会把这个选择传给另一台设备。');
        }),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final available = !_busy && _host == null;
    return PopScope(
      canPop: available,
      child: Scaffold(
        appBar: AppBar(title: const Text('局域网同步')),
        body: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: ListView(
              padding: const EdgeInsets.all(20),
              children: [
                const Text('让两台设备连接同一个 Wi‑Fi，并在两端打开此页面。'),
                const SizedBox(height: 8),
                const Text('会同步日记、任务及其保存版本，包括已软删除的记录。'),
                if (_lastSync case final time?)
                  Text(
                    '上次同步 ${MaterialLocalizations.of(context).formatShortDate(time)} '
                    '${MaterialLocalizations.of(context).formatTimeOfDay(TimeOfDay.fromDateTime(time))}',
                  ),
                const SizedBox(height: 16),
                if (_invite case final code?) ...[
                  const Text('将配对码输入另一台设备。配对码仅限本次同步，5 分钟有效。'),
                  const SizedBox(height: 8),
                  SelectableText(code),
                  Wrap(
                    spacing: 8,
                    children: [
                      TextButton.icon(
                        onPressed: () =>
                            Clipboard.setData(ClipboardData(text: code)),
                        icon: const Icon(Icons.copy),
                        label: const Text('复制配对码'),
                      ),
                      TextButton(
                        onPressed: _busy ? null : _stopHost,
                        child: const Text('停止共享'),
                      ),
                    ],
                  ),
                ] else ...[
                  OutlinedButton.icon(
                    onPressed: available ? _startHost : null,
                    icon: const Icon(Icons.key_outlined),
                    label: const Text('生成配对码'),
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: _input,
                    enabled: available,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: const InputDecoration(
                      labelText: '另一台设备的配对码',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 8),
                  FilledButton.icon(
                    onPressed: available ? _connect : null,
                    icon: const Icon(Icons.sync),
                    label: const Text('开始双向同步'),
                  ),
                ],
                if (_busy) const LinearProgressIndicator(),
                if (_status case final status?) ...[
                  const SizedBox(height: 12),
                  Semantics(
                    liveRegion: true,
                    child: Text(
                      status,
                      style: TextStyle(
                        color: _error
                            ? Theme.of(context).colorScheme.error
                            : null,
                      ),
                    ),
                  ),
                ],
                if (_conflicts.isNotEmpty) ...[
                  const Divider(height: 32),
                  Text('待处理冲突', style: Theme.of(context).textTheme.titleMedium),
                  for (final conflict in _conflicts)
                    ListTile(
                      title: Text(conflict.versions.first.label),
                      subtitle: Text(
                        conflict.blockedDate == null
                            ? '有多个编辑版本'
                            : '${conflict.blockedDate} 已有日记',
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      enabled: available,
                      onTap: () => _openConflict(conflict),
                    ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ConflictDialog extends StatelessWidget {
  const _ConflictDialog({required this.conflict});

  final SyncConflict conflict;

  @override
  Widget build(BuildContext context) {
    final versions = {
      ?conflict.current?.id: ?conflict.current,
      for (final version in conflict.versions) version.id: version,
    }.values;
    return AlertDialog(
      title: const Text('查看冲突版本'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                conflict.blockedDate == null
                    ? '选择一个版本后，再同步一次即可将选择传给另一台设备。'
                    : '该日期已有日记。你可以复制正文，或先去日记列表改期或删除占用该日期的日记，再回来。',
              ),
              for (final version in versions) ...[
                const Divider(),
                Text(version.id == conflict.current?.id ? '本机当前版本' : '其他版本'),
                Text(
                  version.kind == SyncKind.diary
                      ? '${version.date}'
                      : '${version.fields['period_start']} 至 ${_taskLastDay(version)}'
                            ' · ${version.fields['is_completed'] == 1 ? '已完成' : '未完成'}',
                ),
                if (version.deleted) const Text('此版本已删除'),
                SelectableText(version.label),
                SelectableText(_details(version)),
                Wrap(
                  spacing: 8,
                  children: [
                    TextButton(
                      onPressed: () async {
                        await Clipboard.setData(
                          ClipboardData(text: _details(version)),
                        );
                        if (context.mounted) {
                          ScaffoldMessenger.of(
                            context,
                          ).showSnackBar(const SnackBar(content: Text('已复制')));
                        }
                      },
                      child: Text(
                        version.kind == SyncKind.diary ? '复制正文' : '复制备注',
                      ),
                    ),
                    if (conflict.blockedDate == null)
                      TextButton(
                        onPressed: () => Navigator.pop(context, version),
                        child: const Text('采用此版本'),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  String _details(SyncRevision version) =>
      (version.fields['body'] ?? version.fields['notes']) as String? ?? '';

  String _taskLastDay(SyncRevision version) =>
      LocalDate.parse(version.fields['period_end_exclusive']! as String)
          .addDays(-1)
          .toString();
}
