import 'dart:async';
import 'dart:io';
import 'dart:ui' show Rect, Size;

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/services.dart' show MethodCall, MethodChannel, MissingPluginException;
import 'package:launch_at_startup/launch_at_startup.dart';
import 'package:nativeapi/nativeapi.dart' as na;
import 'package:tray_manager/tray_manager.dart' as tray;
import 'package:window_manager/window_manager.dart';

import '../../core/log.dart';
import 'ui_state.dart';

/// Cross-platform desktop window chrome controller:
/// - Windows: `window_manager` + `tray_manager` + `launch_at_startup`
/// - macOS: native `NSWindow` bridge via `MethodChannel('dev.flstudy/window')`
class WindowService {
  WindowService(
    this.uiState, {
    bool? useNativeChannel,
    MethodChannel? channel,
  })  : _useNativeChannel = useNativeChannel ?? Platform.isMacOS,
        _channel = channel ?? _defaultWindowChannel;

  static const MethodChannel _defaultWindowChannel = MethodChannel('dev.flstudy/window');

  final UiState uiState;
  final bool _useNativeChannel;
  final MethodChannel _channel;

  na.Window? _window;
  tray.TrayIcon? _trayIcon;
  na.MenuItem? _topmostItem;
  bool closeToTray = true;
  bool _quitting = false;

  /// 当前桌面端是否支持系统托盘与关闭到托盘（仅 Windows）。
  bool get supportsTray => !_useNativeChannel && Platform.isWindows;

  /// 当前桌面端是否支持写入开机自启项（仅 Windows）。
  bool get supportsLaunchAtStartup => !_useNativeChannel && Platform.isWindows;

  /// 当前窗口是否处于全屏 / 最大化状态，供顶栏按钮实时切换图标。
  final ValueNotifier<bool> fullScreenNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<bool> maximizedNotifier = ValueNotifier<bool>(false);

  bool get isFullScreen => fullScreenNotifier.value;
  bool get isMaximized => maximizedNotifier.value;

  void Function()? onToggleTopmostFromTray;
  void Function()? onQuit;

  static const Rect defaultBounds = Rect.fromLTWH(0, 0, 520, 820);
  static const Size defaultMacSize = Size(1080, 760);

  na.Window? get window => _window;

  /// Applies bounds before the first frame is shown.
  void init() {
    if (_useNativeChannel) {
      _initNativeChannel();
      return;
    }
    _window = WindowManager.instance.getCurrent();
    final w = _window;
    if (w == null) return;
    w.title = 'Flstudy';
    w.titleBarStyle = TitleBarStyle.hidden;
    w.minimumSize = const Size(360, 400).toNative();
    _restoreBounds(w);
    maximizedNotifier.value = w.isMaximized;
    fullScreenNotifier.value = w.isFullScreen;
    w.addListener(_onEvent);
  }

  void _initNativeChannel() {
    _channel.setMethodCallHandler(_onNativeWindowEvent);
    unawaited(
      _invokeNativeMap('init', {'bounds': uiState.windowBounds}).then((res) {
        if (res == null) return;
        fullScreenNotifier.value = res['fullScreen'] == true;
        maximizedNotifier.value = res['maximized'] == true;
      }),
    );
  }

  Future<void> _onNativeWindowEvent(MethodCall call) async {
    final args = call.arguments;
    if (args is! Map) return;
    switch (call.method) {
      case 'boundsChanged':
        final x = (args['x'] as num?)?.toDouble();
        final y = (args['y'] as num?)?.toDouble();
        final w = (args['w'] as num?)?.toDouble();
        final h = (args['h'] as num?)?.toDouble();
        final maximized = args['maximized'] == true;
        maximizedNotifier.value = maximized;
        if (x != null && y != null && w != null && h != null) {
          _saveTimer?.cancel();
          _saveTimer = Timer(const Duration(milliseconds: 500), () {
            uiState.windowBounds = {'x': x, 'y': y, 'w': w, 'h': h, 'maximized': maximized};
          });
        }
      case 'fullScreenChanged':
        fullScreenNotifier.value = args['fullScreen'] == true;
    }
  }

  Future<Map<String, dynamic>?> _invokeNativeMap(String method, [Map<String, dynamic>? args]) async {
    try {
      return await _channel.invokeMapMethod<String, dynamic>(method, args);
    } on MissingPluginException {
      return null;
    } catch (e) {
      Log.warn('native window $method failed: $e');
      return null;
    }
  }

