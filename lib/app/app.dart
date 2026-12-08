import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/log.dart';
import '../features/library/library_controller.dart';
import '../features/settings/settings_controller.dart';
import '../features/settings/settings_model.dart';
import '../features/window/window_service.dart';
import 'providers.dart';
import 'shell.dart';
import 'shortcuts.dart';
import 'theme.dart';

/// Root Flutter application widget.
class FlDocApp extends ConsumerStatefulWidget {
  const FlDocApp({super.key, this.platform});

  final TargetPlatform? platform;

  @override
  ConsumerState<FlDocApp> createState() => _FlDocAppState();
}

class _FlDocAppState extends ConsumerState<FlDocApp> {
  bool _windowBound = false;
  AppLifecycleListener? _lifecycle;
  DateTime? _lastAndroidResumeReload;

  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onGlobalKey);
    _lifecycle = AppLifecycleListener(
      onInactive: _flushPersistence,
      onPause: _onAppPause,
      onHide: _onAppPause,
      onDetach: _onAppPause,
      onExitRequested: () async {
        _onAppPause();
        return AppExitResponse.exit;
      },
      onResume: _onAppResume,
    );
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle == AppLifecycleState.paused || lifecycle == AppLifecycleState.hidden) {
      ref.read(syncControllerProvider).onAppPause();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _bindWindow();
    });
  }

  @override
  void dispose() {
    _lifecycle?.dispose();
    HardwareKeyboard.instance.removeHandler(_onGlobalKey);
    super.dispose();
  }

  void _flushPersistence() {
    try {
      ref.read(uiStateProvider).saveSync();
      ref.read(readingUiStateProvider).saveSync();
    } catch (_) {}
    try {
      ref.read(databaseProvider).checkpoint();
    } catch (_) {}
    try {
      ref.read(learningDatabaseProvider).db.execute('PRAGMA wal_checkpoint(PASSIVE);');
    } catch (_) {}
    Log.flushSyncBestEffort();
  }

  void _onAppPause() {
    try {
      ref.read(syncControllerProvider).onAppPause();
    } catch (_) {}
    _flushPersistence();
  }

  void _onAppResume() {
    // 三端恢复前台时共用学习同步入口（补拉并确保 SSE 连接）
    try {
      ref.read(syncControllerProvider).onAppResume();
    } catch (_) {}
    if (!Platform.isAndroid) return;
    final now = DateTime.now();
    if (_lastAndroidResumeReload != null &&
        now.difference(_lastAndroidResumeReload!) < const Duration(seconds: 5)) {
      return;
    }
    try {
      final libState = ref.read(libraryProvider);
      if (libState.loadedOnce && !libState.loading) {
        _lastAndroidResumeReload = now;
        ref.read(libraryProvider.notifier).reload();
      }
    } catch (_) {}
  }

  TargetPlatform get _platform => widget.platform ??
      (Platform.isMacOS ? TargetPlatform.macOS : Platform.isAndroid ? TargetPlatform.android : TargetPlatform.windows);

  bool _onGlobalKey(KeyEvent event) => handleAppShortcut(event, ref, platform: _platform);

  void _bindWindow() {
    if (_windowBound) return;
    _windowBound = true;
    final ws = ref.read(windowServiceProvider);
    if (ws == null) return;
    final s = ref.read(settingsProvider);

    ws.onToggleTopmostFromTray = () {
      ref.read(settingsProvider.notifier).toggle('window.alwaysOnTop');
    };
    ws.onQuit = ws.quit;
    ws.initTray(alwaysOnTop: s.alwaysOnTop);
    _applyWindowSettings(ws, s);
  }

  void _applyWindowSettings(WindowService ws, AppSettings s) {
    ws.closeToTray = s.closeToTray;
    ws.setAlwaysOnTop(s.alwaysOnTop);
    ws.setOpacity(s.opacity);
    WindowService.setLaunchAtStartup(s.launchAtStartup);
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final ws = ref.watch(windowServiceProvider);

    ref.listen(settingsProvider, (prev, next) {
      if (ws == null) return;
      if (prev == null ||
          prev.alwaysOnTop != next.alwaysOnTop ||
          prev.opacity != next.opacity ||
          prev.closeToTray != next.closeToTray ||
          prev.launchAtStartup != next.launchAtStartup) {
        _applyWindowSettings(ws, next);
      }
    });

    final platform = _platform;
    return FluentApp(
      title: 'Flstudy',
      debugShowCheckedModeBanner: false,
      themeMode: themeModeOf(settings.theme),
      theme: buildTheme(settings, Brightness.light),
      darkTheme: buildTheme(settings, Brightness.dark),
      home: AppShell(platform: platform),
    );
  }
}
