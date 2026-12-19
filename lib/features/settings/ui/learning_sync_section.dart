import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/linkified_text.dart';
import '../../../app/platform_text_menu.dart';
import '../../../app/providers.dart';
import '../../flashcards/backup_import.dart';
import '../../library/library_activity.dart';
import '../../library/library_cloud.dart';
import '../../library/library_sync_store.dart';
import '../../library/sharing_dialog.dart';
import '../../sync/account_scope.dart';
import '../../sync/account_spaces.dart';
import '../../sync/full_backup_transfer.dart';
import '../../sync/offline_document_import.dart';
import '../../sync/offline_learning_import.dart';
import '../../sync/sync_client.dart';
import '../../sync/sync_controller.dart';

/// 设置页的账号、同步状态、冲突与旧库备份导入。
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
  bool _backupBusy = false;
  bool _showPairing = false;
  bool _details = false;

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

  bool _canChangeAccount() {
    if (!ref.read(accountTransfersProvider).inProgress) return true;
    ref.read(noticeProvider.notifier).show('请等待资料传输完成后再切换账号', isError: true);
    return false;
  }

  void _changeAccount(VoidCallback action) {
    if (!_canChangeAccount()) return;
    try {
      action();
    } catch (e) {
      ref.read(noticeProvider.notifier).show('无法切换账号：$e', isError: true);
    }
  }

  Future<void> _pair() async {
    final url = normalizeServerUrl(_urlCtrl.text);
    final code = _codeCtrl.text.trim();
    final name = _deviceCtrl.text.trim().isEmpty ? _defaultDeviceName(widget.platform) : _deviceCtrl.text.trim();
    if (url.isEmpty || code.isEmpty) {
      ref.read(noticeProvider.notifier).show('请输入有效的同步服务地址和一次性配对码', isError: true);
      return;
    }
    final spaces = ref.read(accountSpacesProvider);
    if (spaces == null || !_canChangeAccount()) return;
    final origin = spaces.active;
    final client = ref.read(syncClientProvider);
    setState(() => _pairing = true);
    try {
      await ref.read(accountTransfersProvider).run(() => spaces.pair(client, url, code, name));
      if (mounted) _codeCtrl.clear();
    } catch (e) {
      if (mounted && spaces.isCurrent(origin)) {
        ref.read(noticeProvider.notifier).show('配对失败：$e', isError: true);
      }
    } finally {
      if (mounted) setState(() => _pairing = false);
    }
  }

  Future<void> _remove(AccountSpaces spaces, AccountSpace account) async {
    if (!_canChangeAccount()) return;
    try {
      final pending = spaces.pendingSummary(account);
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => ContentDialog(
          title: Text('移除「${account.accountName ?? account.accountId}」？'),
          content: SingleChildScrollView(child: Text('待同步或待处理项目\n$pending\n\n移除后会清理此账号的本机学习记录、文档库、问答、文档索引、阅读位置、已导入资料和设备凭据。云端数据及外部原目录保留，未上传的本机改动无法恢复。')),
          actions: [
            Button(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('移除本机副本')),
          ],
        ),
      );
      if (confirmed != true || !mounted || !_canChangeAccount()) return;
      spaces.remove(account);
      if (mounted) setState(() {});
    } catch (e) {
      if (mounted) ref.read(noticeProvider.notifier).show('无法移除本机账号：$e', isError: true);
    }
  }

  Future<void> _manageCloudLibrary(LibrarySyncItem item, {bool? useCloud, bool download = false}) async {
    final session = ref.read(syncControllerProvider);
    final token = session.activeToken;
    if (token == null) return;
    if (download) {
      session.onLibraryChanged();
      return;
    }
    final cloud = ref.read(libraryCloudProvider.notifier);
    final origin = ref.read(accountSpaceProvider);
    final spaces = ref.read(accountSpacesProvider);
    bool current() => session.isActive && (origin == null || spaces?.isCurrent(origin) == true);
    final action = useCloud == true ? '采用云端' : useCloud == false ? '另存本机修改' : item.deleted ? '恢复' : '移到账号回收站';
    final detail = switch (useCloud) {
      true => '该库将采用云端状态。旧的本机目录仍留在磁盘。',
      false => '本机修改另存为独立知识库并同步。原库采用云端状态。',
      null when item.deleted => '恢复后，此账号下的设备可再次同步该库。',
      null => '本账号各设备将收到回收状态。30 天内可恢复，存在冲突的本机修改会保留。',
    };
    final confirmed = await showDialog<bool>(context: context, builder: (ctx) => ContentDialog(
      title: Text('$action「${item.name}」？'), content: Text(detail),
      actions: [
        Button(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: Text(action)),
      ],
    ));
    if (confirmed != true || !mounted || !current()) return;
    try {
      if (useCloud == null) {
        await cloud.changeLibrary(item, restore: item.deleted, url: session.status.serverUrl, token: token, current: current);
      } else {
        await cloud.resolveLibrary(item, useCloud: useCloud, url: session.status.serverUrl, token: token, current: current);
      }
      if (mounted && current()) ref.read(noticeProvider.notifier).show('已处理「${item.name}」');
    } catch (error) {
      if (mounted && current()) ref.read(noticeProvider.notifier).show('$error', isError: true);
    }
  }

  Future<void> _importOfflineDocuments(AccountSpaces spaces) async {
    final origin = spaces.active;
    try {
      final plan = OfflineDocumentImport.read(spaces.offline.dbFile);
      if (plan == null || (plan.positions.isEmpty && plan.sessions.isEmpty)) {
        ref.read(noticeProvider.notifier).show('没有可导入的离线阅读或问答记录');
        return;
      }
      final confirmed = await showDialog<bool>(context: context, builder: (ctx) => ContentDialog(
        title: Text('导入到「${origin.accountName ?? origin.accountId}」？'),
        content: Text('将复制 ${plan.positions.length} 条阅读位置和 ${plan.messageCount} 条问答消息。原离线记录与账号已有记录保留。问答和已定位的阅读位置会同步到此账号。'),
        actions: [
          Button(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('确认导入')),
        ],
      ));
      if (confirmed != true || !mounted || !spaces.isCurrent(origin)) return;
      final added = plan.importInto(ref.read(databaseProvider), ref.read(libraryDocumentResolverProvider));
      ref.read(syncControllerProvider).onLibraryChanged();
      ref.read(noticeProvider.notifier).show('已复制 $added 条阅读或问答记录');
    } catch (error) {
      if (mounted && spaces.isCurrent(origin)) ref.read(noticeProvider.notifier).show('导入失败：$error', isError: true);
    }
  }

  Future<void> _importOfflineLearning(AccountSpaces spaces) async {
    final origin = spaces.active;
    try {
      final plan = OfflineLearningImport.read(spaces.offline.learningDbFile);
      if (plan == null || plan.rows.isEmpty) {
        ref.read(noticeProvider.notifier).show('没有可导入的本机离线学习记录');
        return;
      }
      final confirmed = await showDialog<bool>(context: context, builder: (ctx) => ContentDialog(
        title: Text('导入离线记录到「${origin.accountName ?? origin.accountId}」？'),
        content: Text('目标服务：${origin.serverUrl}\n将检查 ${plan.rows.length} 条记录，只新增账号内不存在的记录。原离线库和已有账号记录均保留。另有 ${plan.held} 条历史推迟或出卡批次继续留在离线库。新增记录将上传到此账号。'),
        actions: [
          Button(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('确认导入')),
        ],
      ));
      if (confirmed != true || !mounted || !spaces.isCurrent(origin)) return;
      final result = plan.importInto(ref.read(learningDatabaseProvider));
      ref.read(noticeProvider.notifier).show('已登记 ${result.added} 条记录，${result.keptOffline} 条重复或不适用记录保留在离线库');
    } catch (e) {
      if (mounted && spaces.isCurrent(origin)) {
        ref.read(noticeProvider.notifier).show('导入离线记录失败：$e', isError: true);
      }
    }
  }

  Future<void> _runBackupAction(Future<void> Function() action) async {
    if (_backupBusy) return;
    setState(() => _backupBusy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _backupBusy = false);
    }
  }

  Future<void> _importMc00FlashBackup() async {
    final res = await FilePicker.pickFiles(
      dialogTitle: '选择 mc00Flash 完整备份 (.json)',
      type: FileType.custom,
      allowedExtensions: const ['json'],
    );
    if (!mounted || res == null || res.files.isEmpty || res.files.single.path == null) return;
    final db = ref.read(learningDatabaseProvider);
    final st = ref.read(syncStatusProvider);
    try {
      final text = await File(res.files.single.path!).readAsString();
      if (!mounted) return;
      final plan = planBackupImport(db, text);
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
      if (ok == true && mounted) {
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

  Widget _libraryProgress(LibraryCloudState library, Color muted, SyncConnectionState connection) {
    final controller = ref.read(libraryCloudProvider.notifier);
    final rows = library.progress.values;
    final total = rows.fold<int>(0, (n, r) => n + r.total);
    final completed = rows.fold<int>(0, (n, r) => n + r.completed);
    final failed = rows.where((r) => r.error != null).length;
    final detached = connection == SyncConnectionState.disconnected || connection == SyncConnectionState.revoked;
    final status = library.paused ? '已暂停'
        : detached ? '已断开'
        : library.syncing ? '同步中'
        : library.error != null || failed > 0 || library.conflicts.isNotEmpty ? '部分未完成'
        : library.lastSuccess == null ? '等待同步' : '同步完成';
    String speed(double bytes) => bytes >= 1048576
        ? '${(bytes / 1048576).toStringAsFixed(1)} MB/s'
        : '${(bytes / 1024).toStringAsFixed(1)} KB/s';
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const SizedBox(height: 8),
      Text('知识库：$status · 异常 $failed 项 · 冲突 ${library.conflicts.length} 项'),
      if (library.syncing && total > 0) ...[
        const SizedBox(height: 6),
        ProgressBar(value: 100 * completed / total),
        Text('已处理 $completed / $total 个文件 · 剩余 ${total - completed} 个'),
      ],
      if (library.syncing) Text('上传 ${speed(library.uploadSpeed)} · 下载 ${speed(library.downloadSpeed)}',
          style: TextStyle(fontSize: 12.5, color: muted)),
      if (library.error != null) Text(library.error!, style: TextStyle(fontSize: 12.5, color: Colors.red)),
      const SizedBox(height: 6),
      Wrap(spacing: 8, runSpacing: 6, children: [
        Button(onPressed: library.paused ? controller.resume : controller.pause,
          child: Text(library.paused ? '继续资料同步' : '暂停资料同步')),
        if (failed > 0 || library.error != null)
          Button(onPressed: library.paused || library.syncing ? null : controller.retryFailed, child: const Text('重试失败项')),
        if (rows.isNotEmpty)
          Button(onPressed: () => setState(() => _details = !_details), child: Text(_details ? '收起详情' : '查看详情')),
      ]),
      if (_details)
        for (final row in rows)
          Padding(padding: const EdgeInsets.only(top: 6), child: Text(
            '${row.name} · ${row.phase}${row.total > 0 ? " ${row.completed}/${row.total}" : ""}${row.error == null ? "" : " · ${row.error}"}',
            style: TextStyle(fontSize: 12.5, color: row.error == null ? muted : Colors.red))),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(syncStatusProvider);
    final library = ref.watch(libraryCloudProvider);
    final spaces = ref.read(accountSpacesProvider);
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
          '各账号的资料和进度分别保存在本机。退出后保留副本，只有移除账号才清理本机数据。',
          style: TextStyle(fontSize: 12.5, color: muted),
        ),
        const SizedBox(height: 16),
        Card(
          key: const ValueKey('full-backup-card'),
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                '全量数据备份与跨端手动同步',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 4),
              Text(
                '将学习路线、任务与闪卡进度、AI 问答记录、文档阅读位置、全部知识库与外观/模型配置（不含 API Key 与同步密钥）打包为单个压缩包，可跨平台分享或随时手动导入合并。',
                style: TextStyle(fontSize: 12.5, color: muted, height: 1.45),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton(
                    key: const ValueKey('full-backup-export-btn'),
                    onPressed: _backupBusy
                        ? null
                        : () => _runBackupAction(
                              () => ref
                                  .read(fullBackupTransferProvider)
                                  .exportBackup(),
                            ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(FluentIcons.download, size: 13),
                        SizedBox(width: 6),
                        Text('导出备份包'),
                      ],
                    ),
                  ),
                  Builder(
                    builder: (btnCtx) => Button(
                      key: const ValueKey('full-backup-share-btn'),
                      onPressed: _backupBusy
                          ? null
                          : () {
                              final box =
                                  btnCtx.findRenderObject() as RenderBox?;
                              final origin = box == null
                                  ? null
                                  : (box.localToGlobal(Offset.zero) & box.size);
                              _runBackupAction(
                                () => ref
                                    .read(fullBackupTransferProvider)
                                    .shareBackup(sharePositionOrigin: origin),
                              );
                            },
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(FluentIcons.share, size: 13),
                          SizedBox(width: 6),
                          Text('跨平台分享'),
                        ],
                      ),
                    ),
                  ),
                  Button(
                    key: const ValueKey('full-backup-import-btn'),
                    onPressed: _backupBusy
                        ? null
                        : () => _runBackupAction(
                              () => ref
                                  .read(fullBackupTransferProvider)
                                  .importBackup(context),
                            ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(FluentIcons.upload, size: 13),
                        SizedBox(width: 6),
                        Text('导入备份包'),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (spaces != null && spaces.savedAccounts.isNotEmpty) ...[
          for (final account in spaces.savedAccounts)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Card(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('${account.accountName ?? account.accountId} · ${account.serverUrl}'),
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        if (spaces.active.key == account.key)
                          const Text('当前账号')
                        else
                          Button(
                            onPressed: _pairing ? null : () => _changeAccount(() => spaces.switchTo(account)),
                            child: const Text('切换到此账号'),
                          ),
                        Button(
                          onPressed: _pairing || spaces.active.key == account.key ? null : () => _remove(spaces, account),
                          child: Text(spaces.active.key == account.key ? '退出后可移除' : '移除本机账号'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          const SizedBox(height: 8),
        ],
        if (!st.isBound || _showPairing)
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
                  selectionControls: platformTextSelectionControls(),
                  magnifierConfiguration: platformTextMagnifierConfiguration(),
                  contextMenuBuilder: platformTextContextMenuBuilder,
                  placeholder: 'https://learning.example.com',
                ),
                const SizedBox(height: 10),
                const Text('一次性配对码（服务端脚本签发）', style: TextStyle(fontSize: 12.5)),
                const SizedBox(height: 4),
                TextBox(
                  key: const ValueKey('sync-pair-code-field'),
                  controller: _codeCtrl,
                  selectionControls: platformTextSelectionControls(),
                  magnifierConfiguration: platformTextMagnifierConfiguration(),
                  contextMenuBuilder: platformTextContextMenuBuilder,
                  placeholder: '输入 8 位配对码',
                ),
                const SizedBox(height: 10),
                const Text('本机设备名称', style: TextStyle(fontSize: 12.5)),
                const SizedBox(height: 4),
                TextBox(
                  controller: _deviceCtrl,
                  selectionControls: platformTextSelectionControls(),
                  magnifierConfiguration: platformTextMagnifierConfiguration(),
                  contextMenuBuilder: platformTextContextMenuBuilder,
                ),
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
          ),
        if (st.isBound)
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
                LinkifiedText('服务地址：${st.serverUrl}', style: TextStyle(fontSize: 12.5, color: muted)),
                Text('设备标识：${st.deviceName ?? ''} (${st.deviceId ?? '-'})', style: TextStyle(fontSize: 12.5, color: muted)),
                Text(
                  '最近成功同步：${st.lastSyncedAt == null ? '尚未同步' : st.lastSyncedAt!.toLocal().toString().substring(0, 19)}',
                  style: TextStyle(fontSize: 12.5, color: muted),
                ),
                Text(
                  '待同步操作：${st.pendingCount} 条 · 待处理冲突：${st.conflictCount} 条',
                  style: TextStyle(fontSize: 12.5, color: muted),
                ),
                _libraryProgress(library, muted, st.connection),
                for (final item in library.items)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                      Text(item.name),
                      if (item.hasConflict) ...[
                        const Text('有并发修改'),
                        Button(onPressed: () => _manageCloudLibrary(item, useCloud: true), child: const Text('采用云端')),
                        Button(onPressed: () => _manageCloudLibrary(item, useCloud: false), child: const Text('另存本机修改')),
                      ],
                      if (item.deleted)
                        Button(onPressed: () => _manageCloudLibrary(item), child: const Text('恢复'))
                      else if (item.version > 0) ...[
                        if (item.localRoot == null)
                          Button(onPressed: () => _manageCloudLibrary(item, download: true), child: const Text('下载')),
                        Button(onPressed: () => _manageCloudLibrary(item), child: const Text('移到账号回收站')),
                      ],
                    ]),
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
                      onPressed: _pairing ? null : () => setState(() => _showPairing = !_showPairing),
                      child: Text(_showPairing ? '收起配对' : '添加账号或重新配对'),
                    ),
                    Button(
                      onPressed: _pairing || spaces == null ? null : () => _changeAccount(spaces.signOut),
                      child: const Text('退出账号（保留本机数据）'),
                    ),
                  ],
                ),
              ],
            ),
          ),

        if (st.isBound && spaces != null) ...[
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: Wrap(spacing: 8, runSpacing: 8, children: [
              Button(onPressed: () => showShareInbox(context, ref), child: Text(library.hasShareInvites ? '分享邀请 · 待接收' : '分享邀请')),
              Button(onPressed: () => _importOfflineLearning(spaces), child: const Text('导入本机离线学习记录')),
              Button(onPressed: () => _importOfflineDocuments(spaces), child: const Text('导入离线阅读与问答')),
            ]),
          ),
        ],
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
                        if (c['group_id'] != null) const Text('此操作将处理整组路线修订'),
                        if (c['message'] != null)
                          Text(c['message'] as String, style: TextStyle(fontSize: 12, color: muted)),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 8,
                          children: [
                            Button(
                              onPressed: () async {
                                await syncCtl.resolveConflictUseServer(c['entity'] as String, c['record_id'] as String, source: c['source'] as String);
                                if (mounted) setState(() {});
                              },
                              child: Text(c['source'] == 'import' ? '采用导入版本' : '采用服务端版本'),
                            ),
                            FilledButton(
                              onPressed: () async {
                                await syncCtl.resolveConflictKeepLocal(c['entity'] as String, c['record_id'] as String, source: c['source'] as String);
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
