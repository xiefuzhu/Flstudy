import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/providers.dart';
import '../../flashcards/backup_import.dart';
import '../../sync/sync_controller.dart';

/// 设置页「学习同步与迁移」分区：同步服务地址、一次性配对码绑定/解绑、状态与冲突处理、旧库备份导入。
class LearningSyncSection extends ConsumerStatefulWidget {
  const LearningSyncSection({super.key, required this.platform});

  final TargetPlatform platform;

  @override
  ConsumerState<LearningSyncSection> createState() => _LearningSyncSectionState();
}

class _LearningSyncSectionState extends ConsumerState<LearningSyncSection> {
  final _urlCtrl = TextEditingController();
  final _codeCtrl = TextEditingController();
  final _deviceCtrl = TextEditingController();
  bool _pairing = false;
  bool _syncing = false;

  @override
  void initState() {
    super.initState();
    final st = ref.read(syncStatusProvider);
    _urlCtrl.text = st.serverUrl;
    _deviceCtrl.text = st.deviceName ?? _defaultDeviceName(widget.platform);
  }

  static String _defaultDeviceName(TargetPlatform p) => switch (p) {
        TargetPlatform.android => 'Android 设备',
        TargetPlatform.macOS => 'macOS 电脑',
        TargetPlatform.windows => 'Windows 电脑',
        _ => '客户端设备',
      };

  @override
  void dispose() {
    _urlCtrl.dispose();
    _codeCtrl.dispose();
    _deviceCtrl.dispose();
    super.dispose();
  }

  Future<void> _pair() async {
    final url = _urlCtrl.text.trim();
    final code = _codeCtrl.text.trim();
    final name = _deviceCtrl.text.trim().isEmpty ? _defaultDeviceName(widget.platform) : _deviceCtrl.text.trim();
    if (url.isEmpty || code.isEmpty) {
      ref.read(noticeProvider.notifier).show('请输入同步服务地址和一次性配对码', isError: true);
      return;
    }

    final syncCtl = ref.read(syncControllerProvider);
    var uploadLocal = false;
    if (syncCtl.hasLocalData()) {
      final choice = await showDialog<bool>(
        context: context,
        builder: (ctx) => ContentDialog(
          title: const Text('发现本机已有学习记录'),
          content: const Text('是否将本机已有的路线、进度和闪卡上传到即将绑定的账号？若选择「仅拉取云端」，将清空本机离线数据并以服务端为准。'),
          actions: [
            Button(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('仅拉取云端')),
            FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('上传本机数据')),
          ],
        ),
      );
      if (choice == null || !mounted) return;
      uploadLocal = choice;
    }

