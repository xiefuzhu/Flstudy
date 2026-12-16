import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../../core/app_info.dart';

/// 语义化版本号（支持 `v0.1.3`、`0.1.3+1`、`0.1.4-rc.1` 等格式）。
@immutable
class SemanticVersion implements Comparable<SemanticVersion> {
  const SemanticVersion(
    this.major,
    this.minor,
    this.patch, {
    this.preRelease = '',
  });

  final int major;
  final int minor;
  final int patch;
  final String preRelease;

  static final RegExp _pattern = RegExp(
    r'v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?',
  );

  /// 从版本号、Tag 或 Release 标题中提取语义化版本；无法解析时返回 null。
  static SemanticVersion? tryParse(String raw) {
    final m = _pattern.firstMatch(raw.trim());
    if (m == null) return null;
    return SemanticVersion(
      int.parse(m.group(1)!),
      int.parse(m.group(2)!),
      int.parse(m.group(3)!),
      preRelease: m.group(4) ?? '',
    );
  }

  String get normalized => preRelease.isEmpty
      ? '$major.$minor.$patch'
      : '$major.$minor.$patch-$preRelease';

  @override
  int compareTo(SemanticVersion other) {
    final c1 = major.compareTo(other.major);
    if (c1 != 0) return c1;
    final c2 = minor.compareTo(other.minor);
    if (c2 != 0) return c2;
    final c3 = patch.compareTo(other.patch);
    if (c3 != 0) return c3;
    // 正式版高于同号预发布版
    if (preRelease.isEmpty && other.preRelease.isNotEmpty) return 1;
    if (preRelease.isNotEmpty && other.preRelease.isEmpty) return -1;
    return preRelease.compareTo(other.preRelease);
  }

  bool operator >(SemanticVersion other) => compareTo(other) > 0;
  bool operator >=(SemanticVersion other) => compareTo(other) >= 0;

  @override
  bool operator ==(Object other) =>
      other is SemanticVersion &&
      major == other.major &&
      minor == other.minor &&
      patch == other.patch &&
      preRelease == other.preRelease;

  @override
  int get hashCode => Object.hash(major, minor, patch, preRelease);

  @override
  String toString() => normalized;
}

/// Release 附带的单个安装包资产。
@immutable
class UpdateAsset {
  const UpdateAsset({
    required this.name,
    required this.downloadUrl,
    required this.size,
  });

  final String name;
  final String downloadUrl;
  final int size;

  String get formattedSize {
    if (size <= 0) return '未知大小';
    if (size >= 1024 * 1024) {
      return '${(size / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (size >= 1024) {
      return '${(size / 1024).toStringAsFixed(0)} KB';
    }
    return '$size B';
  }
}

/// 从 GitHub Releases 解析出的新版本信息。
@immutable
class ReleaseInfo {
  const ReleaseInfo({
    required this.tagName,
    required this.version,
    required this.title,
    required this.notes,
    required this.htmlUrl,
    required this.prerelease,
    this.publishedAt,
    this.platformAsset,
    this.sha256SumsUrl,
  });

  final String tagName;
  final String version;
  final String title;
  final String notes;
  final String htmlUrl;
  final bool prerelease;
  final DateTime? publishedAt;
  final UpdateAsset? platformAsset;
  final String? sha256SumsUrl;

  /// 用于「忽略此版本」的稳定标识（滚动预发布携带发布时间以区分后续构建）。
  String get ignoreKey {
    if (prerelease && tagName == 'latest-main' && publishedAt != null) {
      return '$tagName@${publishedAt!.toUtc().toIso8601String()}';
    }
    return version;
  }

  /// 判断该 Release 是否比 [currentVersion] 更新。
  bool isNewerThan(String currentVersion) {
    final cur = SemanticVersion.tryParse(currentVersion);
    final next = SemanticVersion.tryParse(version);
    if (cur == null || next == null) {
      return version.trim() != currentVersion.trim();
    }
    final cmp = next.compareTo(cur);
    if (cmp > 0) return true;
    // 开启预发布渠道时，若同版本存在滚动 latest-main 构建也提示可尝鲜
    if (cmp == 0 && prerelease && tagName == 'latest-main') {
      return true;
    }
    return false;
  }
}

