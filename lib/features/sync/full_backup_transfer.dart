import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

import '../../app/providers.dart';
import '../../core/log.dart';
import '../../core/paths.dart';
import '../ai/ai_controller.dart';
import '../ai/history/chat_history.dart';
import '../library/library_activity.dart';
import '../library/library_cloud.dart';
import '../library/library_controller.dart';
import '../settings/settings_controller.dart';
import 'account_scope.dart';
import 'full_backup_package.dart';

final fullBackupTransferProvider = Provider<FullBackupTransfer>(
  FullBackupTransfer.new,
);

/// 协调全量备份包在 Windows / macOS / Android 三端的导出保存、系统分享与手动导入预览。
class FullBackupTransfer {
  FullBackupTransfer(this._ref);

  static const _androidLibraries = MethodChannel('dev.flstudy/libraries');
  static const _shareCacheSubdir = 'backup_shares';

  final Ref _ref;
  bool _busy = false;

  bool get isBusy => _busy;

  void _notice(String msg, {bool isError = false, String? title}) {
    if (!_ref.mounted) return;
    _ref.read(noticeProvider.notifier).show(msg, isError: isError, title: title);
  }

  /// 清理超过 [maxAge] 的历史临时分享缓存包，避免长期堆积占用磁盘空间。
  Future<void> cleanupStaleShareArchives({
    Duration maxAge = const Duration(hours: 12),
  }) async {
    final paths = AppPaths.instanceOrNull;
    if (paths == null) return;
    final dir = Directory(p.join(paths.cacheDir, _shareCacheSubdir));
    if (!await dir.exists()) return;
    final cutoff = DateTime.now().subtract(maxAge);
    try {
      await for (final entity in dir.list(followLinks: false)) {
        try {
          final stat = await entity.stat();
          if (stat.modified.isBefore(cutoff)) {
            await entity.delete(recursive: true);
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  FullBackupSnapshot _captureCurrentSnapshot() {
    return FullBackupPackage.captureSnapshot(
      learningDb: _ref.read(learningDatabaseProvider),
      docDb: _ref.read(databaseProvider),
      settings: _ref.read(settingsProvider),
      libraries: _ref.read(libraryProvider).libraries,
      documentResolver: _ref.read(libraryDocumentResolverProvider),
    );
  }

  /// 导出全量备份包到本地文件（桌面端另存为，Android 端系统 SAF 保存）。
  Future<bool> exportBackup() async {
    if (_busy) {
      _notice('正在处理备份任务，请稍候');
      return false;
    }
    _busy = true;
    try {
      await cleanupStaleShareArchives();
      final suggested = FullBackupPackage.suggestedFileName();

      if (Platform.isAndroid) {
        final tempDir = await _newTempShareDir();
        try {
          final tempZip = p.join(tempDir.path, suggested);
          _notice('正在打包全量备份…');
          final snapshot = _captureCurrentSnapshot();
          final manifest = await FullBackupPackage.exportToFile(
            snapshot,
            tempZip,
          );
          final saved = await _androidLibraries.invokeMethod<bool>(
            'savePackage',
            {'path': tempZip, 'name': suggested},
          );
          if (saved == true) {
            _notice(
              '已导出全量备份（学习 ${manifest.learningRecordCount} 条 · '
              '问答 ${manifest.chatMessageCount} 条 · 知识库 ${manifest.libraries.length} 个）',
            );
            return true;
          }
          return false;
        } finally {
          await _safeDeleteDir(tempDir);
        }
      }

      var selected = await FilePicker.saveFile(
        dialogTitle: '导出 Flstudy 全量备份包',
        fileName: suggested,
        type: FileType.custom,
        allowedExtensions: const ['zip'],
      );
      if (selected == null || selected.trim().isEmpty) return false;
      if (!selected.toLowerCase().endsWith('.zip')) {
        selected = '$selected${FullBackupPackage.suffix}';
      }
      _notice('正在打包全量备份…');
      final snapshot = _captureCurrentSnapshot();
      final manifest = await FullBackupPackage.exportToFile(snapshot, selected);
      _notice(
        '已导出至 $selected（学习 ${manifest.learningRecordCount} 条 · '
        '问答 ${manifest.chatMessageCount} 条 · 知识库 ${manifest.libraries.length} 个）',
      );
      return true;
    } catch (e, st) {
      Log.warn('export full backup failed: $e\n$st');
      _notice('导出全量备份失败：$e', isError: true);
      return false;
    } finally {
      _busy = false;
    }
  }

  /// 打包全量数据并调起系统原生跨平台分享面板（AirDrop / 附近共享 / 微信 / Telegram 等）。
  Future<bool> shareBackup({Rect? sharePositionOrigin}) async {
    if (_busy) {
      _notice('正在处理备份任务，请稍候');
      return false;
    }
    _busy = true;
    Directory? tempDir;
    var keepForRecipient = false;
    try {
      await cleanupStaleShareArchives();
      tempDir = await _newTempShareDir();
      final fileName = FullBackupPackage.suggestedFileName();
      final zipPath = p.join(tempDir.path, fileName);
      _notice('正在打包全量备份以供分享…');
      final snapshot = _captureCurrentSnapshot();
      await FullBackupPackage.exportToFile(snapshot, zipPath);

      final result = await SharePlus.instance.share(
        ShareParams(
          title: 'Flstudy 全量数据备份',
          files: [XFile(zipPath, mimeType: 'application/zip')],
          sharePositionOrigin: sharePositionOrigin,
        ),
      );
      keepForRecipient = result.status != ShareResultStatus.dismissed;
      return keepForRecipient;
    } catch (e, st) {
      Log.warn('share full backup failed: $e\n$st');
      _notice('分享全量备份失败：$e', isError: true);
      return false;
    } finally {
      if (!keepForRecipient && tempDir != null) {
        await _safeDeleteDir(tempDir);
      }
      _busy = false;
    }
  }

  /// 选择并校验全量备份包，弹窗预览差异后执行跨端合并或覆盖导入。
  Future<bool> importBackup(
    BuildContext context, {
    String? filePathOverride,
  }) async {
    if (_busy) {
      _notice('正在处理备份任务，请稍候');
      return false;
    }
    _busy = true;
    try {
      String? sourcePath = filePathOverride;
      if (sourcePath == null) {
        final picked = await FilePicker.pickFiles(
          dialogTitle: '选择 Flstudy 全量备份包 (.zip)',
          type: FileType.custom,
          allowedExtensions: const ['zip'],
        );
        if (picked == null || picked.files.isEmpty) return false;
        sourcePath = picked.files.single.path;
        if (sourcePath == null) {
          throw const FormatException('无法读取所选备份文件路径');
        }
      }

      return await _ref.read(accountTransfersProvider).run(() async {
        final originSpace = _ref.read(accountSpaceProvider);
        final spaces = _ref.read(accountSpacesProvider);
        bool isSameSpace() =>
            _ref.mounted &&
            (spaces == null ||
                originSpace == null ||
                spaces.isCurrent(originSpace));

        final packageStorage =
            originSpace?.packageDir ??
            p.join(AppPaths.instance.supportDir, 'imported_packages');

        _notice('正在校验并解析备份包…');
        PreparedFullBackup prepared;
        try {
          prepared = await FullBackupPackage.prepareImport(
            sourcePath!,
            packageStorage,
          );
        } finally {
          if (filePathOverride == null && Platform.isAndroid) {
            try {
              await FilePicker.clearTemporaryFiles();
            } on PlatformException catch (e) {
              Log.warn('cannot clean up picked backup zip: $e');
            }
          }
        }

        if (!context.mounted || !isSameSpace()) return false;

        return await _applyPreparedWithDialog(
          context: context,
          prepared: prepared,
          packageStorage: packageStorage,
          originSpace: originSpace,
          isSameSpace: isSameSpace,
        );
      });
    } catch (e, st) {
      Log.warn('import full backup failed: $e\n$st');
      _notice('导入备份失败：$e', isError: true);
      return false;
    } finally {
      _busy = false;
    }
  }

  /// 对已完成解包校验的 [prepared] 弹出预览确认对话框并执行合并导入。
  Future<bool> importPreparedBackup(
    BuildContext context,
    PreparedFullBackup prepared, {
    String? packageStorageOverride,
  }) async {
    if (_busy) {
      _notice('正在处理备份任务，请稍候');
      return false;
    }
    _busy = true;
    try {
      return await _ref.read(accountTransfersProvider).run(() async {
        final originSpace = _ref.read(accountSpaceProvider);
        final spaces = _ref.read(accountSpacesProvider);
        bool isSameSpace() =>
            _ref.mounted &&
            (spaces == null ||
                originSpace == null ||
                spaces.isCurrent(originSpace));
        final packageStorage =
            packageStorageOverride ??
            originSpace?.packageDir ??
            p.join(AppPaths.instance.supportDir, 'imported_packages');
        return await _applyPreparedWithDialog(
          context: context,
          prepared: prepared,
          packageStorage: packageStorage,
          originSpace: originSpace,
          isSameSpace: isSameSpace,
        );
      });
    } catch (e, st) {
      Log.warn('import prepared backup failed: $e\n$st');
      _notice('导入备份失败：$e', isError: true);
      return false;
    } finally {
      _busy = false;
    }
  }

  Future<bool> _applyPreparedWithDialog({
    required BuildContext context,
    required PreparedFullBackup prepared,
    required String packageStorage,
    required dynamic originSpace,
    required bool Function() isSameSpace,
  }) async {
    final learningDb = _ref.read(learningDatabaseProvider);
    final docDb = _ref.read(databaseProvider);
    final spaceLabel = (originSpace != null && originSpace.isBound == true)
        ? '账号「${originSpace.accountName ?? originSpace.accountId}」'
        : '本机离线工作区';

    final choice =
        await showDialog<({BackupMergeMode mode, bool applySettings})>(
          context: context,
          builder: (dialogCtx) => _BackupImportPreviewDialog(
            prepared: prepared,
            spaceLabel: spaceLabel,
            computePreview: (mode) => FullBackupPackage.previewDiff(
              prepared: prepared,
              learningDb: learningDb,
              docDb: docDb,
              mode: mode,
            ),
          ),
        );

    if (choice == null || !isSameSpace()) return false;

    if (prepared.extractedLibraries.isNotEmpty) {
      await _ref.read(libraryProvider.notifier).pauseWatcherForMutation();
    }
    if (!isSameSpace()) return false;

    final result = FullBackupPackage.applyImport(
      prepared: prepared,
      learningDb: learningDb,
      docDb: docDb,
      currentSettings: _ref.read(settingsProvider),
      existingLibraries: _ref.read(libraryProvider).libraries,
      packageStorageDir: packageStorage,
      mode: choice.mode,
      applySettings: choice.applySettings,
      documentResolver: _ref.read(libraryDocumentResolverProvider),
    );

    if (result.updatedSettings != null) {
      _ref.read(settingsProvider.notifier).replaceAll(result.updatedSettings!);
    }

    for (final root in result.importedRoots) {
      if (!isSameSpace()) return false;
      await _ref.read(libraryCloudProvider.notifier).registerImportedRoot(root);
    }

    if (prepared.extractedLibraries.isNotEmpty ||
        result.updatedSettings != null) {
      await _ref.read(libraryProvider.notifier).reload();
    }

    // 若聊天面板当前正打开某个非流式会话，刷新其消息列表以立即呈现合并进来的新问答
    final aiState = _ref.read(aiControllerProvider);
    if (aiState.session != null && !aiState.streaming) {
      final sessions = ChatHistoryRepo(
        docDb,
        documentResolver: _ref.read(libraryDocumentResolverProvider),
      ).listSessions();
      final updatedSession = sessions
          .where((s) => s.id == aiState.session!.id)
          .firstOrNull;
      if (updatedSession != null) {
        _ref.read(aiControllerProvider.notifier).loadSession(updatedSession);
      }
    }

    if (originSpace != null && originSpace.isBound == true) {
      _ref.read(syncControllerProvider).onLibraryChanged();
    }

    _notice(
      '导入完成：学习记录新增 ${result.learningInserted} 条、更新 ${result.learningUpdated} 条，'
      '问答新增 ${result.chatMessagesAdded} 条，知识库 ${result.librariesImported} 个',
    );
    return true;
  }

  Future<Directory> _newTempShareDir() async {
    final base = Directory(
      p.join(AppPaths.instance.cacheDir, _shareCacheSubdir),
    );
    await base.create(recursive: true);
    return base.createTemp('share-');
  }

  Future<void> _safeDeleteDir(Directory dir) async {
    try {
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (_) {}
  }
}

class _BackupImportPreviewDialog extends StatefulWidget {
  const _BackupImportPreviewDialog({
    required this.prepared,
    required this.spaceLabel,
    required this.computePreview,
  });

  final PreparedFullBackup prepared;
  final String spaceLabel;
  final FullBackupDiffPreview Function(BackupMergeMode mode) computePreview;

  @override
  State<_BackupImportPreviewDialog> createState() =>
      _BackupImportPreviewDialogState();
}

class _BackupImportPreviewDialogState
    extends State<_BackupImportPreviewDialog> {
  BackupMergeMode _mode = BackupMergeMode.smartMerge;
  late bool _applySettings;
  late FullBackupDiffPreview _preview;

  @override
  void initState() {
    super.initState();
    _preview = widget.computePreview(_mode);
    _applySettings = _preview.hasSettings;
  }

  void _setMode(BackupMergeMode next) {
    if (_mode == next) return;
    setState(() {
      _mode = next;
      _preview = widget.computePreview(next);
    });
  }

  static String _formatPlatform(String raw) => switch (raw.toLowerCase()) {
        'windows' => 'Windows',
        'macos' => 'macOS',
        'android' => 'Android',
        'ios' => 'iOS',
        'linux' => 'Linux',
        _ => raw,
      };

  static String _formatBytes(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
    }
    if (bytes >= 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '$bytes B';
  }

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final muted = theme.resources.textFillColorSecondary;
    final m = widget.prepared.manifest;
    final exportedTime = m.exportedAtMs > 0
        ? DateTime.fromMillisecondsSinceEpoch(m.exportedAtMs)
            .toLocal()
            .toString()
            .substring(0, 19)
        : '未知时间';

    return ContentDialog(
      key: const ValueKey('full-backup-import-dialog'),
      constraints: const BoxConstraints(maxWidth: 520),
      title: const Text('导入全量备份包'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('导入目标：${widget.spaceLabel}', style: const TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
            Text(
              '备份来源：${_formatPlatform(m.platform)} · v${m.appVersion.isEmpty ? "-" : m.appVersion} · $exportedTime',
              style: TextStyle(fontSize: 12.5, color: muted),
            ),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: theme.resources.cardBackgroundFillColorDefault,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: theme.resources.surfaceStrokeColorDefault),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('预计同步变更', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 4),
                  Text(
                    '• 学习与闪卡记录：新增 ${_preview.learningInsertCount} 条，更新 ${_preview.learningUpdateCount} 条'
                    '（跳过相同/较旧 ${_preview.learningUnchangedCount} 条）\n'
                    '• AI 问答记录：新增会话 ${_preview.chatSessionNewCount} 个，新增消息 ${_preview.chatMessageNewCount} 条\n'
                    '• 文档阅读进度：更新 ${_preview.readingPositionApplyCount} 处\n'
                    '• 知识库文件包：${m.libraries.length} 个',
                    style: const TextStyle(fontSize: 12.5, height: 1.55),
                  ),
                  if (m.libraries.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    for (final lib in m.libraries.take(6))
                      Text(
                        '  - ${lib.name}（${lib.fileCount} 个文件 · ${_formatBytes(lib.totalBytes)}）',
                        style: TextStyle(fontSize: 12, color: muted),
                      ),
                    if (m.libraries.length > 6)
                      Text(
                        '  - … 共 ${m.libraries.length} 个知识库',
                        style: TextStyle(fontSize: 12, color: muted),
                      ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 12),
            const Text('合并方式', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            RadioGroup<BackupMergeMode>(
              groupValue: _mode,
              onChanged: (v) {
                if (v != null) _setMode(v);
              },
              child: const Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  RadioButton<BackupMergeMode>(
                    key: ValueKey('backup-mode-smart-merge'),
                    value: BackupMergeMode.smartMerge,
                    content: Text(
                      '智能增量合并（推荐，适合日常多设备往返手动同步）',
                      style: TextStyle(fontSize: 12.5),
                    ),
                  ),
                  SizedBox(height: 6),
                  RadioButton<BackupMergeMode>(
                    key: ValueKey('backup-mode-overwrite'),
                    value: BackupMergeMode.overwrite,
                    content: Text(
                      '以备份包覆盖同项（同 ID 记录以备份包为准）',
                      style: TextStyle(fontSize: 12.5),
                    ),
                  ),
                ],
              ),
            ),
            if (_preview.hasSettings) ...[
              const SizedBox(height: 12),
              Checkbox(
                key: const ValueKey('backup-apply-settings-checkbox'),
                checked: _applySettings,
                onChanged: (v) => setState(() => _applySettings = v == true),
                content: const Text(
                  '同时应用外观、阅读与 AI 模型配置（不含 API Key）',
                  style: TextStyle(fontSize: 12.5),
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        Button(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('full-backup-confirm-import-btn'),
          onPressed: () => Navigator.of(context).pop((
            mode: _mode,
            applySettings: _applySettings,
          )),
          child: const Text('确认导入'),
        ),
      ],
    );
  }
}
