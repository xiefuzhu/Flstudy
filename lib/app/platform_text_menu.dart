import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart' as m;

/// 仅接受向右滑动（或当 [allowLeft] 为真时接受双向滑动）的水平拖拽识别器：
/// - 放在 `SelectionArea` 内部时优先级高于 `SelectableRegion` 空吞触控拖动的 `TapAndHorizontalDragGestureRecognizer`，
///   同时低于其内部的 `Slider` / 横向滚动表格 / 纵向列表，从而支持手机端屏幕任意位置右滑唤出抽屉且不干扰页内手势。
class AndroidDrawerDragRecognizer extends HorizontalDragGestureRecognizer {
  AndroidDrawerDragRecognizer({
    super.debugOwner,
    this.allowLeft = false,
  });

  bool allowLeft;

  @override
  bool hasSufficientGlobalDistanceToAccept(
    PointerDeviceKind pointerDeviceKind,
    double? deviceTouchSlop,
  ) {
    final slop = computeHitSlop(pointerDeviceKind, gestureSettings);
    if (allowLeft) {
      return globalDistanceMoved.abs() > slop;
    }
    return globalDistanceMoved > slop;
  }
}

/// 由 `AndroidShell` 向下提供的手机端全屏右滑抽屉作用域。
/// 宽屏平板与桌面端不会启用（[enabled] 为 `false` 或作用域为 `null`）。
class AndroidDrawerDragScope extends InheritedWidget {
  const AndroidDrawerDragScope({
    super.key,
    required this.enabled,
    required this.onDragStart,
    required this.onDragUpdate,
    required this.onDragEnd,
    required super.child,
  });

  final bool enabled;
  final GestureDragStartCallback onDragStart;
  final GestureDragUpdateCallback onDragUpdate;
  final GestureDragEndCallback onDragEnd;

  static AndroidDrawerDragScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AndroidDrawerDragScope>();

  @override
  bool updateShouldNotify(AndroidDrawerDragScope oldWidget) =>
      enabled != oldWidget.enabled;
}

/// 当前应用内是否存在非空文本选区（用于移动端在划选期间暂停边缘抽屉手势，避免抢占水滴把手拖拽）。
final ValueNotifier<bool> activeTextSelectionNotifier = ValueNotifier<bool>(false);

final Set<Object> _activeSelectionOwners = <Object>{};

void _setSelectionOwnerActive(Object owner, bool active) {
  final changed = active
      ? _activeSelectionOwners.add(owner)
      : _activeSelectionOwners.remove(owner);
  if (!changed) return;
  final next = _activeSelectionOwners.isNotEmpty;
  if (activeTextSelectionNotifier.value != next) {
    activeTextSelectionNotifier.value = next;
  }
}

/// 包装 `SelectionArea`：
/// - 统一接入多端上下文菜单（Windows Fluent / macOS 原生 / Android Material 3 横条）；
/// - Android 端使用不穿透 Overlay 的 48x48 不透明水滴把手热区，防止底层水平手势抢断把手拖拽；
/// - 自动同步 [activeTextSelectionNotifier] 供 `AndroidShell` 在选区激活期间暂停边缘抽屉手势。
class PlatformSelectionArea extends StatefulWidget {
  const PlatformSelectionArea({
    super.key,
    required this.child,
    this.focusNode,
    this.onSelectionChanged,
  });

  final Widget child;
  final FocusNode? focusNode;
  final ValueChanged<SelectedContent?>? onSelectionChanged;

  @override
  State<PlatformSelectionArea> createState() => _PlatformSelectionAreaState();
}

class _PlatformSelectionAreaState extends State<PlatformSelectionArea> {
  @override
  void dispose() {
    _setSelectionOwnerActive(this, false);
    super.dispose();
  }

  void _handleSelectionChanged(SelectedContent? content) {
    final hasSelection = content != null && content.plainText.isNotEmpty;
    _setSelectionOwnerActive(this, hasSelection);
    widget.onSelectionChanged?.call(content);
  }

