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

bool _isMobilePlatform() {
  if (defaultTargetPlatform == TargetPlatform.android ||
      defaultTargetPlatform == TargetPlatform.iOS) {
    return true;
  }
  return !kIsWeb && (Platform.isAndroid || Platform.isIOS);
}

TargetPlatform _mobileTargetPlatform() {
  if (defaultTargetPlatform == TargetPlatform.iOS || (!kIsWeb && Platform.isIOS)) {
    return TargetPlatform.iOS;
  }
  return TargetPlatform.android;
}
