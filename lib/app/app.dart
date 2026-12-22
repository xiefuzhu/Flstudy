import 'dart:async';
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
import 'tablet_system_font.dart';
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
  String? _cachedThemeKey;
  FluentThemeData? _cachedLightTheme;
  FluentThemeData? _cachedDarkTheme;
  TabletSystemFont _tabletSystemFont = const TabletSystemFont();
  String? _cachedTabletThemeKey;
  FluentThemeData? _cachedTabletLightTheme;
  FluentThemeData? _cachedTabletDarkTheme;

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
    if (Platform.isAndroid) {
      unawaited(_refreshTabletSystemFont());
    }
  }

  Future<void> _refreshTabletSystemFont() async {
    final loaded = await TabletSystemFontLoader.loadIfNeeded();
    if (!mounted || loaded == _tabletSystemFont) return;
    setState(() {
      _tabletSystemFont = loaded;
      _cachedTabletThemeKey = null;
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
      ref.read(settingsStoreProvider).flushSync();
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
    unawaited(_refreshTabletSystemFont());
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

    if (ws.supportsTray) {
      ws.onToggleTopmostFromTray = () {
        ref.read(settingsProvider.notifier).toggle('window.alwaysOnTop');
      };
      ws.onQuit = ws.quit;
      ws.initTray(alwaysOnTop: s.alwaysOnTop);
    }
    _applyWindowSettings(ws, s);
  }

  void _applyWindowSettings(WindowService ws, AppSettings s) {
    if (ws.supportsTray) {
      ws.closeToTray = s.closeToTray;
    }
    ws.setAlwaysOnTop(s.alwaysOnTop);
    ws.setOpacity(s.opacity);
    if (ws.supportsLaunchAtStartup) {
      WindowService.setLaunchAtStartup(s.launchAtStartup);
    }
  }

  @override
  Widget build(BuildContext context) {
    final appearance = ref.watch(
      settingsProvider.select(
        (s) => (
          theme: s.theme,
          accentColor: s.accentColor,
          bodyFont: s.bodyFont,
          fontSize: s.fontSize,
          fontScale: s.fontScale,
        ),
      ),
    );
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

    final themeKey = '${appearance.accentColor}|${appearance.bodyFont}';
    if (_cachedThemeKey != themeKey || _cachedLightTheme == null || _cachedDarkTheme == null) {
      final current = ref.read(settingsProvider);
      _cachedThemeKey = themeKey;
      _cachedLightTheme = buildTheme(current, Brightness.light);
      _cachedDarkTheme = buildTheme(current, Brightness.dark);
    }

    final platform = _platform;
    final appScale = ((appearance.fontSize / 15.0) * appearance.fontScale).clamp(0.70, 2.20);
    return FluentApp(
      title: 'Flstudy',
      debugShowCheckedModeBanner: false,
      scrollBehavior: const _AutoHideScrollbarBehavior(),
      themeMode: themeModeOf(appearance.theme),
      theme: _cachedLightTheme,
      darkTheme: _cachedDarkTheme,
      builder: (context, child) {
        final mq = MediaQuery.of(context);
        final combinedScale = mq.textScaler.scale(1.0) * appScale;
        Widget content = child ?? const SizedBox.shrink();
        if (platform == TargetPlatform.android && isAndroidTabletSize(mq.size)) {
          final tabletKey = '$themeKey|${_tabletSystemFont.cacheKey}';
          if (_cachedTabletThemeKey != tabletKey ||
              _cachedTabletLightTheme == null ||
              _cachedTabletDarkTheme == null) {
            final current = ref.read(settingsProvider);
            _cachedTabletThemeKey = tabletKey;
            _cachedTabletLightTheme = buildTheme(
              current,
              Brightness.light,
              tabletSystemFont: _tabletSystemFont,
            );
            _cachedTabletDarkTheme = buildTheme(
              current,
              Brightness.dark,
              tabletSystemFont: _tabletSystemFont,
            );
          }
          final isDark = FluentTheme.of(context).brightness == Brightness.dark;
          final tabletTheme =
              isDark ? _cachedTabletDarkTheme! : _cachedTabletLightTheme!;
          content = TabletSystemFontScope(
            font: _tabletSystemFont,
            child: FluentTheme(
              data: tabletTheme,
              child: DefaultTextStyle(
                style: tabletTheme.typography.body!,
                child: content,
              ),
            ),
          );
        }
        return MediaQuery(
          data: mq.copyWith(textScaler: TextScaler.linear(combinedScale)),
          child: content,
        );
      },
      home: AppShell(platform: platform),
    );
  }
}

/// 桌面端纵向滚动条仅在滚动时显示，停止滚动后自动淡出，避免常驻影响界面观感。
class _AutoHideScrollbarBehavior extends FluentScrollBehavior {
  const _AutoHideScrollbarBehavior();

  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    switch (axisDirectionToAxis(details.direction)) {
      case Axis.horizontal:
        return child;
      case Axis.vertical:
        switch (getPlatform(context)) {
          case TargetPlatform.macOS:
          case TargetPlatform.linux:
          case TargetPlatform.windows:
            return Scrollbar(
              controller: details.controller,
              thumbVisibility: false,
              fadeDuration: const Duration(milliseconds: 220),
              timeToFade: const Duration(milliseconds: 700),
              child: child,
            );
          case TargetPlatform.iOS:
          case TargetPlatform.android:
          case TargetPlatform.fuchsia:
            return child;
        }
    }
  }
}
