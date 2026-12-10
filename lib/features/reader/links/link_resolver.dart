import 'dart:io';

import 'package:path/path.dart' as p;

import '../../../core/url_normalize.dart';
import '../../library/models.dart';

sealed class LinkTarget {}

class InternalLink extends LinkTarget {
  InternalLink(this.location);
  final DocLocation location;
}

class AnchorLink extends LinkTarget {
  AnchorLink(this.anchor);
  final String anchor;
}

class ExternalLink extends LinkTarget {
  ExternalLink(this.uri);
  final Uri uri;
}

class InvalidLink extends LinkTarget {
  InvalidLink(this.reason);
  final String reason;
}

/// Maps normalised `source_url`s to local pages across all libraries.
class UrlIndex {
  final Map<String, DocLocation> _map = {};

  void clear() => _map.clear();

  void addLibrary(Library lib) {
    // Default version first so it wins on duplicates.
    final versions = [lib.defaultVersion, ...lib.versions.where((v) => v.id != lib.defaultVersionId)];
    for (final v in versions) {
      for (final meta in v.pages.values) {
        final url = meta.sourceUrl;
        if (url == null) continue;
        for (final key in normalizedUrlVariants(url)) {
          _map.putIfAbsent(key, () => DocLocation(libKey: lib.key, versionId: v.id, page: meta.path));
        }
      }
    }
  }

  DocLocation? lookup(String url) {
    for (final key in normalizedUrlVariants(url)) {
      final hit = _map[key];
      if (hit != null) return hit;
    }
    return null;
  }

  int get length => _map.length;
}

const allowedExternalSchemes = {'http', 'https', 'mailto'};

String _safeDecodeComponent(String s) {
  try {
    return Uri.decodeComponent(s);
  } catch (_) {
    return s;
  }
}

Uri? _tryParseWebUri(String raw) {
  final direct = Uri.tryParse(raw);
  if (direct != null && direct.hasScheme) return direct;
  return Uri.tryParse(Uri.encodeFull(raw));
}

/// Resolves a Markdown link relative to the current page (FR-LK-01..03).
LinkTarget resolveLink(
  String href,
  DocLocation current,
  LibraryVersion version,
  UrlIndex urls, {
  String? pageSourceUrl,
}) {
  var h = href.trim();
  if (h.isEmpty) return InvalidLink('空链接');
  if (h.startsWith('#')) return AnchorLink(_safeDecodeComponent(h.substring(1)));
  if (h.startsWith('//')) {
    h = 'https:$h';
  } else if (RegExp(r'^www\.[^\s/]+', caseSensitive: false).hasMatch(h)) {
    h = 'https://$h';
  }

  final schemeMatch = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.-]*):').firstMatch(h);
  if (schemeMatch != null) {
    final scheme = schemeMatch.group(1)!.toLowerCase();
    if (scheme.length == 1) {
      // Windows drive letter: treat as invalid (no absolute file access).
      return InvalidLink('不支持本地绝对路径');
    }
    final uri = _tryParseWebUri(h);
    if (uri == null) return InvalidLink('无效链接');
    if (scheme == 'http' || scheme == 'https') {
      final local = urls.lookup(h);
      if (local != null) {
        return InternalLink(DocLocation(
          libKey: local.libKey,
          versionId: local.versionId,
          page: local.page,
          anchor: uri.fragment.isEmpty ? null : _safeDecodeComponent(uri.fragment),
        ));
      }
    }
    if (!allowedExternalSchemes.contains(scheme)) return InvalidLink('不允许的协议：$scheme');
    return ExternalLink(uri);
  }

  // Relative link.
  var pathPart = h;
  String? anchor;
  final hashIdx = h.indexOf('#');
  if (hashIdx >= 0) {
    pathPart = h.substring(0, hashIdx);
    anchor = _safeDecodeComponent(h.substring(hashIdx + 1));
    if (anchor.isEmpty) anchor = null;
  }
  final qIdx = pathPart.indexOf('?');
  if (qIdx >= 0) pathPart = pathPart.substring(0, qIdx);
  if (pathPart.isEmpty) return anchor != null ? AnchorLink(anchor) : InvalidLink('空链接');
  final decoded = _safeDecodeComponent(pathPart);
  final target = resolveRelativePage(current.page, decoded, version.absDir);
  if (target != null) {
    // If a crawled doc has a relative `.html`/`.htm` link whose local `.md` does not exist,
    // resolve against the page/version `sourceUrl` so it can jump to another local page or open upstream.
    final lowerTarget = target.toLowerCase();
    if ((lowerTarget.endsWith('.html') || lowerTarget.endsWith('.htm')) &&
        !File(p.join(version.absDir, target)).existsSync()) {
      final fallback = _resolveViaSourceUrl(h, pageSourceUrl ?? version.sourceUrl, urls);
      if (fallback != null) return fallback;
    }
    return InternalLink(DocLocation(libKey: current.libKey, versionId: current.versionId, page: target, anchor: anchor));
  }
  final lowerPath = decoded.toLowerCase();
  if (lowerPath.endsWith('.html') || lowerPath.endsWith('.htm')) {
    final fallback = _resolveViaSourceUrl(h, pageSourceUrl ?? version.sourceUrl, urls);
    if (fallback != null) return fallback;
  }
  return InvalidLink('链接越出文档库目录');
}

