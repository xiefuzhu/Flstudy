import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart' as m;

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
