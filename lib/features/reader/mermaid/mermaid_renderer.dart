import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show MethodChannel, MissingPluginException, PlatformException, rootBundle;
import 'package:path/path.dart' as p;
import 'package:webview_windows/webview_windows.dart';

import '../../../core/log.dart';
import '../../../core/paths.dart';

class MermaidRenderResult {
  const MermaidRenderResult({this.pngFile, this.svgText, this.error});

  final File? pngFile;
  final String? svgText;
  final String? error;

  bool get ok => pngFile != null || svgText != null;
}

class MermaidBackendOutput {
  const MermaidBackendOutput({this.pngBase64, this.svgText, this.error});

  final String? pngBase64;
  final String? svgText;
  final String? error;
}

/// 跨平台 Mermaid 离屏渲染后端接口（Windows WebView2 / macOS WKWebView / Android WebView）。
abstract class MermaidRenderBackend {
  const MermaidRenderBackend();

  bool get isSupported => true;

  Future<String?> checkStatus();

  Future<MermaidBackendOutput> render({
    required String id,
    required String source,
    required bool dark,
    required String hostDir,
  });

  Future<void> dispose();
}

class _RenderJob {
  _RenderJob(this.id, this.source, this.dark, this.cachePath);
  final String id;
  final String source;
  final bool dark;
  final String cachePath;
  final Completer<MermaidRenderResult> completer = Completer();
}

/// Cross-platform offscreen Mermaid renderer with SHA-256 + theme PNG/SVG cache.
class MermaidRenderer {
  MermaidRenderer._(
    this._backend,
    this._cacheDirOverride,
    this._hostDirPreparer,
  );

  @visibleForTesting
  factory MermaidRenderer.forTest({
    required MermaidRenderBackend backend,
    required String cacheDir,
    String? hostDir,
  }) =>
      MermaidRenderer._(
        backend,
        cacheDir,
        () async => hostDir ?? cacheDir,
      );

  static final MermaidRenderer instance = MermaidRenderer._(_createPlatformBackend(), null, null);

  static const MethodChannel _nativeChannel = MethodChannel('dev.flstudy/mermaid');

  /// 当前运行平台是否具备 Mermaid 离线渲染能力（Windows / macOS / Android）。
  static bool get isPlatformSupported => Platform.isWindows || Platform.isMacOS || Platform.isAndroid;

  static MermaidRenderBackend _createPlatformBackend() {
    if (Platform.isWindows) return _WebView2MermaidBackend();
    if (Platform.isMacOS || Platform.isAndroid) {
      return _MethodChannelMermaidBackend(_nativeChannel);
    }
    return const _UnsupportedMermaidBackend();
  }

  final MermaidRenderBackend _backend;
  final String? _cacheDirOverride;
  final Future<String> Function()? _hostDirPreparer;

  final List<_RenderJob> _queue = [];
  final Map<String, File> _memoryCache = {};
  final Map<String, String> _svgMemoryCache = {};
  _RenderJob? _active;
  int _seq = 0;
  Future<String>? _preparedHostDir;

  String get _mermaidCacheDir => _cacheDirOverride ?? AppPaths.instance.mermaidCacheDir;

  String _cacheKey(String source, {required bool dark}) {
    final hash = sha256.convert(utf8.encode(source.trim())).toString();
    return '$hash-${dark ? 'dark' : 'light'}';
  }

  /// 同步检查内存与磁盘缓存，命中时直接返回 PNG，避免流式重绘或滚动闪烁。
  File? cachedPngSync(String source, {required bool dark}) {
    final key = _cacheKey(source, dark: dark);
    final mem = _memoryCache[key];
    if (mem != null && mem.existsSync() && mem.lengthSync() > 0) {
      return mem;
    }
    if (_cacheDirOverride == null && AppPaths.instanceOrNull == null) {
      return null;
    }
    final cached = File(p.join(_mermaidCacheDir, '$key.png'));
    if (cached.existsSync() && cached.lengthSync() > 0) {
      _memoryCache[key] = cached;
      return cached;
    }
    return null;
  }

  /// 同步检查 SVG 缓存（如 canvas 无法导出时的无损降级产物）。
  String? cachedSvgSync(String source, {required bool dark}) {
    final key = _cacheKey(source, dark: dark);
    return _svgMemoryCache[key];
  }