  Future<void> _invokeNativeVoid(String method, [Map<String, dynamic>? args]) async {
    try {
      await _channel.invokeMethod<void>(method, args);
    } on MissingPluginException {
      return;
    } catch (e) {
      Log.warn('native window $method failed: $e');
    }
  }

  void _restoreBounds(na.Window w) {
    final b = uiState.windowBounds;
    if (b != null) {
      final rect = Rect.fromLTWH(
        (b['x'] as num?)?.toDouble() ?? 0,
        (b['y'] as num?)?.toDouble() ?? 0,
        (b['w'] as num?)?.toDouble() ?? defaultBounds.width,
        (b['h'] as num?)?.toDouble() ?? defaultBounds.height,
      );
      if (_isOnAnyDisplay(rect)) {
        w.bounds = rect.toNative();
        if (b['maximized'] == true) w.maximize();
        return;
      }
    }
    resetBounds();
  }

  bool _isOnAnyDisplay(Rect r) {
    try {
      final displays = na.DisplayManager.instance.getAll();
      if (displays.isEmpty) return true;
      final center = r.center;
      for (final d in displays) {
        final wa = d.workArea;
        final area = Rect.fromLTWH(wa.x, wa.y, wa.width, wa.height);
        if (area.contains(center)) return true;
      }
      return false;
    } catch (e) {
      Log.warn('display query failed: $e');
      return true;
    }
  }

  /// Centers the window on the primary display with the default size.
  void resetBounds() {
    if (_useNativeChannel) {
      unawaited(
        _invokeNativeMap('resetBounds', {
          'w': defaultMacSize.width,
          'h': defaultMacSize.height,
        }).then((res) {
          if (res != null) {
            uiState.windowBounds = Map<String, dynamic>.from(res);
          }
        }),
      );
      return;
    }
    final w = _window;
    if (w == null) return;
    if (w.isMaximized) w.unmaximize();
    w.setSize(defaultBounds.size.toNative(), false);
    w.center();
    _saveBounds();
  }

  Timer? _saveTimer;

  void _onEvent(WindowEvent event) {
    switch (event) {
      case WindowCloseRequestedEvent():
        if (closeToTray && !_quitting) {
          event.request.cancel();
          _saveBounds();
          uiState.saveSync();
          _window?.hide();
        } else {
          _saveBounds();
          uiState.saveSync();
        }
      case WindowMovedEvent() || WindowResizedEvent() || WindowMaximizedEvent() || WindowRestoredEvent():
        maximizedNotifier.value = _window?.isMaximized ?? false;
        fullScreenNotifier.value = _window?.isFullScreen ?? false;
        _saveTimer?.cancel();
        _saveTimer = Timer(const Duration(milliseconds: 500), _saveBounds);
      case WindowEnteredFullScreenEvent():
        fullScreenNotifier.value = true;
      case WindowExitedFullScreenEvent():
        fullScreenNotifier.value = false;
        maximizedNotifier.value = _window?.isMaximized ?? false;
      default:
        break;
    }
  }

  void _saveBounds() {
    final w = _window;
    if (w == null || w.isMinimized || w.isFullScreen) return;
    final maximized = w.isMaximized;
    final prev = uiState.windowBounds;
    if (maximized && prev != null) {
      uiState.windowBounds = {...prev, 'maximized': true};
      return;
    }
    final r = w.bounds.toRect();
    uiState.windowBounds = {'x': r.left, 'y': r.top, 'w': r.width, 'h': r.height, 'maximized': maximized};
  }

  // ---- title bar actions ----

  void minimize() {
    if (_useNativeChannel) {
      unawaited(_invokeNativeVoid('minimize'));
      return;
    }
    _window?.minimize();
  }

  void toggleMaximize() {
    if (_useNativeChannel) {
      unawaited(_invokeNativeVoid('toggleMaximize'));
      return;
    }
    final w = _window;
    if (w == null) return;
    if (w.isFullScreen) {
      w.isFullScreen = false;
      fullScreenNotifier.value = false;
      return;
    }
    if (w.isMaximized) {
      w.unmaximize();
      maximizedNotifier.value = false;
    } else {
      w.maximize();
      maximizedNotifier.value = true;
    }
  }

