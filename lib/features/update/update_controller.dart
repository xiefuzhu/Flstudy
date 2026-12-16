import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app/providers.dart';
import '../../core/app_info.dart';
import '../../core/log.dart';
import '../settings/settings_controller.dart';
import 'update_service.dart';

enum UpdateStatus {
  idle,
  checking,
  upToDate,
  available,
  downloading,
  readyToInstall,
  error,
}

@immutable
class UpdateState {
  const UpdateState({
    this.status = UpdateStatus.idle,
    this.release,
    this.error,
    this.lastCheckedAt,
    this.bannerDismissed = false,
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.downloadedFilePath,
  });

  final UpdateStatus status;
  final ReleaseInfo? release;
  final String? error;
  final DateTime? lastCheckedAt;
  final bool bannerDismissed;
  final int downloadedBytes;
  final int totalBytes;
  final String? downloadedFilePath;

  bool get hasUpdate =>
      release != null &&
      (status == UpdateStatus.available ||
          status == UpdateStatus.downloading ||
          status == UpdateStatus.readyToInstall);

  bool get showBanner => hasUpdate && !bannerDismissed;

  double? get downloadProgress {
    if (status == UpdateStatus.readyToInstall) return 1.0;
    if (status != UpdateStatus.downloading) return null;
    if (totalBytes <= 0) return null;
    return (downloadedBytes / totalBytes).clamp(0.0, 1.0);
  }

  UpdateState copyWith({
    UpdateStatus? status,
    ReleaseInfo? release,
    bool clearRelease = false,
    String? error,
    bool clearError = false,
    DateTime? lastCheckedAt,
    bool? bannerDismissed,
    int? downloadedBytes,
    int? totalBytes,
    String? downloadedFilePath,
    bool clearDownloadedFile = false,
  }) {
    return UpdateState(
      status: status ?? this.status,
      release: clearRelease ? null : (release ?? this.release),
      error: clearError ? null : (error ?? this.error),
      lastCheckedAt: lastCheckedAt ?? this.lastCheckedAt,
      bannerDismissed: bannerDismissed ?? this.bannerDismissed,
      downloadedBytes: downloadedBytes ?? this.downloadedBytes,
      totalBytes: totalBytes ?? this.totalBytes,
      downloadedFilePath:
          clearDownloadedFile ? null : (downloadedFilePath ?? this.downloadedFilePath),
    );
  }
}

final updateServiceProvider = Provider<UpdateService>((ref) {
  final service = UpdateService();
  ref.onDispose(service.dispose);
  return service;
});

final updateControllerProvider =
    NotifierProvider<UpdateController, UpdateState>(UpdateController.new);

class UpdateController extends Notifier<UpdateState> {
  static const Duration autoCheckCooldown = Duration(hours: 24);
  bool _startupChecked = false;
  bool _checking = false;
  bool _launching = false;

  @override
  UpdateState build() {
    final savedLast = ref.read(settingsProvider).lastUpdateCheckedAt;
    return UpdateState(
      lastCheckedAt: DateTime.tryParse(savedLast),
    );
  }

  /// 应用启动后的静默检查：受 `update.autoCheck` 开关与 24 小时冷却约束，网络失败静默不打扰。
  /// 无论是否开启自动检查，启动时都会异步清理已安装完成的历史安装包缓存。
  Future<void> checkOnStartup({required TargetPlatform platform}) async {
    if (_startupChecked) return;
    _startupChecked = true;
    unawaited(_cleanupOldInstallers());

    final settings = ref.read(settingsProvider);
    if (!settings.autoCheckUpdate) return;

    final now = ref.read(learningClockProvider)();
    final last = state.lastCheckedAt ?? DateTime.tryParse(settings.lastUpdateCheckedAt);
    if (last != null && now.difference(last) < autoCheckCooldown) {
      return;
    }

    await checkForUpdates(platform: platform, manual: false);
  }

  /// 检查更新；[manual] 为 true 时跳过冷却并向界面明确反馈“已是最新”或错误原因。
  Future<void> checkForUpdates({
    required TargetPlatform platform,
    bool manual = true,
  }) async {
    if (_checking || _launching || state.status == UpdateStatus.downloading) {
      return;
    }

    final settings = ref.read(settingsProvider);
    final now = ref.read(learningClockProvider)();

    _checking = true;
    if (manual) {
      state = state.copyWith(
        status: UpdateStatus.checking,
        clearDownloadedFile: true,
        clearError: true,
      );
    }

    try {
      final release = await ref.read(updateServiceProvider).fetchLatestRelease(
            platform: platform,
            includePrerelease: settings.includePrereleaseUpdate,
          );
      if (!ref.mounted) return;

      ref.read(settingsProvider.notifier).set(
            'update.lastCheckedAt',
            now.toUtc().toIso8601String(),
          );

      if (release == null || !release.isNewerThan(AppInfo.version)) {
        state = state.copyWith(
          status: UpdateStatus.upToDate,
          clearRelease: true,
          clearDownloadedFile: true,
          clearError: true,
          lastCheckedAt: now,
          bannerDismissed: true,
        );
        return;
      }

      final ignored = !manual && settings.ignoredUpdateVersion == release.ignoreKey;
      state = state.copyWith(
        status: UpdateStatus.available,
        release: release,
        clearError: true,
        lastCheckedAt: now,
        bannerDismissed: ignored,
        clearDownloadedFile: true,
      );
    } on UpdateException catch (e) {
      if (!ref.mounted) return;
      Log.warn('[update] 检查更新失败: ${e.message}');
      if (manual) {
        state = state.copyWith(
          status: UpdateStatus.error,
          error: e.message,
        );
      }
    } catch (e) {
      if (!ref.mounted) return;
      Log.warn('[update] 检查更新异常: $e');
      if (manual) {
        state = state.copyWith(
          status: UpdateStatus.error,
          error: '检查更新失败：$e',
        );
      }
    } finally {
      _checking = false;
    }
  }