  /// Checks whether Microsoft Edge WebView2 Runtime is installed (Windows legacy API).
  static Future<String?> checkWebView2Version() async {
    if (!Platform.isWindows) return null;
    return instance._backend.checkStatus();
  }

  /// Checks the active Mermaid rendering engine status on the current platform.
  static Future<String> checkEngineStatus() async {
    final status = await instance._backend.checkStatus();
    if (status != null && status.isNotEmpty) {
      return status;
    }
    if (Platform.isWindows) {
      return '未检测到 WebView2 Runtime（Mermaid 将降级显示源码；请安装 Microsoft Edge WebView2 Runtime）';
    }
    if (Platform.isMacOS) {
      return 'WKWebView（系统内置）';
    }
    if (Platform.isAndroid) {
      return 'Android WebView（系统内置）';
    }
    return '当前平台未启用离线 WebView 渲染（降级显示源码）';
  }

  Future<String> _ensureHostDir() {
    final preparer = _hostDirPreparer;
    if (preparer != null) return preparer();
    return _preparedHostDir ??= _prepareDefaultHostDir();
  }

  Future<String> _prepareDefaultHostDir() async {
    final hostDir = p.join(AppPaths.instance.cacheDir, 'mermaid_host');
    Directory(hostDir).createSync(recursive: true);
    final htmlText = await rootBundle.loadString('assets/mermaid/render.html');
    await File(p.join(hostDir, 'render.html')).writeAsString(htmlText);

    final jsDest = File(p.join(hostDir, 'mermaid.min.js'));
    if (!jsDest.existsSync() || jsDest.lengthSync() < 100000) {
      final jsBytes = await rootBundle.load('assets/mermaid/mermaid.min.js');
      await jsDest.writeAsBytes(jsBytes.buffer.asUint8List(), flush: true);
    }
    return hostDir;
  }

  /// Renders [source] for [dark] theme, returning cached PNG/SVG or rendering via platform WebView.
  Future<MermaidRenderResult> render(String source, {required bool dark}) async {
    final cached = cachedPngSync(source, dark: dark);
    if (cached != null) {
      return MermaidRenderResult(pngFile: cached);
    }
    final cachedSvg = cachedSvgSync(source, dark: dark);
    if (cachedSvg != null) {
      return MermaidRenderResult(svgText: cachedSvg);
    }

    if (!_backend.isSupported) {
      return const MermaidRenderResult(error: '当前平台暂不支持离线 Mermaid 渲染，已降级显示源码');
    }

    final key = _cacheKey(source, dark: dark);
    final cachePath = p.join(_mermaidCacheDir, '$key.png');

    final job = _RenderJob('m${++_seq}', source, dark, cachePath);
    _queue.add(job);
    unawaited(_pump());
    return job.completer.future;
  }

  Future<void> _pump() async {
    if (_active != null || _queue.isEmpty) return;
    final job = _queue.removeAt(0);
    _active = job;

    try {
      final hostDir = await _ensureHostDir();
      final out = await _backend.render(
        id: job.id,
        source: job.source,
        dark: job.dark,
        hostDir: hostDir,
      );
      if (out.error != null) {
        job.completer.complete(MermaidRenderResult(error: out.error));
      } else if (out.pngBase64 != null && out.pngBase64!.isNotEmpty) {
        try {
          final bytes = base64Decode(out.pngBase64!);
          final file = File(job.cachePath);
          file.parent.createSync(recursive: true);
          file.writeAsBytesSync(bytes, flush: true);
          _memoryCache[_cacheKey(job.source, dark: job.dark)] = file;
          job.completer.complete(MermaidRenderResult(pngFile: file));
        } catch (e) {
          job.completer.complete(MermaidRenderResult(error: '保存 Mermaid 缓存失败：$e'));
        }
      } else if (out.svgText != null && out.svgText!.isNotEmpty) {
        _svgMemoryCache[_cacheKey(job.source, dark: job.dark)] = out.svgText!;
        job.completer.complete(MermaidRenderResult(svgText: out.svgText));
      } else {
        job.completer.complete(const MermaidRenderResult(error: 'Mermaid 未返回图像数据'));
      }
    } catch (e, st) {
      Log.warn('Mermaid render failed: $e\n$st');
      if (!job.completer.isCompleted) {
        job.completer.complete(MermaidRenderResult(error: 'Mermaid 渲染失败：$e'));
      }
    } finally {
      if (_active == job) _active = null;
      if (_queue.isNotEmpty) unawaited(_pump());
    }
  }

