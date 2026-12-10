import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/external_link.dart';
import '../features/library/library_controller.dart';
import '../features/reader/links/link_resolver.dart';
import '../features/reader/markdown/md_parser.dart';
import '../features/reader/navigation/navigation_controller.dart';
import 'learning_navigation.dart';
import 'providers.dart';

/// Opens a hyperlink from non-reader views (AI chat, Today, Route, Flashcards, Growth, Settings):
/// - Matches `http`/`https` against local knowledge-base `UrlIndex` first;
/// - Otherwise opens external `http`/`https`/`mailto` URIs via [openExternalUri];
/// - Falls back to resolving local library references when applicable.
/// Returns `true` if the link navigated within the in-app knowledge base.
Future<bool> openAppLink(WidgetRef ref, String rawHref) async {
  var href = rawHref.trim();
  if (href.isEmpty) return false;
  if (href.startsWith('//')) {
    href = 'https:$href';
  } else if (RegExp(r'^www\.[^\s/]+', caseSensitive: false).hasMatch(href)) {
    href = 'https://$href';
  }

  final schemeMatch = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.-]*):').firstMatch(href);
  if (schemeMatch != null) {
    final scheme = schemeMatch.group(1)!.toLowerCase();
    if (scheme.length == 1) {
      ref.read(noticeProvider.notifier).show('不支持打开本地绝对路径', isError: true);
      return false;
    }
    if (!allowedExternalSchemes.contains(scheme)) {
      ref.read(noticeProvider.notifier).show('不支持的链接协议：$scheme', isError: true);
      return false;
    }
    final uri = Uri.tryParse(href) ?? Uri.tryParse(Uri.encodeFull(href));
    if (uri == null) {
      ref.read(noticeProvider.notifier).show('无效链接：$href', isError: true);
      return false;
    }
    if (scheme == 'http' || scheme == 'https') {
      final local = ref.read(libraryProvider).urls.lookup(href);
      if (local != null) {
        ref.read(learningNavProvider.notifier).selectTab(LearningTab.knowledge);
        await ref.read(navigationProvider.notifier).open(
              local.copyWith(anchor: uri.fragment.isEmpty ? null : uri.fragment),
            );
        return true;
      }
    }
    final ok = await openExternalUri(uri);
    if (!ok) {
      ref.read(noticeProvider.notifier).show('无法打开外部链接：$uri', isError: true);
    }
    return false;
  }

  final nav = ref.read(navigationProvider);
  final loc = nav.location;
  final page = nav.page;
  if (loc != null && page != null) {
    final target = resolveLink(
      href,
      loc,
      page.version,
      ref.read(libraryProvider).urls,
      pageSourceUrl: page.sourceUrl,
    );
    switch (target) {
      case InternalLink(:final location):
        ref.read(learningNavProvider.notifier).selectTab(LearningTab.knowledge);
        await ref.read(navigationProvider.notifier).open(location);
        return true;
      case AnchorLink(:final anchor):
        ref.read(learningNavProvider.notifier).selectTab(LearningTab.knowledge);
        await ref.read(navigationProvider.notifier).open(loc.copyWith(anchor: anchor));
        return true;
      case ExternalLink(:final uri):
        final ok = await openExternalUri(uri);
        if (!ok) {
          ref.read(noticeProvider.notifier).show('无法打开外部链接：$uri', isError: true);
        }
        return false;
      case InvalidLink():
        break;
    }
  }

  return openLearningReference(ref, href);
}

/// Renders plain text while automatically turning inline `[label](https://...)` Markdown links
/// and bare `http(s)://...` URLs into clickable hyperlinks that still work inside [SelectionArea].
class LinkifiedText extends ConsumerStatefulWidget {
  const LinkifiedText(
    this.text, {
    super.key,
    this.style,
    this.maxLines,
    this.overflow,
    this.textAlign,
    this.onLinkTap,
  });