  /// 本次运行收起顶部更新提示条（关于页和红点仍保留）。
  void dismissBanner() {
    if (!state.bannerDismissed) {
      state = state.copyWith(bannerDismissed: true);
    }
  }

  /// 忽略当前检测到的版本：后续启动不再弹窗提醒，但用户仍可在关于页手动检查。
  void ignoreCurrentRelease() {
    final rel = state.release;
    if (rel != null) {
      ref.read(settingsProvider.notifier).set('update.ignoredVersion', rel.ignoreKey);
    }
    state = state.copyWith(bannerDismissed: true);
  }

  Future<void> _cleanupOldInstallers({String? keepFileName}) async {
    try {
      final tempRoot = await getTemporaryDirectory();
      final updateDir = Directory(p.join(tempRoot.path, 'flstudy_updates'));
      await UpdateService.cleanupStaleInstallers(
        targetDir: updateDir,
        currentVersion: AppInfo.version,
        keepFileName: keepFileName,
      );
    } catch (_) {
      // 测试环境或临时目录不可用时静默跳过
    }
  }

  /// Windows 端应用内流式下载安装包并校验 SHA-256。
  Future<File?> downloadInstaller() async {
    if (_checking || _launching || state.status == UpdateStatus.downloading) return null;
    final rel = state.release;
    if (rel == null || rel.platformAsset == null) {
      state = state.copyWith(
        status: UpdateStatus.error,
        error: '当前版本未提供本平台安装包，请直接前往 Release 页面下载。',
      );
      return null;
    }

    state = state.copyWith(
      status: UpdateStatus.downloading,
      downloadedBytes: 0,
      clearDownloadedFile: true,
      totalBytes: rel.platformAsset!.size,
      clearError: true,
    );

    try {
      final tempRoot = await getTemporaryDirectory();
      if (!ref.mounted) return null;
      final updateDir = Directory(p.join(tempRoot.path, 'flstudy_updates'));
      await UpdateService.cleanupStaleInstallers(
        targetDir: updateDir,
        currentVersion: AppInfo.version,
        keepFileName: rel.platformAsset!.name,
      );
      final file = await ref.read(updateServiceProvider).downloadInstaller(
        rel,
        targetDir: updateDir,
        onProgress: (received, total) {
          if (!ref.mounted) return;
          state = state.copyWith(
            status: UpdateStatus.downloading,
            downloadedBytes: received,
            totalBytes: total,
          );
        },
      );
      final size = await file.length();
      if (!ref.mounted || state.release != rel) return null;

      state = state.copyWith(
        status: UpdateStatus.readyToInstall,
        downloadedFilePath: file.path,
        downloadedBytes: size,
        totalBytes: size,
        clearError: true,
      );
      return file;
    } on UpdateException catch (e) {
      if (!ref.mounted) return null;
      state = state.copyWith(
        status: UpdateStatus.available,
        error: e.message,
      );
      return null;
    } catch (e) {
      if (!ref.mounted) return null;
      state = state.copyWith(
        status: UpdateStatus.available,
        error: '下载安装包失败：$e',
      );
      return null;
    }
  }

  /// Windows 端拉起已下载好的安装程序进行覆盖升级。
  Future<bool> launchDownloadedInstaller() async {
    final path = state.downloadedFilePath;
    final release = state.release;
    if (_launching || _checking || state.status != UpdateStatus.readyToInstall ||
        path == null || release == null) {
      return false;
    }
    _launching = true;
    try {
      final valid = await ref.read(updateServiceProvider)
          .verifyDownloadedInstaller(release, File(path));
      if (!ref.mounted || state.release != release || state.downloadedFilePath != path) {
        return false;
      }
      if (!valid) {
        state = state.copyWith(
          status: UpdateStatus.available,
          clearDownloadedFile: true,
          error: '安装包不存在或 SHA-256 校验失败，请重新下载。',
        );
        return false;
      }
      if (Platform.isWindows) {
        await Process.start(path, const [], mode: ProcessStartMode.detached);
        return true;
      }
      if (Platform.isMacOS) {
        await Process.start('/usr/bin/open', [path], mode: ProcessStartMode.detached);
        return true;
      }
      return false;
    } catch (e) {
      if (ref.mounted) state = state.copyWith(error: '无法启动安装程序：$e');
      return false;
    } finally {
      _launching = false;
    }
  }

  /// 通过系统默认浏览器打开当前平台安装包直链（若无匹配资产则打开 Release 网页）。
  Future<bool> openDownloadInBrowser() async {
    final release = state.release;
    final asset = release?.platformAsset;
    if (release == null || asset == null) return openReleasePage();
    try {
      await ref.read(updateServiceProvider).expectedSha256(release);
      if (!ref.mounted || state.release != release) return false;
      return await _openExternalUrl(asset.downloadUrl);
    } on UpdateException catch (e) {
      if (ref.mounted && state.release == release) state = state.copyWith(error: e.message);
      return false;
    }
  }

  /// 通过系统默认浏览器打开 GitHub Releases 页面。
  Future<bool> openReleasePage() async {
    final url = state.release?.htmlUrl ?? AppInfo.releasesPageUrl;
    return _openExternalUrl(url);
  }

  Future<bool> _openExternalUrl(String rawUrl) async {
    final uri = Uri.tryParse(rawUrl);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) return false;
    try {
      return await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (e) {
      Log.warn('[update] 打开外部链接失败 ($rawUrl): $e');
      return false;
    }
  }
}