  Future<void> dispose() async {
    _preparedHostDir = null;
    await _backend.dispose();
  }
}

/// Windows WebView2 离屏渲染后端。
class _WebView2MermaidBackend extends MermaidRenderBackend {
  WebviewController? _controller;
  StreamSubscription? _msgSub;
  bool _initialized = false;
  bool _unavailable = false;
  String? _unavailableReason;
  Completer<bool>? _initCompleter;
  Completer<void>? _pageReady;

  String? _activeId;
  Completer<MermaidBackendOutput>? _activeCompleter;

  @override
  Future<String?> checkStatus() async {
    try {
      final ver = await WebviewController.getWebViewVersion();
      return (ver == null || ver.isEmpty) ? null : 'WebView2 $ver';
    } catch (_) {
      return null;
    }
  }

  @override
  Future<MermaidBackendOutput> render({
    required String id,
    required String source,
    required bool dark,
    required String hostDir,
  }) async {
    if (_unavailable) {
      return MermaidBackendOutput(error: _unavailableReason ?? 'WebView2 不可用');
    }
    final ok = await _ensureInitialized(hostDir);
    if (!ok) {
      return MermaidBackendOutput(error: _unavailableReason ?? 'WebView2 初始化失败');
    }
    final ctrl = _controller;
    if (ctrl == null) {
      return const MermaidBackendOutput(error: 'WebView2 未初始化');
    }

    final completer = Completer<MermaidBackendOutput>();
    _activeId = id;
    _activeCompleter = completer;

    final timer = Timer(const Duration(seconds: 12), () {
      if (_activeId == id && !completer.isCompleted) {
        _activeId = null;
        _activeCompleter = null;
        completer.complete(const MermaidBackendOutput(error: 'Mermaid 渲染超时（12 秒）'));
      }
    });

    try {
      await ctrl.postWebMessage(jsonEncode({
        'type': 'render',
        'id': id,
        'source': source,
        'dark': dark,
      }));
      return await completer.future;
    } finally {
      timer.cancel();
    }
  }

  Future<bool> _ensureInitialized(String hostDir) async {
    if (_initialized) return true;
    if (_unavailable) return false;
    if (_initCompleter != null) return _initCompleter!.future;

    _initCompleter = Completer<bool>();
    try {
      final ver = await WebviewController.getWebViewVersion();
      if (ver == null || ver.isEmpty) {
        _unavailable = true;
        _unavailableReason = '未检测到 WebView2 Runtime，降级为源码显示';
        _initCompleter!.complete(false);
        return false;
      }

      final ctrl = WebviewController();
      await ctrl.initialize();
      await ctrl.setPopupWindowPolicy(WebviewPopupWindowPolicy.deny);
      await ctrl.addVirtualHostNameMapping('mermaid.local', hostDir, WebviewHostResourceAccessKind.allow);

      _pageReady = Completer<void>();
      _msgSub = ctrl.webMessage.listen(_onMessage);
      await ctrl.loadUrl('https://mermaid.local/render.html');

      await _pageReady!.future.timeout(const Duration(seconds: 15));
      _controller = ctrl;
      _initialized = true;
      _initCompleter!.complete(true);
      return true;
    } on MissingPluginException catch (e) {
      Log.warn('Mermaid WebView2 plugin unavailable: $e');
      _unavailable = true;
      _unavailableReason = '当前运行环境不支持 WebView2 插件';
      if (!_initCompleter!.isCompleted) _initCompleter!.complete(false);
      return false;
    } catch (e, st) {
      Log.warn('Mermaid WebView2 init failed: $e\n$st');
      final completer = _initCompleter;
      _initCompleter = null;
      await _msgSub?.cancel();
      _msgSub = null;
      _unavailableReason = 'Mermaid 渲染引擎初始化失败：$e';
      if (completer != null && !completer.isCompleted) completer.complete(false);
      return false;
    }
  }

