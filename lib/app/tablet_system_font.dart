import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';

/// Android 平板判定阈值（与 Android 官方 `sw600dp` 规范一致，横竖屏均不会命中手机）。
const double kAndroidTabletShortestSide = 600.0;

bool isAndroidTabletSize(Size size) =>
    size.shortestSide >= kAndroidTabletShortestSide;

/// 已解析的 Android 平板系统字体（仅用于 Android 平板，其他端一律为 `null`）。
@immutable
class TabletSystemFont {
  const TabletSystemFont({
    this.primaryFamily,
    this.fallbackFamilies = const [],
  });

  /// 动态加载到 Flutter 引擎的平板系统主字体族；为 `null` 时使用 Android 原生默认 `sans-serif`。
  final String? primaryFamily;

  /// 动态加载的补充字体族（例如独立的中文字体文件），为空时交由系统默认回退链处理。
  final List<String> fallbackFamilies;

  String get cacheKey => '${primaryFamily ?? ''}|${fallbackFamilies.join(',')}';

  @override
  bool operator ==(Object other) =>
      other is TabletSystemFont &&
      other.primaryFamily == primaryFamily &&
      other.fallbackFamilies.length == fallbackFamilies.length &&
      _listEquals(other.fallbackFamilies, fallbackFamilies);

  @override
  int get hashCode => Object.hash(primaryFamily, Object.hashAll(fallbackFamilies));

  static bool _listEquals(List<String> a, List<String> b) {
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// 仅在 Android 平板挂载的字体作用域；Windows / macOS / Android 手机均为 `null`。
class TabletSystemFontScope extends InheritedWidget {
  const TabletSystemFontScope({
    super.key,
    required this.font,
    required super.child,
  });

  final TabletSystemFont font;

  static TabletSystemFont? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<TabletSystemFontScope>()?.font;

  @override
  bool updateShouldNotify(TabletSystemFontScope oldWidget) =>
      font != oldWidget.font;
}

/// 负责从 Android 平板原生层查询当前生效的系统/主题字体文件，并通过 [FontLoader] 动态注册。
class TabletSystemFontLoader {
  static const MethodChannel _channel = MethodChannel('dev.flstudy/system_font');
  static const int _maxSingleFileBytes = 35 * 1024 * 1024;
  static const int _maxTotalBytes = 48 * 1024 * 1024;

  static String? _lastSignature;
  static TabletSystemFont _cached = const TabletSystemFont();
  static int _generation = 0;

  /// 仅在 Android 平板（原生 `smallestScreenWidthDp >= 600`）查询并加载系统字体；
  /// 其他平台或手机直接返回空配置，不触发任何文件读取。
  static Future<TabletSystemFont> loadIfNeeded() async {
    if (!Platform.isAndroid) return const TabletSystemFont();
    try {
      final raw = await _channel.invokeMapMethod<String, Object?>(
        'resolveTabletSystemFonts',
      );
      if (raw == null) return const TabletSystemFont();

      final signature = (raw['signature'] as String?) ?? '';
      if (signature == _lastSignature && _lastSignature != null) {
        return _cached;
      }

      final latinPaths = _stringList(raw['latin']);
      final cjkPaths = _stringList(raw['cjk']);
      if (latinPaths.isEmpty && cjkPaths.isEmpty) {
        _lastSignature = signature;
        _cached = const TabletSystemFont();
        return _cached;
      }

      final gen = ++_generation;
      var budget = _maxTotalBytes;
      String? primaryFamily;
      final fallbacks = <String>[];

      final latinBytes = await _readFontFiles(latinPaths, budget);
      budget -= latinBytes.totalBytes;
      if (latinBytes.files.isNotEmpty) {
        final family = '__flstudy_tablet_sys_a_$gen';
        await _registerFamily(family, latinBytes.files);
        primaryFamily = family;
      }

      final cjkBytes = await _readFontFiles(cjkPaths, budget);
      if (cjkBytes.files.isNotEmpty) {
        final family = '__flstudy_tablet_sys_b_$gen';
        await _registerFamily(family, cjkBytes.files);
        if (primaryFamily == null) {
          primaryFamily = family;
        } else {
          fallbacks.add(family);
        }
      }

      _lastSignature = signature;
      _cached = TabletSystemFont(
        primaryFamily: primaryFamily,
        fallbackFamilies: fallbacks,
      );
      return _cached;
    } catch (_) {
      return _cached;
    }
  }

  static List<String> _stringList(Object? raw) {
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is String && item.isNotEmpty) item,
    ];
  }

  static Future<({List<Uint8List> files, int totalBytes})> _readFontFiles(
    List<String> paths,
    int remainingBudget,
  ) async {
    final loaded = <Uint8List>[];
    var used = 0;
    for (final path in paths) {
      if (remainingBudget - used <= 0) break;
      try {
        final file = File(path);
        if (!await file.exists()) continue;
        final size = await file.length();
        if (size <= 0 || size > _maxSingleFileBytes) continue;
        if (used + size > remainingBudget) continue;
        final bytes = await file.readAsBytes();
        if (bytes.isEmpty) continue;
        loaded.add(bytes);
        used += bytes.length;
      } catch (_) {
        // 单个系统字体文件无读取权限时静默跳过，避免影响界面渲染
      }
    }
    return (files: loaded, totalBytes: used);
  }

  static Future<void> _registerFamily(String family, List<Uint8List> files) async {
    final loader = FontLoader(family);
    for (final bytes in files) {
      loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
    }
    await loader.load();
  }
}
