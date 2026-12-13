import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/platform_text_menu.dart';
import '../../core/app_info.dart';
import 'update_controller.dart';
import 'update_service.dart';

/// 全局顶部轻量更新提示条（发现新版本且未被忽略/关闭时显示）。
class UpdateAvailableBanner extends ConsumerWidget {
  const UpdateAvailableBanner({
    super.key,
    required this.platform,
  });

  final TargetPlatform platform;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final update = ref.watch(updateControllerProvider);
    final release = update.release;
    if (!update.showBanner || release == null) {
      return const SizedBox.shrink();
    }

    final ctl = ref.read(updateControllerProvider.notifier);
    final versionLabel = release.prerelease
        ? '${release.title}（预发布）'
        : 'v${release.version}';
    final asset = release.platformAsset;
    final detail = asset != null
        ? '当前 v${AppInfo.version} → $versionLabel（${asset.formattedSize}）'
        : '当前 v${AppInfo.version} → $versionLabel';

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      child: InfoBar(
        key: const ValueKey('update-available-banner'),
        title: const Text('发现新版本'),
        content: Text(detail),
        severity: InfoBarSeverity.info,
        action: Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            FilledButton(
              key: const ValueKey('update-banner-view-btn'),
              onPressed: () => showUpdateDialog(context, platform: platform),
              child: const Text('查看更新'),
            ),
            Button(
              key: const ValueKey('update-banner-ignore-btn'),
              onPressed: ctl.ignoreCurrentRelease,
              child: const Text('忽略此版本'),
            ),
          ],
        ),
        onClose: ctl.dismissBanner,
      ),
    );
  }
}

/// 弹出版本更新详情与下载/安装对话框。
Future<void> showUpdateDialog(
  BuildContext context, {
  required TargetPlatform platform,
}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (_) => _UpdateDialog(platform: platform),
  );
}

class _UpdateDialog extends ConsumerWidget {
  const _UpdateDialog({required this.platform});

  final TargetPlatform platform;

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) {
      return '${(bytes / 1024).toStringAsFixed(0)} KB';
    }
    return '$bytes B';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = FluentTheme.of(context);
    final res = theme.resources;
    final update = ref.watch(updateControllerProvider);
    final ctl = ref.read(updateControllerProvider.notifier);
    final ReleaseInfo? release = update.release;

    if (release == null) {
      return ContentDialog(
        title: const Text('软件更新'),
        content: const Text('当前已是最新版本，暂无可用更新。'),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('关闭'),
          ),
        ],
      );
    }

    final asset = release.platformAsset;
    final isWindows = platform == TargetPlatform.windows;
    final missingManifest = asset != null && (release.sha256SumsUrl?.trim().isEmpty ?? true);
    final downloading = update.status == UpdateStatus.downloading;
    final readyToInstall = update.status == UpdateStatus.readyToInstall;
    final progress = update.downloadProgress;
    final canInAppDownload = isWindows && asset != null;

    final notesText = release.notes.isNotEmpty
        ? release.notes
        : '具体变更可点击“打开发布页”查看。';

    return ContentDialog(
      key: const ValueKey('update-detail-dialog'),
      constraints: const BoxConstraints(maxWidth: 520),
      title: Row(
        children: [
          Expanded(
            child: Text(
              release.prerelease ? '${release.title}（预发布）' : '发现新版本 v${release.version}',
            ),
          ),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '当前版本：v${AppInfo.version}  →  目标版本：v${release.version}',
              style: TextStyle(fontSize: 13, color: res.textFillColorSecondary),
            ),
            if (asset != null) ...[
              const SizedBox(height: 6),
              Text(
                '匹配安装包：${asset.name}（${asset.formattedSize}）',
                style: TextStyle(fontSize: 12.5, color: res.textFillColorSecondary),
              ),
            ],
            if (missingManifest) ...[
              const SizedBox(height: 6),
              const InfoBar(
                title: Text('缺少 SHA-256 校验清单'),
                content: Text('无法验证本版本安装包，已停止自动更新。'),
                severity: InfoBarSeverity.warning,
              ),
            ] else if (!isWindows && asset != null) ...[
              const SizedBox(height: 6),
              Text(
                '浏览器下载的文件需自行对照发布页的 SHA-256 校验清单核实后再安装。',
                style: TextStyle(fontSize: 12, color: res.textFillColorSecondary),
              ),
            ],
            const SizedBox(height: 12),
            Container(
              constraints: const BoxConstraints(maxHeight: 220),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: res.subtleFillColorSecondary,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: res.surfaceStrokeColorDefault),
              ),
              child: SingleChildScrollView(
                child: SelectableText(
                  notesText,
                  selectionControls: platformTextSelectionControls(),
                  magnifierConfiguration: platformTextMagnifierConfiguration(),
                  contextMenuBuilder: platformTextContextMenuBuilder,
                  style: const TextStyle(fontSize: 12.5, height: 1.45),
                ),
              ),
            ),
            if (downloading || readyToInstall) ...[
              const SizedBox(height: 12),
              ProgressBar(value: progress != null ? progress * 100 : null),
              const SizedBox(height: 6),
              Text(
                readyToInstall
                    ? '下载与 SHA-256 校验完成，点击“启动安装程序”即可覆盖升级。'
                    : (progress != null
                        ? '正在下载：${(progress * 100).toStringAsFixed(0)}%（${_formatBytes(update.downloadedBytes)} / ${_formatBytes(update.totalBytes)}）'
                        : '正在下载：${_formatBytes(update.downloadedBytes)}…'),
                style: TextStyle(fontSize: 12, color: res.textFillColorSecondary),
              ),
            ],
            if (update.error != null && update.error!.isNotEmpty) ...[
              const SizedBox(height: 10),
              InfoBar(
                title: const Text('更新提示'),
                content: Text(update.error!),
                severity: InfoBarSeverity.error,
              ),
            ],
          ],
        ),
      ),
      actions: [
        if (!downloading)
          Button(
            onPressed: () {
              ctl.ignoreCurrentRelease();
              Navigator.of(context).pop();
            },
            child: const Text('忽略此版本'),
          ),
        Button(
          onPressed: downloading ? null : () => ctl.openReleasePage(),
          child: const Text('打开发布页'),
        ),
        if (canInAppDownload && !missingManifest) ...[
          if (readyToInstall)
            FilledButton(
              onPressed: () async {
                final ok = await ctl.launchDownloadedInstaller();
                if (ok && context.mounted) {
                  Navigator.of(context).pop();
                }
              },
              child: const Text('启动安装程序'),
            )
          else
            FilledButton(
              onPressed: downloading ? null : () => ctl.downloadInstaller(),
              child: Text(downloading ? '下载中…' : '下载并更新'),
            ),
        ] else if (!missingManifest && asset != null)
          FilledButton(
            onPressed: () async {
              final opened = await ctl.openDownloadInBrowser();
              if (opened && context.mounted) Navigator.of(context).pop();
            },
            child: const Text('浏览器下载'),
          ),
      ],
    );
  }
}