  void _onMessage(dynamic raw) {
    dynamic msg = raw;
    if (msg is String) {
      try {
        msg = jsonDecode(msg);
      } catch (_) {
        return;
      }
    }
    if (msg is! Map) return;
    if (msg['type'] == 'ready') {
      if (_pageReady != null && !_pageReady!.isCompleted) {
        _pageReady!.complete();
      }
      return;
    }
    final completer = _activeCompleter;
    if (completer == null || msg['id'] != _activeId) return;
    _activeId = null;
    _activeCompleter = null;
    if (msg['error'] != null) {
      completer.complete(MermaidBackendOutput(error: msg['error'].toString()));
    } else if (msg['png'] is String && (msg['png'] as String).isNotEmpty) {
      completer.complete(MermaidBackendOutput(pngBase64: msg['png'] as String));
    } else if (msg['svg'] is String && (msg['svg'] as String).isNotEmpty) {
      completer.complete(MermaidBackendOutput(svgText: msg['svg'] as String));
    } else {
      completer.complete(const MermaidBackendOutput(error: 'Mermaid 未返回图像数据'));
    }
  }

  @override
  Future<void> dispose() async {
    await _msgSub?.cancel();
    try {
      await _controller?.dispose();
    } catch (_) {}
    _controller = null;
    _initialized = false;
    _initCompleter = null;
  }
}

/// macOS WKWebView / Android WebView 原生 MethodChannel 离线渲染后端。
class _MethodChannelMermaidBackend extends MermaidRenderBackend {
  _MethodChannelMermaidBackend(this._channel);

  final MethodChannel _channel;
  bool _unavailable = false;
  String? _unavailableReason;

  @override
  Future<String?> checkStatus() async {
    if (_unavailable) return _unavailableReason;
    try {
      final status = await _channel.invokeMethod<String>('checkStatus');
      if (status != null && status.isNotEmpty) return status;
    } on MissingPluginException {
      return null;
    } catch (_) {}
    return null;
  }

  @override
  Future<MermaidBackendOutput> render({
    required String id,
    required String source,
    required bool dark,
    required String hostDir,
  }) async {
    if (_unavailable) {
      return MermaidBackendOutput(error: _unavailableReason ?? '当前平台 WebView 不可用');
    }
    try {
      final res = await _channel
          .invokeMapMethod<String, dynamic>('render', {
            'id': id,
            'source': source,
            'dark': dark,
            'hostDir': hostDir,
          })
          .timeout(const Duration(seconds: 15));
      if (res == null) {
        return const MermaidBackendOutput(error: 'Mermaid 未返回图像数据');
      }
      if (res['error'] != null) {
        return MermaidBackendOutput(error: res['error'].toString());
      }
      final png = res['png'] as String?;
      if (png != null && png.isNotEmpty) {
        return MermaidBackendOutput(pngBase64: png);
      }
      final svg = res['svg'] as String?;
      if (svg != null && svg.isNotEmpty) {
        return MermaidBackendOutput(svgText: svg);
      }
      return const MermaidBackendOutput(error: 'Mermaid 未返回图像数据');
    } on MissingPluginException catch (e) {
      Log.warn('Native Mermaid bridge unavailable: $e');
      _unavailable = true;
      _unavailableReason = '当前运行环境不支持离线 Mermaid 渲染，已降级为源码显示';
      return MermaidBackendOutput(error: _unavailableReason);
    } on TimeoutException {
      return const MermaidBackendOutput(error: 'Mermaid 渲染超时（15 秒）');
    } on PlatformException catch (e) {
      return MermaidBackendOutput(error: e.message ?? 'Mermaid 渲染异常（${e.code}）');
    }
  }

  @override
  Future<void> dispose() async {
    try {
      await _channel.invokeMethod<void>('dispose');
    } catch (_) {}
  }
}

class _UnsupportedMermaidBackend extends MermaidRenderBackend {
  const _UnsupportedMermaidBackend();

  @override
  bool get isSupported => false;

  @override
  Future<String?> checkStatus() async => null;

  @override
  Future<MermaidBackendOutput> render({
    required String id,
    required String source,
    required bool dark,
    required String hostDir,
  }) async =>
      const MermaidBackendOutput(error: '当前平台暂不支持离线 Mermaid 渲染，已降级显示源码');

  @override
  Future<void> dispose() async {}
}
