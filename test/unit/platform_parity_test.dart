import 'dart:convert';
import 'dart:io';

import 'package:flstudy/core/platform_shell.dart';
import 'package:flstudy/features/reader/mermaid/mermaid_renderer.dart';
import 'package:flstudy/features/search/models.dart';
import 'package:flstudy/features/search/rg/rg_service.dart';
import 'package:flstudy/features/library/scanner.dart';
import 'package:flstudy/features/window/ui_state.dart';
import 'package:flstudy/features/window/window_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _FakeMermaidBackend extends MermaidRenderBackend {
  _FakeMermaidBackend(this.handler);

  final Future<MermaidBackendOutput> Function({
    required String id,
    required String source,
    required bool dark,
    required String hostDir,
  }) handler;

  int callCount = 0;

  @override
  Future<String?> checkStatus() async => 'FakeEngine 1.0';

  @override
  Future<MermaidBackendOutput> render({
    required String id,
    required String source,
    required bool dark,
    required String hostDir,
  }) {
    callCount++;
    return handler(id: id, source: source, dark: dark, hostDir: hostDir);
  }

  @override
  Future<void> dispose() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('platform_shell', () {
    test('builds open directory/file commands consistently across desktop platforms', () {
      final winDir = buildOpenInFileManagerCommand('C:/docs/lib', os: 'windows', isDirectory: true)!;
      expect(winDir.executable, 'explorer.exe');
      expect(winDir.arguments, ['C:\\docs\\lib']);

      final winFile = buildOpenInFileManagerCommand('C:/docs/a.md', os: 'windows', isDirectory: false)!;
      expect(winFile.executable, 'cmd.exe');
      expect(winFile.arguments, ['/c', 'start', '', 'C:\\docs\\a.md']);

      final mac = buildOpenInFileManagerCommand('/Users/me/docs', os: 'macos', isDirectory: true)!;
      expect(mac.executable, '/usr/bin/open');
      expect(mac.arguments, ['/Users/me/docs']);

      final linux = buildOpenInFileManagerCommand('/home/me/docs', os: 'linux', isDirectory: true)!;
      expect(linux.executable, 'xdg-open');
      expect(linux.arguments, ['/home/me/docs']);

      expect(buildOpenInFileManagerCommand('/data/docs', os: 'android', isDirectory: true), isNull);
    });

    test('builds reveal-in-file-manager commands across Windows, macOS, and Linux', () {
      final win = buildRevealFileCommand('C:/docs/a.md', os: 'windows')!;
      expect(win.executable, 'explorer.exe');
      expect(win.arguments, ['/select,C:\\docs\\a.md']);

      final mac = buildRevealFileCommand('/Users/me/docs/a.md', os: 'macos')!;
      expect(mac.executable, '/usr/bin/open');
      expect(mac.arguments, ['-R', '/Users/me/docs/a.md']);

      final linux = buildRevealFileCommand('/home/me/docs/a.md', os: 'linux')!;
      expect(linux.executable, 'xdg-open');
      expect(linux.arguments, ['/home/me/docs']);

      expect(buildRevealFileCommand('/data/a.md', os: 'android'), isNull);
    });
  });

  group('MermaidRenderer pluggable backend', () {
    test('caches rendered PNG on disk and reuses it without re-invoking backend', () async {
      final tmp = Directory.systemTemp.createTempSync('flstudy_mmd_test_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      // Minimal valid 1x1 PNG bytes
      const pngBytes = <int>[
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
      ];
      final fake = _FakeMermaidBackend(({
        required String id,
        required String source,
        required bool dark,
        required String hostDir,
      }) async {
        return MermaidBackendOutput(pngBase64: base64Encode(pngBytes));
      });

      final renderer = MermaidRenderer.forTest(backend: fake, cacheDir: tmp.path);
      final first = await renderer.render('flowchart TD\nA --> B', dark: false);
      expect(first.ok, isTrue);
      expect(first.pngFile, isNotNull);
      expect(first.pngFile!.existsSync(), isTrue);
      expect(fake.callCount, 1);

      final syncHit = renderer.cachedPngSync('flowchart TD\nA --> B', dark: false);
      expect(syncHit?.path, first.pngFile!.path);

      final second = await renderer.render('flowchart TD\nA --> B', dark: false);
      expect(second.pngFile?.path, first.pngFile!.path);
      expect(fake.callCount, 1);

      // Different theme triggers a separate render
      final darkRes = await renderer.render('flowchart TD\nA --> B', dark: true);
      expect(darkRes.ok, isTrue);
      expect(fake.callCount, 2);
    });

    test('supports SVG fallback output and caches it in memory', () async {
      final tmp = Directory.systemTemp.createTempSync('flstudy_mmd_svg_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final fake = _FakeMermaidBackend(({
        required String id,
        required String source,
        required bool dark,
        required String hostDir,
      }) async {
        return const MermaidBackendOutput(svgText: '<svg xmlns="http://www.w3.org/2000/svg"></svg>');
      });

      final renderer = MermaidRenderer.forTest(backend: fake, cacheDir: tmp.path);
      final first = await renderer.render('sequenceDiagram\nA->>B: hi', dark: true);
      expect(first.ok, isTrue);
      expect(first.svgText, contains('<svg'));
      expect(fake.callCount, 1);

      expect(renderer.cachedSvgSync('sequenceDiagram\nA->>B: hi', dark: true), first.svgText);
      final second = await renderer.render('sequenceDiagram\nA->>B: hi', dark: true);
      expect(second.svgText, first.svgText);
      expect(fake.callCount, 1);
    });
  });

  group('WindowService native macOS channel', () {
    test('forwards topmost, opacity, bounds reset, fullscreen, and persists native events', () async {
      final tmp = Directory.systemTemp.createTempSync('flstudy_win_test_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final uiFile = p.join(tmp.path, 'ui_state.json');
      final uiState = UiState.load(uiFile);
      addTearDown(uiState.dispose);

      const channel = MethodChannel('dev.flstudy/window_test');
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (call) async {
          calls.add(call);
          if (call.method == 'init') {
            return {'fullScreen': false, 'maximized': false};
          }
          if (call.method == 'resetBounds') {
            return {'x': 120.0, 'y': 80.0, 'w': 1080.0, 'h': 760.0, 'maximized': false};
          }
          return null;
        },
      );
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      });

      final ws = WindowService(uiState, useNativeChannel: true, channel: channel);
      expect(ws.supportsTray, isFalse);
      expect(ws.supportsLaunchAtStartup, isFalse);

      ws.init();
      ws.setAlwaysOnTop(true);
      ws.setOpacity(0.15); // should clamp to 0.3
      ws.resetBounds();
      ws.toggleFullScreen();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(calls.map((c) => c.method), containsAll(['init', 'setAlwaysOnTop', 'setOpacity', 'resetBounds', 'toggleFullScreen']));
      final opacityCall = calls.firstWhere((c) => c.method == 'setOpacity');
      expect((opacityCall.arguments as Map)['value'], closeTo(0.3, 1e-9));
      expect(uiState.windowBounds?['w'], 1080.0);

      // Simulate native macOS window fullscreen event
      final codec = const StandardMethodCodec();
      final bytes = codec.encodeMethodCall(const MethodCall('fullScreenChanged', {'fullScreen': true}));
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        bytes,
        (_) {},
      );
      expect(ws.isFullScreen, isTrue);

      ws.exitFullScreen();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(calls.any((c) => c.method == 'exitFullScreen'), isTrue);
    });
  });

  group('RgService cross-platform fallback policy', () {
    test('reports clear error when explicit invalid custom rgPath is configured', () async {
      final root = Directory.systemTemp.createTempSync('flstudy_rg_policy_');
      addTearDown(() => root.deleteSync(recursive: true));
      final dir = Directory(p.join(root.path, 'sample'))..createSync();
      File(p.join(dir.path, 'doc.md')).writeAsStringSync('# Hello\nFlstudy parity test\n');

      final lib = LibraryScanner.loadLibrary(dir.path, root.path)!;
      final badCustom = RgService(configuredPath: p.join(root.path, 'nonexistent-rg-binary'));
      final res = await badCustom.search(
        query: 'Flstudy',
        libraries: [lib],
        scope: SearchScope.allLibraries,
        currentLang: 'zh',
      );
      expect(res.error, isNotNull);
    });
  });
}