  @override
  Widget build(BuildContext context) {
    final drawerDrag = AndroidDrawerDragScope.maybeOf(context);
    Widget content = widget.child;
    if (drawerDrag != null) {
      // 始终保持 RawGestureDetector 节点位置稳定，仅切换 gestures 映射，
      // 避免文本选区激活/取消或横竖屏切换时卸载重建子树导致选区或滚动状态丢失。
      content = RawGestureDetector(
        behavior: HitTestBehavior.translucent,
        gestures: drawerDrag.enabled
            ? <Type, GestureRecognizerFactory>{
                AndroidDrawerDragRecognizer:
                    GestureRecognizerFactoryWithHandlers<
                        AndroidDrawerDragRecognizer>(
                  () => AndroidDrawerDragRecognizer(debugOwner: this),
                  (AndroidDrawerDragRecognizer instance) {
                    instance
                      ..allowLeft = false
                      ..onStart = drawerDrag.onDragStart
                      ..onUpdate = drawerDrag.onDragUpdate
                      ..onEnd = drawerDrag.onDragEnd;
                  },
                ),
              }
            : const <Type, GestureRecognizerFactory>{},
        child: content,
      );
    }
    return SelectionArea(
      focusNode: widget.focusNode,
      selectionControls: platformTextSelectionControls(),
      contextMenuBuilder: platformSelectionContextMenuBuilder,
      onSelectionChanged: _handleSelectionChanged,
      child: content,
    );
  }
}

/// Android 专用不透明水滴把手控件：
/// Flutter `material_ui` 默认水滴把手采用 `HitTestBehavior.translucent`，导致触控按在把手上时会穿透
/// `Overlay` 命中底层 `SelectableRegion` / `AndroidShell`（8dp 水平手势阈值），把需要 16dp 的把手拖拽
/// `PanGestureRecognizer` 提前打断。此处将整个 48×48 交互热区设为 `HitTestBehavior.opaque` 且视觉锚点完全不变。
class _AndroidOpaqueHandleSelectionControls
    extends m.MaterialTextSelectionControls
    with TextSelectionHandleControls {
  static const double _visualSize = 22.0;
  static const double _interactiveSize = 48.0;
  static const double _pad = (_interactiveSize - _visualSize) / 2.0;

  @override
  Size getHandleSize(double textLineHeight) =>
      const Size(_interactiveSize, _interactiveSize);

  @override
  Offset getHandleAnchor(TextSelectionHandleType type, double textLineHeight) =>
      super.getHandleAnchor(type, textLineHeight) + const Offset(_pad, _pad);

  @override
  Widget buildHandle(
    BuildContext context,
    TextSelectionHandleType type,
    double textHeight, [
    VoidCallback? onTap,
  ]) {
    return Listener(
      behavior: HitTestBehavior.opaque,
      child: SizedBox.square(
        dimension: _interactiveSize,
        child: Center(
          child: super.buildHandle(context, type, textHeight, onTap),
        ),
      ),
    );
  }
}

final TextSelectionControls _androidOpaqueHandleSelectionControls =
    _AndroidOpaqueHandleSelectionControls();

bool isMobileSelectionPlatform() => _isMobilePlatform();

/// 返回适配当前平台的选择把手控件：
/// - Android：使用不穿透 Overlay 的 Material 水滴把手；
/// - 其余平台：返回 `null` 以保持框架默认实现（Windows / macOS / iOS 不受影响）。
TextSelectionControls? platformTextSelectionControls() {
  if (_isAndroidPlatform()) return _androidOpaqueHandleSelectionControls;
  return null;
}

/// 返回适配当前平台的放大镜配置（移动端启用系统自适应放大镜，桌面端关闭）。
TextMagnifierConfiguration platformTextMagnifierConfiguration() {
  if (_isMobilePlatform()) {
    return m.TextMagnifier.adaptiveMagnifierConfiguration;
  }
  return TextMagnifierConfiguration.disabled;
}