/// 更新检查与下载校验异常（带可读中文提示）。
class UpdateException implements Exception {
  const UpdateException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// GitHub Releases 自动更新服务（不引入第三方重型依赖，基于 `package:http` + `package:crypto`）。
class UpdateService {
  UpdateService({
    http.Client? client,
    Uri? latestApiUri,
    Uri? releasesListUri,
    this.timeout = const Duration(seconds: 12),
  })  : _client = client ?? http.Client(),
        _ownsClient = client == null,
        _latestApiUri = latestApiUri ?? AppInfo.latestReleaseApiUri,
        _releasesListUri = releasesListUri ?? AppInfo.releasesListApiUri;

  final http.Client _client;
  final bool _ownsClient;
  final Uri _latestApiUri;
  final Uri _releasesListUri;
  final Duration timeout;
  ({ReleaseInfo release, String path, String digest})? _verified;

  static const Map<String, String> _apiHeaders = {
    'Accept': 'application/vnd.github+json',
    'User-Agent': '${AppInfo.name}/${AppInfo.version}',
    'X-GitHub-Api-Version': '2022-11-28',
  };

  void dispose() {
    if (_ownsClient) {
      _client.close();
    }
  }

  /// 查询最新可用 Release；仓库尚未发布任何版本时返回 null。
  Future<ReleaseInfo?> fetchLatestRelease({
    required TargetPlatform platform,
    bool includePrerelease = false,
  }) async {
    final uri = includePrerelease ? _releasesListUri : _latestApiUri;
    http.Response resp;
    try {
      resp = await _client.get(uri, headers: _apiHeaders).timeout(timeout);
    } on TimeoutException {
      throw const UpdateException('连接 GitHub 超时，请检查网络或代理设置后重试。');
    } on SocketException {
      throw const UpdateException('无法连接到 GitHub，请检查网络连接。');
    } catch (e) {
      throw UpdateException('检查更新失败：$e');
    }

    if (resp.statusCode == 404) {
      return null;
    }
    if (resp.statusCode == 403 && resp.headers['x-ratelimit-remaining'] == '0') {
      throw const UpdateException('GitHub API 请求频率受限，请稍后再试或直接前往发布页查看。');
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw UpdateException('GitHub 返回异常状态码（HTTP ${resp.statusCode}）。');
    }

    final decoded = jsonDecode(resp.body);
    if (!includePrerelease) {
      if (decoded is! Map<String, dynamic>) return null;
      if (decoded['draft'] == true) return null;
      return parseReleaseJson(decoded, platform: platform);
    }

    if (decoded is! List) return null;
    final candidates = <ReleaseInfo>[];
    for (final item in decoded) {
      if (item is! Map<String, dynamic>) continue;
      if (item['draft'] == true) continue;
      final parsed = parseReleaseJson(item, platform: platform);
      if (parsed != null) candidates.add(parsed);
    }
    if (candidates.isEmpty) return null;

    candidates.sort((a, b) {
      final va = SemanticVersion.tryParse(a.version);
      final vb = SemanticVersion.tryParse(b.version);
      if (va != null && vb != null) {
        final cmp = vb.compareTo(va);
        if (cmp != 0) return cmp;
      }
      final ta = a.publishedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      final tb = b.publishedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      return tb.compareTo(ta);
    });
    return candidates.first;
  }