  final String text;
  final TextStyle? style;
  final int? maxLines;
  final TextOverflow? overflow;
  final TextAlign? textAlign;
  final void Function(String href)? onLinkTap;

  @override
  ConsumerState<LinkifiedText> createState() => _LinkifiedTextState();
}

class _LinkifiedTextState extends ConsumerState<LinkifiedText> {
  static final _pattern = RegExp(
    r'''\[([^\]\n]+)\]\(((?:https?://|mailto:)[^\s)]+)\)|(?<![A-Za-z0-9_])(https?://[^\s<>"'`\u3000-\u303F\uFF00-\uFFEF\u4E00-\u9FFF]+)''',
    caseSensitive: false,
  );

  final List<TapGestureRecognizer> _recognizers = [];

  @override
  void dispose() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
    super.dispose();
  }

  void _open(String url) {
    final custom = widget.onLinkTap;
    if (custom != null) {
      custom(url);
      return;
    }
    unawaited(openAppLink(ref, url));
  }

  TapGestureRecognizer _acquire(int idx, String url) {
    if (idx < _recognizers.length) {
      return _recognizers[idx]..onTap = () => _open(url);
    }
    final rec = TapGestureRecognizer()..onTap = () => _open(url);
    _recognizers.add(rec);
    return rec;
  }

  @override
  Widget build(BuildContext context) {
    final text = widget.text;
    if (!text.contains('://') && !text.contains('mailto:')) {
      return Text(
        text,
        style: widget.style,
        maxLines: widget.maxLines,
        overflow: widget.overflow,
        textAlign: widget.textAlign,
      );
    }

    final matches = _pattern.allMatches(text).toList();
    if (matches.isEmpty) {
      return Text(
        text,
        style: widget.style,
        maxLines: widget.maxLines,
        overflow: widget.overflow,
        textAlign: widget.textAlign,
      );
    }

    final theme = FluentTheme.of(context);
    final linkColor = theme.brightness == Brightness.dark
        ? theme.accentColor.lighter
        : theme.accentColor.darker;
    final baseStyle = widget.style;
    final linkStyle = (baseStyle ?? const TextStyle()).copyWith(
      color: linkColor,
      decoration: TextDecoration.underline,
      decorationColor: linkColor.withValues(alpha: 0.45),
    );

    final spans = <InlineSpan>[];
    var cursor = 0;
    var recIndex = 0;

    for (final m in matches) {
      if (m.start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, m.start)));
      }
      final mdLabel = m.group(1);
      final mdUrl = m.group(2);
      if (mdLabel != null && mdUrl != null) {
        final url = mdUrl.trim();
        spans.add(
          TextSpan(
            text: mdLabel,
            style: linkStyle,
            mouseCursor: SystemMouseCursors.click,
            recognizer: _acquire(recIndex++, url),
            onEnter: (_) => ref.read(statusTextProvider.notifier).set(url),
            onExit: (_) => ref.read(statusTextProvider.notifier).set(null),
          ),
        );
        cursor = m.end;
      } else {
        final rawUrl = m.group(3)!;
        final url = trimTrailingUrlPunctuation(rawUrl);
        if (url.length <= 8) {
          spans.add(TextSpan(text: rawUrl));
          cursor = m.end;
        } else {
          spans.add(
            TextSpan(
              text: url,
              style: linkStyle,
              mouseCursor: SystemMouseCursors.click,
              recognizer: _acquire(recIndex++, url),
              onEnter: (_) => ref.read(statusTextProvider.notifier).set(url),
              onExit: (_) => ref.read(statusTextProvider.notifier).set(null),
            ),
          );
          cursor = m.start + url.length;
        }
      }
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor)));
    }

    return Text.rich(
      TextSpan(style: baseStyle, children: spans),
      maxLines: widget.maxLines,
      overflow: widget.overflow,
      textAlign: widget.textAlign,
    );
  }
}