/// 根据当前运行平台构建 [TextBox] 文本上下文菜单：
/// - 桌面端（Windows / macOS / Linux）：保留 Fluent UI 原生右键菜单；
/// - 移动端（Android / iOS）：使用平台原生的横向浮动工具条（多余系统扩展自动折叠进「更多」可滚动菜单），
///   避免在手机上出现 `Ctrl+X/C/V` 桌面快捷键和大量第三方 `ACTION_PROCESS_TEXT` 撑爆屏幕溢出。
Widget platformTextContextMenuBuilder(
  BuildContext context,
  EditableTextState editableTextState,
) {
  final isMobile = _isMobilePlatform();
  if (!isMobile) {
    return TextBox.defaultContextMenuBuilder(context, editableTextState);
  }

  final targetPlatform = _mobileTargetPlatform();
  final brightness = FluentTheme.maybeOf(context)?.brightness ?? Brightness.light;
  final themeData = (brightness == Brightness.dark
          ? m.ThemeData.dark(useMaterial3: true)
          : m.ThemeData.light(useMaterial3: true))
      .copyWith(platform: targetPlatform);

  return m.Theme(
    data: themeData,
    child: m.AdaptiveTextSelectionToolbar.buttonItems(
      anchors: editableTextState.contextMenuAnchors,
      buttonItems: editableTextState.contextMenuButtonItems,
    ),
  );
}

/// 根据当前运行平台构建 [SelectionArea] / [SelectableRegion] 文本选择上下文菜单：
/// - Windows / Linux：使用 Fluent UI 原生右键菜单（与 TextBox 视觉统一）；
/// - macOS：使用平台原生桌面右键菜单；
/// - Android / iOS：使用平台原生横向浮动工具条并同步当前亮暗主题。
Widget platformSelectionContextMenuBuilder(
  BuildContext context,
  SelectableRegionState selectableRegionState,
) {
  final items = selectableRegionState.contextMenuButtonItems;
  if (items.isEmpty) return const SizedBox.shrink();

  if (_isMobilePlatform()) {
    final targetPlatform = _mobileTargetPlatform();
    final brightness = FluentTheme.maybeOf(context)?.brightness ?? Brightness.light;
    final themeData = (brightness == Brightness.dark
            ? m.ThemeData.dark(useMaterial3: true)
            : m.ThemeData.light(useMaterial3: true))
        .copyWith(platform: targetPlatform);
    return m.Theme(
      data: themeData,
      child: m.AdaptiveTextSelectionToolbar.buttonItems(
        anchors: selectableRegionState.contextMenuAnchors,
        buttonItems: items,
      ),
    );
  }

  if (_isMacPlatform()) {
    return m.AdaptiveTextSelectionToolbar.selectableRegion(
      selectableRegionState: selectableRegionState,
    );
  }

  return WindowsTextSelectionToolbar(
    anchors: selectableRegionState.contextMenuAnchors,
    buttonItems: items,
  );
}

bool _isAndroidPlatform() {
  if (defaultTargetPlatform == TargetPlatform.android) return true;
  if (defaultTargetPlatform == TargetPlatform.iOS ||
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux) {
    return !kIsWeb && Platform.isAndroid;
  }
  return !kIsWeb && Platform.isAndroid;
}

bool _isMobilePlatform() {
  if (defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS) {
    return true;
  }
  return !kIsWeb && (Platform.isAndroid || Platform.isIOS);
}

bool _isMacPlatform() {
  if (defaultTargetPlatform == TargetPlatform.macOS) return true;
  return !kIsWeb && Platform.isMacOS;
}

TargetPlatform _mobileTargetPlatform() {
  if (defaultTargetPlatform == TargetPlatform.iOS || (!kIsWeb && Platform.isIOS)) {
    return TargetPlatform.iOS;
  }
  return TargetPlatform.android;
}