  /// 将单个 GitHub Release JSON 解析为 [ReleaseInfo]。
  static ReleaseInfo? parseReleaseJson(
    Map<String, dynamic> json, {
    required TargetPlatform platform,
  }) {
    final tagName = (json['tag_name'] as String? ?? '').trim();
    final title = (json['name'] as String? ?? '').trim();
    final htmlUrl = (json['html_url'] as String? ?? AppInfo.releasesPageUrl).trim();
    if (tagName.isEmpty) return null;

    final semver = SemanticVersion.tryParse(tagName) ?? SemanticVersion.tryParse(title);
    final version = semver?.normalized ?? tagName.replaceFirst(RegExp(r'^v'), '');
    final prerelease = json['prerelease'] == true;
    final publishedAt = DateTime.tryParse(json['published_at'] as String? ?? '');
    final notes = (json['body'] as String? ?? '').trim();

    final rawAssets = (json['assets'] as List?) ?? const [];
    final assets = <UpdateAsset>[];
    String? sha256SumsUrl;
    for (final item in rawAssets) {
      if (item is! Map<String, dynamic>) continue;
      final name = (item['name'] as String? ?? '').trim();
      final url = (item['browser_download_url'] as String? ?? '').trim();
      final size = (item['size'] as num?)?.toInt() ?? 0;
      if (name.isEmpty || url.isEmpty) continue;
      if (name.toUpperCase() == 'SHA256SUMS.TXT') {
        sha256SumsUrl = url;
      }
      assets.add(UpdateAsset(name: name, downloadUrl: url, size: size));
    }

    return ReleaseInfo(
      tagName: tagName,
      version: version,
      title: title.isEmpty ? 'Flstudy $tagName' : title,
      notes: notes,
      htmlUrl: htmlUrl,
      prerelease: prerelease,
      publishedAt: publishedAt,
      platformAsset: matchPlatformAsset(assets, platform),
      sha256SumsUrl: sha256SumsUrl,
    );
  }

  /// 按当前运行平台精准匹配精简安装包资产。
  static UpdateAsset? matchPlatformAsset(
    List<UpdateAsset> assets,
    TargetPlatform platform,
  ) {
    bool isChecksum(String name) =>
        name.toLowerCase().endsWith('.sha256') || name.toUpperCase() == 'SHA256SUMS.TXT';

    final filtered = assets.where((a) => !isChecksum(a.name)).toList();
    if (filtered.isEmpty) return null;

    UpdateAsset? firstWhereOrNull(bool Function(UpdateAsset a) test) {
      for (final a in filtered) {
        if (test(a)) return a;
      }
      return null;
    }

    switch (platform) {
      case TargetPlatform.windows:
        return firstWhereOrNull(
              (a) => a.name.toLowerCase().contains('windows-x64') && a.name.toLowerCase().endsWith('.exe'),
            ) ??
            firstWhereOrNull((a) => a.name.toLowerCase().endsWith('.exe'));
      case TargetPlatform.macOS:
        return firstWhereOrNull(
              (a) => a.name.toLowerCase().contains('macos-arm64') && a.name.toLowerCase().endsWith('.dmg'),
            ) ??
            firstWhereOrNull((a) => a.name.toLowerCase().endsWith('.dmg'));
      case TargetPlatform.android:
        return firstWhereOrNull(
              (a) => a.name.toLowerCase().contains('arm64-v8a') && a.name.toLowerCase().endsWith('.apk'),
            ) ??
            firstWhereOrNull((a) => a.name.toLowerCase().endsWith('.apk'));
      default:
        return null;
    }
  }

  /// 清单必须格式正确，且安装包文件名只能精确匹配一条记录。
  static String? parseExpectedSha256(String sumsText, String assetName) {
    final pattern = RegExp(r'^([0-9a-fA-F]{64})[ \t]+\*?([^/\\]+)$');
    String? expected;
    for (final rawLine in const LineSplitter().convert(sumsText)) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      final match = pattern.firstMatch(line);
      if (match == null) return null;
      if (match.group(2) == assetName) {
        if (expected != null) return null;
        expected = match.group(1)!.toLowerCase();
      }
    }
    return expected;
  }