LinkTarget? _resolveViaSourceUrl(String rawRel, String? baseSourceUrl, UrlIndex urls) {
  if (baseSourceUrl == null || baseSourceUrl.trim().isEmpty) return null;
  final base = _tryParseWebUri(baseSourceUrl.trim());
  if (base == null || (base.scheme != 'http' && base.scheme != 'https')) return null;
  try {
    final resolved = base.resolve(rawRel);
    if (resolved.scheme != 'http' && resolved.scheme != 'https') return null;
    final local = urls.lookup(resolved.toString());
    if (local != null) {
      return InternalLink(DocLocation(
        libKey: local.libKey,
        versionId: local.versionId,
        page: local.page,
        anchor: resolved.fragment.isEmpty ? null : _safeDecodeComponent(resolved.fragment),
      ));
    }
    return ExternalLink(resolved);
  } catch (_) {
    return null;
  }
}

/// Resolves [rel] against the directory of [fromPage] (both version-relative).
/// Returns a version-relative path with `/`, mapped from `.en.md` to the
/// Chinese page, or null if it escapes [versionAbsDir].
String? resolveRelativePage(String fromPage, String rel, String versionAbsDir) {
  final ctx = p.Context(style: p.Style.posix);
  final normalizedRel = rel.replaceAll('\\', '/');
  String joined;
  if (normalizedRel.startsWith('/')) {
    final stripped = normalizedRel.replaceFirst(RegExp(r'^/+'), '');
    if (stripped.isEmpty) return null;
    joined = ctx.normalize(stripped);
    if (joined.startsWith('..') || joined.startsWith('/')) return null;
    // Root-relative links inside contract docs may omit the leading `pages/` prefix.
    if (!joined.startsWith('pages/') &&
        !File(p.join(versionAbsDir, joined)).existsSync() &&
        File(p.join(versionAbsDir, 'pages', joined)).existsSync()) {
      joined = ctx.join('pages', joined);
    }
  } else {
    final base = ctx.dirname(fromPage);
    joined = ctx.normalize(ctx.join(base, normalizedRel));
  }
  if (joined.startsWith('..') || joined.startsWith('/')) return null;
  final abs = p.normalize(p.join(versionAbsDir, joined));
  if (!p.isWithin(versionAbsDir, abs)) return null;
  final lower = joined.toLowerCase();
  if (lower.endsWith('.en.md')) {
    joined = '${joined.substring(0, joined.length - 6)}.md';
  } else if (lower.endsWith('.html') || lower.endsWith('.htm')) {
    final stem = joined.substring(0, joined.lastIndexOf('.'));
    final mdCandidate = '$stem.md';
    if (File(p.join(versionAbsDir, mdCandidate)).existsSync()) {
      joined = mdCandidate;
    }
  } else if (!lower.endsWith('.md')) {
    // Extensionless links: prefer `<name>.md` when present on disk, otherwise directory `index.md` / `README.md`.
    if (ctx.extension(joined).isEmpty) {
      if (File(p.join(versionAbsDir, '$joined.md')).existsSync()) {
        joined = '$joined.md';
      } else if (File(p.join(versionAbsDir, joined, 'README.md')).existsSync() &&
          !File(p.join(versionAbsDir, joined, 'index.md')).existsSync()) {
        joined = ctx.join(joined, 'README.md');
      } else {
        joined = ctx.join(joined, 'index.md');
      }
    }
  }
  return joined;
}