    setState(() => _pairing = true);
    try {
      await syncCtl.pair(serverUrl: url, code: code, deviceName: name, uploadLocalData: uploadLocal);
      _codeCtrl.clear();
      if (mounted) {
        ref.read(noticeProvider.notifier).show('配对成功，已开始同步学习数据');
      }
    } catch (e) {
      if (mounted) {
        ref.read(noticeProvider.notifier).show('配对失败：$e', isError: true);
      }
    } finally {
      if (mounted) setState(() => _pairing = false);
    }
  }

  Future<void> _unbind() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => ContentDialog(
        title: const Text('确认解除设备绑定'),
        content: const Text('解除绑定会删除本机设备令牌，并清空本地学习库与待同步队列（云端数据保留）。确定继续吗？'),
        actions: [
          Button(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('解除绑定')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await ref.read(syncControllerProvider).unbind();
    ref.read(noticeProvider.notifier).show('已解除绑定并清空本地学习库');
  }

  Future<void> _importMc00FlashBackup() async {
    final res = await FilePicker.pickFiles(
      dialogTitle: '选择 mc00Flash 完整备份 (.json)',
      type: FileType.custom,
      allowedExtensions: const ['json'],
    );
    if (res == null || res.files.isEmpty || res.files.single.path == null) return;
    final db = ref.read(learningDatabaseProvider);
    final st = ref.read(syncStatusProvider);
    try {
      final text = await File(res.files.single.path!).readAsString();
      final plan = planBackupImport(db, text);
      if (!mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => ContentDialog(
          title: const Text('旧闪卡备份导入预览'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('导入目标账号：${st.isBound ? (st.accountName ?? st.accountId) : '本机离线学习库'}'),
              const SizedBox(height: 8),
              Text('卡组 ${plan.counts['decks']} · 卡片 ${plan.counts['cards']} · 排程 ${plan.counts['reviewStates']} · 日志 ${plan.counts['logs']}'),
              Text('预计新增 ${plan.newRecords} 条，跳过重复 ${plan.duplicates} 条，内容冲突 ${plan.conflicts.length} 条'),
              if (plan.recomputedLearningKeys > 0)
                Text('按上海学习日重算学习中计数：${plan.recomputedLearningKeys} 张'),
            ],
          ),
          actions: [
            Button(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('确认导入')),
          ],
        ),
      );
      if (ok == true) {
        final out = commitBackupImport(db, plan);
        ref.read(noticeProvider.notifier).show('已导入 ${out.inserted} 条记录，冲突 ${out.conflicts} 条');
        setState(() {});
      }
    } on BackupFormatException catch (e) {
      ref.read(noticeProvider.notifier).show(e.toString(), isError: true, title: '备份格式校验失败');
    } catch (e) {
      ref.read(noticeProvider.notifier).show('导入失败：$e', isError: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(syncStatusProvider);
    final syncCtl = ref.read(syncControllerProvider);
    final db = ref.watch(learningDatabaseProvider);
    final conflicts = db.conflicts();
    final theme = FluentTheme.of(context);
    final muted = theme.resources.textFillColorSecondary;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('学习同步与迁移', style: theme.typography.subtitle),
        const SizedBox(height: 4),
        Text(
          '连接自托管学习服务以在 Windows、macOS、Android 之间实时同步；双账号各自隔离，每台设备绑定一个账号。',
          style: TextStyle(fontSize: 12.5, color: muted),
        ),
        const SizedBox(height: 16),

        if (!st.isBound)
          Card(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('绑定同步账号', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                const SizedBox(height: 10),
                const Text('服务地址（HTTPS）', style: TextStyle(fontSize: 12.5)),
                const SizedBox(height: 4),
                TextBox(
                  key: const ValueKey('sync-server-url-field'),
                  controller: _urlCtrl,
                  placeholder: 'https://learning.example.com',
                ),
                const SizedBox(height: 10),
                const Text('一次性配对码（服务端脚本签发）', style: TextStyle(fontSize: 12.5)),
                const SizedBox(height: 4),
                TextBox(
                  key: const ValueKey('sync-pair-code-field'),
                  controller: _codeCtrl,
                  placeholder: '输入 8 位配对码',
                ),
                const SizedBox(height: 10),
                const Text('本机设备名称', style: TextStyle(fontSize: 12.5)),
                const SizedBox(height: 4),
                TextBox(controller: _deviceCtrl),
                const SizedBox(height: 12),
                Row(
                  children: [
                    FilledButton(
                      key: const ValueKey('sync-pair-submit-btn'),
                      onPressed: _pairing ? null : _pair,
                      child: Text(_pairing ? '正在配对…' : '配对并开始同步'),
                    ),
                  ],
                ),
              ],
            ),
          )
        else
          Card(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '已绑定账号：${st.accountName ?? st.accountId}（${st.accountId}）',
                        style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
                      ),
                    ),
                    Text(st.connection.label, style: TextStyle(fontSize: 12.5, color: muted)),
                  ],
                ),
                const SizedBox(height: 6),
                Text('服务地址：${st.serverUrl}', style: TextStyle(fontSize: 12.5, color: muted)),
                Text('设备标识：${st.deviceName ?? ''} (${st.deviceId ?? '-'})', style: TextStyle(fontSize: 12.5, color: muted)),
                Text(
                  '最近成功同步：${st.lastSyncedAt == null ? '尚未同步' : st.lastSyncedAt!.toLocal().toString().substring(0, 19)}',
                  style: TextStyle(fontSize: 12.5, color: muted),
                ),
                Text(
                  '待同步操作：${st.pendingCount} 条 · 待处理冲突：${st.conflictCount} 条',
                  style: TextStyle(fontSize: 12.5, color: muted),
                ),
                if (st.lastError != null) ...[
                  const SizedBox(height: 6),
                  Text('状态提示：${st.lastError}', style: TextStyle(fontSize: 12.5, color: Colors.red)),
                ],
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton(
                      onPressed: _syncing || st.connection == SyncConnectionState.revoked
                          ? null
                          : () async {
                              setState(() => _syncing = true);
                              await syncCtl.syncNow();
                              if (mounted) setState(() => _syncing = false);
                            },
                      child: Text(_syncing ? '正在同步…' : '立即同步'),
                    ),
                    Button(
                      onPressed: _unbind,
                      child: const Text('解除绑定'),
                    ),
                  ],
                ),
              ],
            ),
          ),

        if (conflicts.isNotEmpty) ...[
          const SizedBox(height: 14),
          Card(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('待处理冲突 (${conflicts.length})', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                const SizedBox(height: 8),
                for (final c in conflicts)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${c['entity']} / ${c['record_id']}',
                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                        ),
                        if (c['message'] != null)
                          Text(c['message'] as String, style: TextStyle(fontSize: 12, color: muted)),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 8,
                          children: [
                            Button(
                              onPressed: () async {
                                await syncCtl.resolveConflictUseServer(c['entity'] as String, c['record_id'] as String);
                                if (mounted) setState(() {});
                              },
                              child: const Text('采用服务端/导入版本'),
                            ),
                            FilledButton(
                              onPressed: () async {
                                await syncCtl.resolveConflictKeepLocal(c['entity'] as String, c['record_id'] as String);
                                if (mounted) setState(() {});
                              },
                              child: const Text('保留本机修改'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],

        const SizedBox(height: 14),
        Card(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('从旧 mc00Flash 导入闪卡备份', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500)),
                    const SizedBox(height: 2),
                    Text(
                      '保留卡组、卡片、标签、排程状态、dueAtMs 和答题历史，按上海学习日重算当日学习中计数。',
                      style: TextStyle(fontSize: 12, color: muted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Button(
                onPressed: _importMc00FlashBackup,
                child: const Text('选择备份文件'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