  Future<String> expectedSha256(ReleaseInfo release) async {
    final asset = release.platformAsset;
    if (asset == null || asset.name.isEmpty || RegExp(r'[/\\:]').hasMatch(asset.name)) {
      throw const UpdateException('当前版本未提供有效的本平台安装包。');
    }
    final uri = Uri.tryParse(release.sha256SumsUrl ?? '');
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
      throw const UpdateException('此版本缺少有效的 SHA-256 校验清单，无法自动更新。');
    }
    try {
      final response = await _client
          .get(uri, headers: const {'User-Agent': '${AppInfo.name}/${AppInfo.version}'})
          .timeout(timeout);
      if (response.statusCode != 200) {
        throw UpdateException('获取 SHA-256 校验清单失败（HTTP ${response.statusCode}）。');
      }
      final expected = parseExpectedSha256(utf8.decode(response.bodyBytes), asset.name);
      if (expected == null) {
        throw const UpdateException('SHA-256 校验清单无效或未唯一列出本平台安装包。');
      }
      return expected;
    } on UpdateException {
      rethrow;
    } catch (_) {
      throw const UpdateException('无法读取 SHA-256 校验清单，请检查网络后重试。');
    }
  }

  /// 启动前重新读取文件，防止已校验的临时文件被替换或误用其他版本。
  Future<bool> verifyDownloadedInstaller(ReleaseInfo release, File file) async {
    final verified = _verified;
    if (verified == null || verified.release != release || verified.path != file.path) {
      return false;
    }
    try {
      final digest = await sha256.bind(file.openRead()).first;
      return _verified == verified && digest.toString() == verified.digest;
    } on FileSystemException {
      return false;
    }
  }

  /// 流式下载到临时文件，校验通过后再发布安装包。
  Future<File> downloadInstaller(
    ReleaseInfo release, {
    required Directory targetDir,
    void Function(int received, int total)? onProgress,
  }) async {
    _verified = null;
    final expected = await expectedSha256(release);
    final asset = release.platformAsset!;
    await targetDir.create(recursive: true);
    final finalFile = File(p.join(targetDir.path, asset.name));
    final partFile = File('${finalFile.path}.part');
    final req = http.Request('GET', Uri.parse(asset.downloadUrl))
      ..headers['User-Agent'] = '${AppInfo.name}/${AppInfo.version}';

    try {
      final resp = await _client.send(req).timeout(const Duration(seconds: 25));
      if (resp.statusCode != 200) {
        await resp.stream.listen(null).cancel();
        throw UpdateException('安装包下载失败（HTTP ${resp.statusCode}）。');
      }
      final total = resp.contentLength ?? asset.size;
      var received = 0;
      final sink = partFile.openWrite();
      try {
        await sink.addStream(
          resp.stream.timeout(const Duration(seconds: 30)).map((chunk) {
            received += chunk.length;
            onProgress?.call(received, total);
            return chunk;
          }),
        );
      } finally {
        await sink.close();
      }
      final digest = await sha256.bind(partFile.openRead()).first;
      if (received == 0 || digest.toString() != expected) {
        throw const UpdateException('安装包 SHA-256 校验失败，请重新下载。');
      }
      final file = await partFile.rename(finalFile.path);
      _verified = (release: release, path: file.path, digest: expected);
      return file;
    } on UpdateException {
      rethrow;
    } on TimeoutException {
      throw const UpdateException('下载安装包超时，请检查网络后重试。');
    } catch (e) {
      throw UpdateException('下载安装包失败：$e');
    } finally {
      if (await partFile.exists()) await partFile.delete();
    }
  }

  /// 清理更新缓存目录中的过期安装包与未完成 `.part` 残留，返回已删除文件数量。
  ///
  /// - 应用启动清理（未传 [keepFileName]）：删除版本号 `<= currentVersion` 的历史安装包与 `.part` 文件，
  ///   保留尚未安装的更高版本安装包。
  /// - 下载前清理（传入 [keepFileName]）：仅保留目标文件名（避免旧版本持续堆积），删除其余旧安装包与 `.part` 文件。
  static Future<int> cleanupStaleInstallers({
    required Directory targetDir,
    required String currentVersion,
    String? keepFileName,
  }) async {
    if (!await targetDir.exists()) return 0;
    final current = SemanticVersion.tryParse(currentVersion);
    var removed = 0;
    await for (final entity in targetDir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      if (keepFileName != null && name == keepFileName) continue;
      final lower = name.toLowerCase();
      final isPart = lower.endsWith('.part');
      final isInstaller = lower.startsWith('flstudy-') &&
          (lower.endsWith('.exe') || lower.endsWith('.dmg') || lower.endsWith('.apk'));
      if (!isPart && !isInstaller) continue;

      var shouldDelete = isPart || keepFileName != null;
      if (!shouldDelete && current != null) {
        final fileVer = SemanticVersion.tryParse(name);
        if (fileVer != null && fileVer.compareTo(current) <= 0) {
          shouldDelete = true;
        }
      }
      if (!shouldDelete) continue;
      try {
        await entity.delete();
        removed++;
      } catch (_) {
        // 文件正被安装程序占用时忽略，待下次启动再清理
      }
    }
    return removed;
  }
}