  void toggleFullScreen() {
    if (_useNativeChannel) {
      unawaited(_invokeNativeVoid('toggleFullScreen'));
      return;
    }
    final w = _window;
    if (w == null) return;
    final next = !w.isFullScreen;
    w.isFullScreen = next;
    fullScreenNotifier.value = next;
  }

  void exitFullScreen() {
    if (_useNativeChannel) {
      if (!fullScreenNotifier.value) return;
      unawaited(_invokeNativeVoid('exitFullScreen'));
      return;
    }
    final w = _window;
    if (w == null || !w.isFullScreen) return;
    w.isFullScreen = false;
    fullScreenNotifier.value = false;
  }

  void close() {
    if (_useNativeChannel) {
      unawaited(_invokeNativeVoid('close'));
      return;
    }
    _window?.close();
  }

  void showAndFocus() {
    if (_useNativeChannel) {
      unawaited(_invokeNativeVoid('showAndFocus'));
      return;
    }
    final w = _window;
    if (w == null) return;
    if (w.isMinimized) w.restore();
    w.show();
    w.focus();
  }

  void setAlwaysOnTop(bool v) {
    if (_useNativeChannel) {
      unawaited(_invokeNativeVoid('setAlwaysOnTop', {'value': v}));
      return;
    }
    _window?.isAlwaysOnTop = v;
    _topmostItem?.state = v ? na.MenuItemState.checked : na.MenuItemState.unchecked;
  }

  void setOpacity(double v) {
    final clamped = v.clamp(0.3, 1.0);
    if (_useNativeChannel) {
      unawaited(_invokeNativeVoid('setOpacity', {'value': clamped}));
      return;
    }
    _window?.opacity = clamped;
  }

  // ---- tray ----

  void initTray({required bool alwaysOnTop}) {
    if (!supportsTray || _trayIcon != null) return;
    try {
      final icon = tray.TrayIcon.create();
      if (icon == null) return;
      final img = tray.ImageAsset.fromAsset('assets/icons/tray.png');
      if (img != null) icon.icon = img;
      icon.setTooltip('Flstudy');

      final menu = tray.Menu.create()!;
      final show = tray.MenuItem.createWithLabelAndType('显示主窗口', tray.MenuItemType.normal)!;
      show.addListener((e) {
        if (e is tray.MenuItemClickedEvent) showAndFocus();
      });
      final topmost = tray.MenuItem.createWithLabelAndType('切换置顶', tray.MenuItemType.checkbox)!;
      topmost.state = alwaysOnTop ? na.MenuItemState.checked : na.MenuItemState.unchecked;
      topmost.addListener((e) {
        if (e is tray.MenuItemClickedEvent) onToggleTopmostFromTray?.call();
      });
      final quit = tray.MenuItem.createWithLabelAndType('退出', tray.MenuItemType.normal)!;
      quit.addListener((e) {
        if (e is tray.MenuItemClickedEvent) onQuit?.call();
      });
      menu.addItem(show);
      menu.addItem(topmost);
      menu.addSeparator();
      menu.addItem(quit);
      icon.setContextMenu(menu);
      icon.setContextMenuTrigger(tray.ContextMenuTrigger.rightClicked);
      icon.addListener((e) {
        if (e is tray.TrayIconClickedEvent || e is tray.TrayIconDoubleClickedEvent) showAndFocus();
      });
      icon.setVisible(true);
      _trayIcon = icon;
      _topmostItem = topmost;
    } catch (e, st) {
      Log.error('tray init failed', e, st);
    }
  }

  /// Exits the application for real (tray "退出" / app.quit).
  void quit() {
    _quitting = true;
    _saveTimer?.cancel();
    if (!_useNativeChannel) {
      _saveBounds();
    }
    uiState.saveSync();
    try {
      _trayIcon?.dispose();
    } catch (_) {}
    _trayIcon = null;
    exit(0);
  }

  // ---- launch at startup ----

  static void setupLaunchAtStartup() {
    if (!Platform.isWindows) return;
    launchAtStartup.setup(appName: 'Flstudy', appPath: Platform.resolvedExecutable);
  }

  static Future<void> setLaunchAtStartup(bool enabled) async {
    if (!Platform.isWindows) return;
    try {
      final current = await launchAtStartup.isEnabled();
      if (current == enabled) return;
      enabled ? await launchAtStartup.enable() : await launchAtStartup.disable();
    } catch (e) {
      Log.warn('launch at startup failed: $e');
    }
  }
}
