import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flstudy/app/providers.dart';
import 'package:flstudy/core/app_info.dart';
import 'package:flstudy/features/settings/settings_controller.dart';
import 'package:flstudy/features/settings/settings_store.dart';
import 'package:flstudy/features/update/update_controller.dart';
import 'package:flstudy/features/update/update_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;

void main() {
  group('SemanticVersion', () {
    test('parses and compares release and prerelease versions', () {
      expect(SemanticVersion.tryParse('v0.1.3'), const SemanticVersion(0, 1, 3));
      expect(SemanticVersion.tryParse('0.1.4+2'), const SemanticVersion(0, 1, 4));
      expect(
        SemanticVersion.tryParse('Flstudy Latest (v0.2.0)'),
        const SemanticVersion(0, 2, 0),
      );
      expect(
        SemanticVersion.tryParse('0.1.4')! > SemanticVersion.tryParse('0.1.3')!,
        isTrue,
      );
      expect(
        SemanticVersion.tryParse('0.1.4')! > SemanticVersion.tryParse('0.1.4-rc.1')!,
        isTrue,
      );
    });
  });

  group('UpdateService parsing & platform asset matching', () {
    final sampleRelease = <String, dynamic>{
      'tag_name': 'v0.2.0',
      'name': 'Flstudy v0.2.0',
      'body': '- 支持自动检测更新\n- 缩减三端包体积',
      'html_url': 'https://github.com/xiefuzhu/Flstudy/releases/tag/v0.2.0',
      'prerelease': false,
      'draft': false,
      'published_at': '2026-12-09T14:00:00Z',
      'assets': [
        {
          'name': 'SHA256SUMS.txt',
          'browser_download_url': 'https://example.com/SHA256SUMS.txt',
          'size': 256,
        },
        {
          'name': 'Flstudy-0.2.0-windows-x64-setup.exe.sha256',
          'browser_download_url': 'https://example.com/win.sha256',
          'size': 98,
        },
        {
          'name': 'Flstudy-0.2.0-windows-x64-setup.exe',
          'browser_download_url': 'https://example.com/Flstudy-0.2.0-windows-x64-setup.exe',
          'size': 16777216,
        },
        {
          'name': 'Flstudy-0.2.0-macos-arm64.dmg',
          'browser_download_url': 'https://example.com/Flstudy-0.2.0-macos-arm64.dmg',
          'size': 22000000,
        },
        {
          'name': 'Flstudy-0.2.0-android-arm64-v8a.apk',
          'browser_download_url': 'https://example.com/Flstudy-0.2.0-android-arm64-v8a.apk',
          'size': 12935713,
        },
      ],
    };

    test('matches exact installer per platform and ignores checksum files', () {
      final win = UpdateService.parseReleaseJson(sampleRelease, platform: TargetPlatform.windows);
      final mac = UpdateService.parseReleaseJson(sampleRelease, platform: TargetPlatform.macOS);
      final android = UpdateService.parseReleaseJson(sampleRelease, platform: TargetPlatform.android);

      expect(win?.platformAsset?.name, 'Flstudy-0.2.0-windows-x64-setup.exe');
      expect(mac?.platformAsset?.name, 'Flstudy-0.2.0-macos-arm64.dmg');
      expect(android?.platformAsset?.name, 'Flstudy-0.2.0-android-arm64-v8a.apk');
      expect(win?.sha256SumsUrl, 'https://example.com/SHA256SUMS.txt');
      expect(SemanticVersion.tryParse(AppInfo.version), isNotNull);
      expect(win?.isNewerThan('0.1.13'), isTrue);
      expect(win?.isNewerThan('0.2.0'), isFalse);
    });

    test('downloads installer and verifies SHA256SUMS.txt integrity', () async {
      final payload = utf8.encode('fake-windows-installer-binary-payload');
      final expectedHash = sha256.convert(payload).toString();
      final tempDir = await Directory.systemTemp.createTemp('flstudy_update_test_');
      addTearDown(() => tempDir.delete(recursive: true));

      final mockClient = MockClient((req) async {
        if (req.url.toString().endsWith('SHA256SUMS.txt')) {
          return http.Response(
            '$expectedHash  Flstudy-0.2.0-windows-x64-setup.exe\n',
            200,
          );
        }
        return http.Response.bytes(payload, 200);
      });

      final service = UpdateService(client: mockClient);
      final release = UpdateService.parseReleaseJson(sampleRelease, platform: TargetPlatform.windows)!;
      var reported = 0;
      final file = await service.downloadInstaller(
        release,
        targetDir: tempDir,
        onProgress: (received, _) => reported = received,
      );

      expect(await file.exists(), isTrue);
      expect(p.basename(file.path), 'Flstudy-0.2.0-windows-x64-setup.exe');
      expect(reported, payload.length);
      expect(await service.verifyDownloadedInstaller(release, file), isTrue);
      await file.writeAsString('changed after download');
      expect(await service.verifyDownloadedInstaller(release, file), isFalse);
    });

    test('missing, unreachable, malformed or ambiguous checksums stop before download', () async {
      final dir = await Directory.systemTemp.createTemp('flstudy_update_sums_');
      addTearDown(() => dir.delete(recursive: true));
      final release = UpdateService.parseReleaseJson(sampleRelease, platform: TargetPlatform.windows)!;
      final missing = UpdateService.parseReleaseJson({
        ...sampleRelease,
        'assets': (sampleRelease['assets'] as List).skip(1).toList(),
      }, platform: TargetPlatform.windows)!;
      final digest = sha256.convert([1]).toString();
      final entry = '$digest  ${release.platformAsset!.name}';
      var installerRequests = 0;
      for (final response in [
        null,
        http.Response(entry, 404),
        http.Response('<html>error</html>', 200),
        http.Response('$digest  other.exe', 200),
        http.Response('bad-line\n$entry', 200),
        http.Response('$entry\n$entry', 200),
        http.Response('$digest  other/${release.platformAsset!.name}', 200),
        http.Response.bytes([0xff], 200),
      ]) {
        final service = UpdateService(client: MockClient((req) async {
          if (!req.url.path.endsWith('SHA256SUMS.txt')) installerRequests++;
          if (response == null) throw const SocketException('offline');
          return response;
        }));
        await expectLater(
          service.downloadInstaller(release, targetDir: dir),
          throwsA(isA<UpdateException>()),
        );
        await expectLater(
          service.downloadInstaller(missing, targetDir: dir),
          throwsA(isA<UpdateException>()),
        );
      }
      expect(installerRequests, 0);
      expect(await dir.list().isEmpty, isTrue);
    });

    test('deletes corrupted installer when SHA-256 mismatches', () async {
      final payload = utf8.encode('tampered-binary');
      final tempDir = await Directory.systemTemp.createTemp('flstudy_update_bad_');
      addTearDown(() => tempDir.delete(recursive: true));

      final mockClient = MockClient((req) async {
        if (req.url.toString().endsWith('SHA256SUMS.txt')) {
          return http.Response(
            '0000000000000000000000000000000000000000000000000000000000000000  Flstudy-0.2.0-windows-x64-setup.exe\n',
            200,
          );
        }
        return http.Response.bytes(payload, 200);
      });

      final service = UpdateService(client: mockClient);
      final release = UpdateService.parseReleaseJson(sampleRelease, platform: TargetPlatform.windows)!;

      await expectLater(
        () => service.downloadInstaller(release, targetDir: tempDir),
        throwsA(isA<UpdateException>()),
      );
      expect(await tempDir.list().isEmpty, isTrue);
    });

    test('cleanupStaleInstallers removes installed/older installers and .part leftovers', () async {
      final tempDir = await Directory.systemTemp.createTemp('flstudy_update_clean_');
      addTearDown(() => tempDir.delete(recursive: true));

      final oldExe = await File(p.join(tempDir.path, 'Flstudy-0.1.7-windows-x64-setup.exe')).writeAsString('old');
      final curExe = await File(p.join(tempDir.path, 'Flstudy-0.1.9-windows-x64-setup.exe')).writeAsString('cur');
      final newerExe = await File(p.join(tempDir.path, 'Flstudy-0.2.0-windows-x64-setup.exe')).writeAsString('new');
      final partFile = await File(p.join(tempDir.path, 'Flstudy-0.2.0-windows-x64-setup.exe.part')).writeAsString('part');
      final unrelated = await File(p.join(tempDir.path, 'notes.txt')).writeAsString('keep');

      // 启动清理（当前版本 0.1.9）：删除 <= 0.1.9 与 .part，保留更高版本 0.2.0 和无关文件
      final removedStartup = await UpdateService.cleanupStaleInstallers(
        targetDir: tempDir,
        currentVersion: '0.1.9',
      );
      expect(removedStartup, 3);
      expect(await oldExe.exists(), isFalse);
      expect(await curExe.exists(), isFalse);
      expect(await partFile.exists(), isFalse);
      expect(await newerExe.exists(), isTrue);
      expect(await unrelated.exists(), isTrue);

      // 下载新版本 0.2.1 前清理：清理其余旧版本安装包（包括 0.2.0）
      final removedPreDownload = await UpdateService.cleanupStaleInstallers(
        targetDir: tempDir,
        currentVersion: '0.1.9',
        keepFileName: 'Flstudy-0.2.1-windows-x64-setup.exe',
      );
      expect(removedPreDownload, 1);
      expect(await newerExe.exists(), isFalse);
      expect(await unrelated.exists(), isTrue);
    });
  });

  group('UpdateController state flow', () {
    test('checks update, respects ignore & 24h startup cooldown', () async {
      final tempDir = await Directory.systemTemp.createTemp('flstudy_update_ctl_');
      addTearDown(() => tempDir.delete(recursive: true));

      var fetchCount = 0;
      final mockClient = MockClient((req) async {
        fetchCount++;
        return http.Response(
          jsonEncode({
            'tag_name': 'v0.9.0',
            'name': 'Flstudy v0.9.0',
            'body': '新增功能',
            'html_url': 'https://github.com/xiefuzhu/Flstudy/releases/tag/v0.9.0',
            'prerelease': false,
            'draft': false,
            'published_at': '2026-12-09T14:00:00Z',
            'assets': [
              {
                'name': 'Flstudy-0.9.0-windows-x64-setup.exe',
                'browser_download_url': 'https://example.com/Flstudy-0.9.0-windows-x64-setup.exe',
                'size': 16000000,
              },
            ],
          }),
          200,
          headers: const {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final now = DateTime.utc(2026, 12, 9, 14, 30);
      final store = SettingsStore(p.join(tempDir.path, 'settings.json'));
      addTearDown(store.dispose);

      final container = ProviderContainer(
        overrides: [
          settingsStoreProvider.overrideWithValue(store),
          learningClockProvider.overrideWithValue(() => now),
          updateServiceProvider.overrideWithValue(UpdateService(client: mockClient)),
        ],
      );
      addTearDown(container.dispose);

      // 首次启动静默检查应发现新版本并展示横幅
      await container
          .read(updateControllerProvider.notifier)
          .checkOnStartup(platform: TargetPlatform.windows);
      expect(fetchCount, 1);
      final s1 = container.read(updateControllerProvider);
      expect(s1.status, UpdateStatus.available);
      expect(s1.showBanner, isTrue);
      expect(s1.release?.version, '0.9.0');
      expect(await container.read(updateControllerProvider.notifier).launchDownloadedInstaller(), isFalse);
      expect(await container.read(updateControllerProvider.notifier).openDownloadInBrowser(), isFalse);
      expect(container.read(updateControllerProvider).error, contains('SHA-256'));
      expect(container.read(updateControllerProvider).downloadedFilePath, isNull);

      // 忽略该版本后隐藏横幅并持久化 ignoredVersion
      container.read(updateControllerProvider.notifier).ignoreCurrentRelease();
      expect(container.read(updateControllerProvider).showBanner, isFalse);
      expect(container.read(settingsProvider).ignoredUpdateVersion, '0.9.0');

      // 在 24 小时冷却期内重建容器再次启动检查，不应发网络请求
      final container2 = ProviderContainer(
        overrides: [
          settingsStoreProvider.overrideWithValue(store),
          learningClockProvider.overrideWithValue(() => now.add(const Duration(hours: 2))),
          updateServiceProvider.overrideWithValue(UpdateService(client: mockClient)),
        ],
      );
      addTearDown(container2.dispose);
      await container2
          .read(updateControllerProvider.notifier)
          .checkOnStartup(platform: TargetPlatform.windows);
      expect(fetchCount, 1);

      // 超过 24 小时后静默检查会请求，但因已忽略该版本仍不弹出横幅
      final container3 = ProviderContainer(
        overrides: [
          settingsStoreProvider.overrideWithValue(store),
          learningClockProvider.overrideWithValue(() => now.add(const Duration(hours: 25))),
          updateServiceProvider.overrideWithValue(UpdateService(client: mockClient)),
        ],
      );
      addTearDown(container3.dispose);
      await container3
          .read(updateControllerProvider.notifier)
          .checkOnStartup(platform: TargetPlatform.windows);
      expect(fetchCount, 2);
      expect(container3.read(updateControllerProvider).hasUpdate, isTrue);
      expect(container3.read(updateControllerProvider).showBanner, isFalse);
    });
  });
}
