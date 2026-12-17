import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_math_fork/flutter_math.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:path/path.dart' as p;

import '../../../app/platform_text_menu.dart';
import '../../../app/theme.dart';
import '../markdown/md_model.dart';
import 'code_highlighter.dart';

/// A highlighted range inside a block's plain text.
class TextHighlight {
  const TextHighlight(this.start, this.end, {this.current = false});
  final int start;
  final int end;
  final bool current;
}

/// Everything the renderer needs from the outside world.
class RenderContext {
  RenderContext({
    required this.style,
    required this.onLink,
    required this.onHover,
    required this.pageFile,
    required this.libDir,
    this.mermaidBuilder,
    this.citationBuilder,
  });

  final ReaderStyle style;
  final void Function(String href) onLink;
  final void Function(String? href) onHover;

  /// Absolute path of the page file (for relative images).
  final String pageFile;

  /// Images must resolve inside this directory.
  final String libDir;
  final Widget Function(String source)? mermaidBuilder;

  /// Optional: turns `[n]` citations into widgets (AI panel).
  final InlineSpan? Function(String text, TextStyle style)? citationBuilder;
}

/// Renders one [MdBlock]. Stateful so tap recognizers are disposed.
class BlockView extends StatefulWidget {
  const BlockView({super.key, required this.block, required this.ctx, this.highlights = const []});

  final MdBlock block;
  final RenderContext ctx;
  final List<TextHighlight> highlights;

  @override
  State<BlockView> createState() => _BlockViewState();
}

class _BlockViewState extends State<BlockView> {
  final List<TapGestureRecognizer> _recognizers = [];

  @override
  void dispose() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
    super.dispose();
  }

  TapGestureRecognizer _acquireTapRecognizer(int index, VoidCallback onTap) {
    if (index < _recognizers.length) {
      return _recognizers[index]..onTap = onTap;
    }
    final rec = TapGestureRecognizer()..onTap = onTap;
    _recognizers.add(rec);
    return rec;
  }

  @override
  Widget build(BuildContext context) {
    var nextRec = 0;
    TapGestureRecognizer acquire(VoidCallback onTap) => _acquireTapRecognizer(nextRec++, onTap);
    final r = _Renderer(widget.ctx, widget.highlights, acquire);
    final nodes = widget.block.nodes;
    final children = [for (final n in nodes) r.node(n, 0)];
    final top = widget.block.kind == BlockKind.heading ? widget.ctx.style.fontSize * 0.9 : 0.0;
    return Padding(
      padding: EdgeInsets.only(top: top, bottom: widget.ctx.style.fontSize * 0.75),
      child: children.length == 1
          ? children.first
          : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
    );
  }
}

class _Renderer {
  _Renderer(this.ctx, this.highlights, this.acquireTapRecognizer);

  final RenderContext ctx;
  final List<TextHighlight> highlights;
  final TapGestureRecognizer Function(VoidCallback onTap) acquireTapRecognizer;

  static final LinkedHashMap<String, bool> _fileExistsCache = LinkedHashMap();

  static bool _fileExistsCached(String path) {
    final hit = _fileExistsCache.remove(path);
    if (hit != null) {
      _fileExistsCache[path] = hit;
      return hit;
    }
    final exists = File(path).existsSync();
    _fileExistsCache[path] = exists;
    if (_fileExistsCache.length > 500) {
      _fileExistsCache.remove(_fileExistsCache.keys.first);
    }
    return exists;
  }

  ReaderStyle get s => ctx.style;

  Widget node(MdNode n, int depth) {
    switch (n) {
      case ParaNode(:final run):
        if (run.isSoleImage) {
          final seg = run.segs.firstWhere((e) => e.imageSrc != null);
          return _image(seg.imageSrc!, seg.text, block: true, href: seg.href);
        }
        return Text.rich(TextSpan(children: spans(run, s.body)));
      case HeadingNode(:final level, :final run):
        return Text.rich(TextSpan(children: spans(run, s.heading(level))));
      case CodeNode(:final language, :final run):
        return CodeBlockView(language: language, run: run, style: s, highlights: _forRun(run));
      case MermaidNode(:final run, :final closed):
        final b = ctx.mermaidBuilder;
        if (b != null && closed && run.text.trim().isNotEmpty) return b(run.text);
        return CodeBlockView(language: 'mermaid', run: run, style: s, highlights: _forRun(run));
      case MathBlockNode(:final run):
        return _mathBlock(run.text);
      case ListNode():
        return _list(n, depth);
      case QuoteNode(:final children):
        return Container(
          padding: const EdgeInsets.only(left: 14, top: 2, bottom: 2),
          decoration: BoxDecoration(border: Border(left: BorderSide(color: s.border, width: 4))),
          child: DefaultTextStyle.merge(
            style: TextStyle(color: s.muted),
            child: _column(children, depth),
          ),
        );
      case AlertNode(:final type, :final children):
        return _alert(type, children, depth);
      case TableNode():
        return _table(n);
      case HrNode():
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Container(height: 1, color: s.border),
        );
      case DetailsNode(:final summary, :final children):
        return Expander(
          header: Text.rich(TextSpan(children: spans(summary, s.body))),
          content: _column(children, depth),
          initiallyExpanded: highlights.isNotEmpty,
        );
    }
  }

  Widget _column(List<MdNode> children, int depth) {
    final ws = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      ws.add(node(children[i], depth));
      if (i < children.length - 1) ws.add(SizedBox(height: s.fontSize * 0.5));
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: ws);
  }

  Widget _list(ListNode l, int depth) {
    final items = <Widget>[];
    for (var i = 0; i < l.items.length; i++) {
      final item = l.items[i];
      Widget marker;
      if (item.checked != null) {
        marker = Padding(
          padding: EdgeInsets.only(top: s.fontSize * 0.3),
          child: Icon(
            item.checked! ? FluentIcons.checkbox_composite : FluentIcons.checkbox,
            size: s.fontSize,
            color: item.checked! ? s.accent : s.muted,
          ),
        );
      } else if (l.ordered) {
        marker = Text('${l.start + i}.', style: s.body.copyWith(color: s.muted));
      } else {
        marker = Text(depth.isEven ? '•' : '◦', style: s.body.copyWith(color: s.muted));
      }
      items.add(Padding(
        padding: EdgeInsets.only(bottom: s.fontSize * 0.25),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(width: s.fontSize * 1.6, child: Align(alignment: Alignment.topRight, child: Padding(padding: const EdgeInsets.only(right: 6), child: marker))),
            Expanded(child: _column(item.children, depth + 1)),
          ],
        ),
      ));
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: items);
  }

  Widget _alert(AlertType type, List<MdNode> children, int depth) {
    final (label, icon, color) = switch (type) {
      AlertType.note => ('注意', FluentIcons.info, const Color(0xFF0969DA)),
      AlertType.tip => ('提示', FluentIcons.lightbulb, const Color(0xFF1A7F37)),
      AlertType.important => ('重要', FluentIcons.important, const Color(0xFF8250DF)),
      AlertType.warning => ('警告', FluentIcons.warning, const Color(0xFF9A6700)),
      AlertType.caution => ('当心', FluentIcons.error_badge, const Color(0xFFCF222E)),
    };
    final c = s.dark ? Color.lerp(color, Colors.white, 0.35)! : color;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 8, 12, 8),
      decoration: BoxDecoration(
        color: c.withValues(alpha: s.dark ? 0.12 : 0.07),
        borderRadius: BorderRadius.circular(6),
        border: Border(left: BorderSide(color: c, width: 4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Icon(icon, size: s.fontSize, color: c),
            const SizedBox(width: 8),
            Text(label, style: s.body.copyWith(color: c, fontWeight: FontWeight.w600)),
          ]),
          const SizedBox(height: 4),
          _column(children, depth),
        ],
      ),
    );
  }

  Widget _table(TableNode t) {
    final cols = t.header.length;
    if (cols == 0) return const SizedBox.shrink();
    TextAlign align(int c) => switch (c < t.aligns.length ? t.aligns[c] : CellAlign.left) {
          CellAlign.center => TextAlign.center,
          CellAlign.right => TextAlign.right,
          CellAlign.left => TextAlign.left,
        };
    Widget cell(InlineRun r, int c, {bool head = false}) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Text.rich(
            TextSpan(children: spans(r, head ? s.body.copyWith(fontWeight: FontWeight.w600) : s.body)),
            textAlign: align(c),
          ),
        );
    final rows = <TableRow>[
      TableRow(
        decoration: BoxDecoration(color: s.inlineCodeBg),
        children: [for (var c = 0; c < cols; c++) cell(t.header[c], c, head: true)],
      ),
      for (var r = 0; r < t.rows.length; r++)
        TableRow(
          decoration: BoxDecoration(color: r.isOdd ? s.inlineCodeBg.withValues(alpha: 0.04) : null),
          children: [
            for (var c = 0; c < cols; c++)
              c < t.rows[r].length ? cell(t.rows[r][c], c) : const SizedBox.shrink(),
          ],
        ),
    ];
    return _AdaptiveTableView(table: t, rows: rows, style: s);
  }

  Widget _mathBlock(String tex) {
    return _OverflowHorizontalScroll(
      key: const ValueKey('md-math-block-scroll'),
      centerWhenFits: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Math.tex(
          tex,
          mathStyle: MathStyle.display,
          textStyle: s.body.copyWith(fontSize: s.fontSize * 1.1),
          onErrorFallback: (e) => _mathError(tex, e.message),
        ),
      ),
    );
  }

  Widget _mathError(String tex, String message) => Tooltip(
        message: '公式解析失败：$message',
        triggerMode: isMobileSelectionPlatform() ? TooltipTriggerMode.manual : null,
        child: Text(tex, style: s.code.copyWith(color: Colors.red)),
      );

  Widget _image(String src, String alt, {bool block = false, String? href}) {
    Widget placeholder() => Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(border: Border.all(color: s.border), borderRadius: BorderRadius.circular(4)),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(FluentIcons.photo_error, size: 16, color: s.muted),
            const SizedBox(width: 6),
            Flexible(child: Text(alt.isEmpty ? '图片加载失败' : alt, style: s.body.copyWith(color: s.muted))),
          ]),
        );
    Widget img;
    final lower = src.toLowerCase();
    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      img = lower.endsWith('.svg')
          ? SvgPicture.network(src, placeholderBuilder: (_) => placeholder())
          : Image.network(src, errorBuilder: (_, _, _) => placeholder());
    } else {
      final abs = p.normalize(p.join(p.dirname(ctx.pageFile), Uri.decodeComponent(src.split('#').first.split('?').first)));
      if (!p.isWithin(ctx.libDir, abs) || !_fileExistsCached(abs)) {
        img = placeholder();
      } else if (lower.endsWith('.svg')) {
        img = SvgPicture.file(File(abs), placeholderBuilder: (_) => placeholder());
      } else {
        img = Image.file(File(abs), errorBuilder: (_, _, _) => placeholder());
      }
    }
    Widget wrapped = Semantics(
      label: alt,
      child: Tooltip(
        message: alt,
        triggerMode: isMobileSelectionPlatform() ? TooltipTriggerMode.manual : null,
        child: img,
      ),
    );
    if (href != null && href.isNotEmpty) {
      wrapped = MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => ctx.onHover(href),
        onExit: (_) => ctx.onHover(null),
        child: GestureDetector(
          onTap: () => ctx.onLink(href),
          child: wrapped,
        ),
      );
    }
    if (!block) return ConstrainedBox(constraints: BoxConstraints(maxHeight: s.fontSize * 1.6), child: wrapped);
    return Align(alignment: Alignment.centerLeft, child: wrapped);
  }

  List<TextHighlight> _forRun(InlineRun run) {
    final out = <TextHighlight>[];
    final a = run.base, b = run.base + run.text.length;
    for (final h in highlights) {
      if (h.end > a && h.start < b) {
        out.add(TextHighlight((h.start - a).clamp(0, run.text.length), (h.end - a).clamp(0, run.text.length), current: h.current));
      }
    }
    return out;
  }

  TextStyle _segStyle(Seg seg, TextStyle base) {
    var st = base;
    for (final x in seg.styles) {
      switch (x) {
        case SegStyle.bold:
          st = st.copyWith(fontWeight: FontWeight.w700);
        case SegStyle.italic:
          st = st.copyWith(fontStyle: FontStyle.italic);
        case SegStyle.strike:
          st = st.copyWith(decoration: TextDecoration.lineThrough);
        case SegStyle.code:
          st = st.merge(TextStyle(
            fontFamily: s.code.fontFamily,
            fontFamilyFallback: s.code.fontFamilyFallback,
            fontSize: (st.fontSize ?? s.fontSize) * 0.9,
            backgroundColor: s.inlineCodeBg,
          ));
        case SegStyle.kbd:
          st = st.merge(TextStyle(
            fontFamily: s.code.fontFamily,
            fontSize: (st.fontSize ?? s.fontSize) * 0.85,
            backgroundColor: s.inlineCodeBg,
            fontWeight: FontWeight.w600,
          ));
        case SegStyle.sub:
          st = st.copyWith(fontSize: (st.fontSize ?? s.fontSize) * 0.75, fontFeatures: const [FontFeature.subscripts()]);
        case SegStyle.sup:
          st = st.copyWith(fontSize: (st.fontSize ?? s.fontSize) * 0.75, fontFeatures: const [FontFeature.superscripts()]);
      }
    }
    if (seg.href != null) {
      st = st.copyWith(color: s.link, decoration: TextDecoration.underline, decorationColor: s.link.withValues(alpha: 0.4));
    }
    return st;
  }

  /// Inline spans for [run], with find/search highlights applied.
  List<InlineSpan> spans(InlineRun run, TextStyle base) {
    final out = <InlineSpan>[];
    final hs = _forRun(run);
    var offset = 0;
    for (final seg in run.segs) {
      final segStart = offset;
      offset += seg.text.length;
      if (seg.imageSrc != null) {
        out.add(WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: _image(seg.imageSrc!, seg.text, href: seg.href),
        ));
        continue;
      }
      if (seg.mathTex != null) {
        final display = seg.mathTex!.startsWith('\u0000');
        final tex = display ? seg.mathTex!.substring(1) : seg.mathTex!;
        out.add(WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: Math.tex(
            tex,
            mathStyle: display ? MathStyle.display : MathStyle.text,
            textStyle: base,
            onErrorFallback: (e) => _mathError(tex, e.message),
          ),
        ));
        continue;
      }
      final st = _segStyle(seg, base);
      GestureRecognizer? rec;
      final href = seg.href;
      if (href != null) {
        rec = acquireTapRecognizer(() => ctx.onLink(href));
      }
      // Citation markers in AI answers.
      final cb = ctx.citationBuilder;
      if (cb != null && hs.isEmpty && href == null && seg.styles.isEmpty) {
        final pieces = _splitCitations(seg.text);
        for (final pc in pieces) {
          final w = pc.$2 ? cb(pc.$1, st) : null;
          out.add(w ?? TextSpan(text: pc.$1, style: st));
        }
        continue;
      }
      out.addAll(_highlighted(seg.text, segStart, st, hs, rec, href));
    }
    return out;
  }

  static final _citation = RegExp(r'\[\d{1,2}\]');

  List<(String, bool)> _splitCitations(String text) {
    final out = <(String, bool)>[];
    var last = 0;
    for (final m in _citation.allMatches(text)) {
      if (m.start > last) out.add((text.substring(last, m.start), false));
      out.add((m.group(0)!, true));
      last = m.end;
    }
    if (last < text.length) out.add((text.substring(last), false));
    return out;
  }

  List<InlineSpan> _highlighted(String text, int start, TextStyle st, List<TextHighlight> hs, GestureRecognizer? rec, String? href) {
    TextSpan mk(String t, TextStyle style) => TextSpan(
          text: t,
          style: style,
          recognizer: rec,
          mouseCursor: href != null ? SystemMouseCursors.click : null,
          onEnter: href != null ? (_) => ctx.onHover(href) : null,
          onExit: href != null ? (_) => ctx.onHover(null) : null,
        );
    if (hs.isEmpty) return [mk(text, st)];
    final end = start + text.length;
    final out = <InlineSpan>[];
    var cur = start;
    for (final h in hs) {
      if (h.end <= cur || h.start >= end) continue;
      final hs0 = h.start < cur ? cur : h.start;
      final he = h.end > end ? end : h.end;
      if (hs0 > cur) out.add(mk(text.substring(cur - start, hs0 - start), st));
      out.add(mk(
        text.substring(hs0 - start, he - start),
        st.copyWith(backgroundColor: h.current ? s.findCurrent : s.findHit, color: h.current ? Colors.black : null),
      ));
      cur = he;
    }
    if (cur < end) out.add(mk(text.substring(cur - start), st));
    return out;
  }
}

/// Fenced code block: language label, copy button, horizontal scroll.
class CodeBlockView extends StatefulWidget {
  const CodeBlockView({super.key, required this.language, required this.run, required this.style, this.highlights = const []});

  final String? language;
  final InlineRun run;
  final ReaderStyle style;
  final List<TextHighlight> highlights;

  @override
  State<CodeBlockView> createState() => _CodeBlockViewState();
}

class _CodeBlockViewState extends State<CodeBlockView> {
  bool _copied = false;

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.run.text));
    if (!mounted) return;
    setState(() => _copied = true);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    if (mounted) setState(() => _copied = false);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.style;
    final pieces = CodeHighlighter.instance.highlight(widget.run.text, widget.language, s.code, dark: s.dark);
    final spans = <InlineSpan>[];
    var off = 0;
    for (final pc in pieces) {
      final start = off;
      final end = off + pc.text.length;
      off = end;
      var cur = start;
      for (final h in widget.highlights) {
        if (h.end <= cur || h.start >= end) continue;
        final a = h.start < cur ? cur : h.start;
        final b = h.end > end ? end : h.end;
        if (a > cur) spans.add(TextSpan(text: pc.text.substring(cur - start, a - start), style: pc.style));
        spans.add(TextSpan(
          text: pc.text.substring(a - start, b - start),
          style: pc.style.copyWith(backgroundColor: h.current ? s.findCurrent : s.findHit),
        ));
        cur = b;
      }
      if (cur < end) spans.add(TextSpan(text: pc.text.substring(cur - start), style: pc.style));
    }
    final lang = widget.language;
    return Container(
      decoration: BoxDecoration(
        color: s.codeBg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: s.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(12, 2, 4, 2),
            decoration: BoxDecoration(border: Border(bottom: BorderSide(color: s.border))),
            child: Row(children: [
              Text(lang ?? 'text', style: TextStyle(fontSize: 12, color: s.muted)),
              const Spacer(),
              Tooltip(
                message: '复制代码',
                child: HyperlinkButton(
                  onPressed: _copy,
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Icon(_copied ? FluentIcons.check_mark : FluentIcons.copy, size: 12),
                    const SizedBox(width: 4),
                    Text(_copied ? '已复制' : '复制', style: const TextStyle(fontSize: 12)),
                  ]),
                ),
              ),
            ]),
          ),
          _OverflowHorizontalScroll(
            key: const ValueKey('md-code-block-scroll'),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
              child: Text.rich(TextSpan(children: spans), softWrap: false),
            ),
          ),
        ],
      ),
    );
  }
}

/// 允许桌面端用鼠标拖动、触控板与滚动条平滑横向滚动。
class _HorizontalDragScrollBehavior extends ScrollBehavior {
  const _HorizontalDragScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => const {
        PointerDeviceKind.touch,
        PointerDeviceKind.mouse,
        PointerDeviceKind.trackpad,
        PointerDeviceKind.stylus,
        PointerDeviceKind.unknown,
      };
}

/// 仅当子元素宽度真正超过当前可用空间时才激活横向滚动与底部滚动条；
/// 未超出宽度时保持完全静止（不可横向滚动、不显示滚动条），滚动范围严格限定在本块内部。
class _OverflowHorizontalScroll extends StatefulWidget {
  const _OverflowHorizontalScroll({
    super.key,
    required this.child,
    this.centerWhenFits = false,
  });

  final Widget child;
  final bool centerWhenFits;

  @override
  State<_OverflowHorizontalScroll> createState() => _OverflowHorizontalScrollState();
}

class _OverflowHorizontalScrollState extends State<_OverflowHorizontalScroll> {
  final ScrollController _controller = ScrollController();
  bool _hasOverflow = false;
  bool _canScrollLeft = false;
  bool _canScrollRight = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_syncFromController);
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncFromController());
  }

  @override
  void didUpdateWidget(covariant _OverflowHorizontalScroll oldWidget) {
    super.didUpdateWidget(oldWidget);
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncFromController());
  }

  @override
  void dispose() {
    _controller
      ..removeListener(_syncFromController)
      ..dispose();
    super.dispose();
  }

  void _syncFromController() {
    if (!mounted || !_controller.hasClients) return;
    _updateMetrics(_controller.position);
  }

  void _updateMetrics(ScrollMetrics m) {
    final overflow = m.maxScrollExtent > 1.0;
    final left = overflow && m.pixels > 1.0;
    final right = overflow && m.pixels < m.maxScrollExtent - 1.0;
    if (overflow != _hasOverflow || left != _canScrollLeft || right != _canScrollRight) {
      if (mounted) {
        setState(() {
          _hasOverflow = overflow;
          _canScrollLeft = left;
          _canScrollRight = right;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final bg = FluentTheme.of(context).resources.solidBackgroundFillColorBase;
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxW = constraints.maxWidth.isFinite ? constraints.maxWidth : 0.0;
        final content = widget.centerWhenFits && maxW > 0
            ? ConstrainedBox(
                constraints: BoxConstraints(minWidth: maxW),
                child: Align(
                  alignment: _hasOverflow ? Alignment.centerLeft : Alignment.center,
                  child: widget.child,
                ),
              )
            : widget.child;

        Widget scrollView = ScrollConfiguration(
          behavior: const _HorizontalDragScrollBehavior().copyWith(scrollbars: false),
          child: NotificationListener<ScrollMetricsNotification>(
            onNotification: (n) {
              _updateMetrics(n.metrics);
              return false;
            },
            child: SingleChildScrollView(
              controller: _controller,
              scrollDirection: Axis.horizontal,
              physics: _hasOverflow ? const ClampingScrollPhysics() : const NeverScrollableScrollPhysics(),
              padding: EdgeInsets.only(bottom: _hasOverflow ? 10 : 0),
              child: content,
            ),
          ),
        );

        if (_hasOverflow) {
          scrollView = Scrollbar(
            controller: _controller,
            thumbVisibility: true,
            style: const ScrollbarThemeData(
              thickness: 4,
              hoveringThickness: 6,
            ),
            child: scrollView,
          );
        }

        if (!_canScrollLeft && !_canScrollRight) return scrollView;
        return Stack(
          children: [
            scrollView,
            if (_canScrollLeft)
              Positioned(
                left: 0,
                top: 0,
                bottom: 10,
                width: 14,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.centerLeft,
                        end: Alignment.centerRight,
                        colors: [bg.withValues(alpha: 0.72), bg.withValues(alpha: 0.0)],
                      ),
                    ),
                  ),
                ),
              ),
            if (_canScrollRight)
              Positioned(
                right: 0,
                top: 0,
                bottom: 10,
                width: 16,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.centerRight,
                        end: Alignment.centerLeft,
                        colors: [bg.withValues(alpha: 0.72), bg.withValues(alpha: 0.0)],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// 实测列宽的自适应 Markdown 表格：
/// - 表格未超过可用宽度时渲染静止表格，不产生横向滚动；
/// - 表格超过可用宽度时，仅该表格自身启用独立横向滚动与底部滚动条，消息中其他正文保持静止。
class _AdaptiveTableView extends StatefulWidget {
  const _AdaptiveTableView({
    required this.table,
    required this.rows,
    required this.style,
  });

  final TableNode table;
  final List<TableRow> rows;
  final ReaderStyle style;

  @override
  State<_AdaptiveTableView> createState() => _AdaptiveTableViewState();
}

class _AdaptiveTableViewState extends State<_AdaptiveTableView> {
  final ScrollController _hScroll = ScrollController();
  bool _canScrollLeft = false;
  bool _canScrollRight = false;
  TableNode? _cachedTable;
  TextScaler? _cachedScaler;
  double? _cachedFontSize;
  String? _cachedFontFamily;
  ({List<double> minWidths, List<double> idealWidths})? _cachedMeasure;

  @override
  void initState() {
    super.initState();
    _hScroll.addListener(_syncEdges);
  }

  @override
  void dispose() {
    _hScroll
      ..removeListener(_syncEdges)
      ..dispose();
    super.dispose();
  }

  void _syncEdges() {
    if (!mounted || !_hScroll.hasClients) return;
    final m = _hScroll.position;
    final left = m.maxScrollExtent > 1.0 && m.pixels > 1.0;
    final right = m.maxScrollExtent > 1.0 && m.pixels < m.maxScrollExtent - 1.0;
    if (left != _canScrollLeft || right != _canScrollRight) {
      setState(() {
        _canScrollLeft = left;
        _canScrollRight = right;
      });
    }
  }

  double _measureTextWidth(String text, TextStyle style, TextScaler scaler) {
    if (text.isEmpty) return 0;
    final tp = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    final w = tp.width;
    tp.dispose();
    return w;
  }

  double _longestUnbreakableTokenWidth(String text, TextStyle style, TextScaler scaler) {
    var best = 0.0;
    for (final token in text.split(RegExp(r'\s+'))) {
      if (token.isEmpty) continue;
      // 只对连续 ASCII 单词/标识符/URL 保留不可折行宽；中文长句允许按字符自然折行
      if (RegExp(r'^[\x21-\x7E]+$').hasMatch(token)) {
        final w = _measureTextWidth(token, style, scaler);
        if (w > best) best = w;
      }
    }
    return best;
  }

  ({List<double> minWidths, List<double> idealWidths}) _measureColumns(TextScaler scaler) {
    final t = widget.table;
    final cols = t.header.length;
    final bodyStyle = widget.style.body;
    final headStyle = bodyStyle.copyWith(fontWeight: FontWeight.w600);
    const cellHPad = 24.0; // 左右 padding 20 + 边框余量 4

    final minWidths = List<double>.filled(cols, 44.0);
    final idealWidths = List<double>.filled(cols, 56.0);

    for (var c = 0; c < cols; c++) {
      final headText = t.header[c].text.trim();
      final headSingle = _measureTextWidth(headText, headStyle, scaler) + cellHPad;
      final headToken = _longestUnbreakableTokenWidth(headText, headStyle, scaler) + cellHPad;

      var maxSingle = headSingle;
      var maxToken = headToken;
      for (final row in t.rows) {
        if (c >= row.length) continue;
        final txt = row[c].text.trim();
        final sw = _measureTextWidth(txt, bodyStyle, scaler) + cellHPad;
        if (sw > maxSingle) maxSingle = sw;
        final tw = _longestUnbreakableTokenWidth(txt, bodyStyle, scaler) + cellHPad;
        if (tw > maxToken) maxToken = tw;
      }

      // 短列贴合内容，不浪费空间；长列允许在合理宽度内折行，同时保护不可断行的长标识符
      final readableFloor = math.min(maxSingle, 112.0);
      final tokenFloor = math.min(maxToken, 220.0);
      final colMin = math.max(44.0, math.max(readableFloor, tokenFloor));
      final colIdeal = math.max(colMin, math.min(maxSingle, 240.0));
      minWidths[c] = colMin;
      idealWidths[c] = colIdeal;
    }
    return (minWidths: minWidths, idealWidths: idealWidths);
  }

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final bg = FluentTheme.of(context).resources.solidBackgroundFillColorBase;

    return LayoutBuilder(
      builder: (context, constraints) {
        final available = constraints.maxWidth.isFinite ? constraints.maxWidth : double.infinity;
        final fontSize = widget.style.body.fontSize;
        final fontFamily = widget.style.body.fontFamily;
        final measured = (_cachedMeasure != null &&
                identical(_cachedTable, widget.table) &&
                _cachedScaler == scaler &&
                _cachedFontSize == fontSize &&
                _cachedFontFamily == fontFamily)
            ? _cachedMeasure!
            : (_cachedMeasure = _measureColumns(scaler));
        _cachedTable = widget.table;
        _cachedScaler = scaler;
        _cachedFontSize = fontSize;
        _cachedFontFamily = fontFamily;
        final minSum = measured.minWidths.fold<double>(0, (a, b) => a + b);
        final idealSum = measured.idealWidths.fold<double>(0, (a, b) => a + b);

        // 1. 表格放得下当前宽度：直接渲染静止表格，绝不产生横向滚动
        if (minSum <= available) {
          final weights = idealSum <= available ? measured.idealWidths : measured.minWidths;
          return Table(
            key: const ValueKey('md-table-static'),
            border: TableBorder.all(color: widget.style.border, width: 1),
            columnWidths: {
              for (var c = 0; c < weights.length; c++) c: FlexColumnWidth(weights[c]),
            },
            defaultVerticalAlignment: TableCellVerticalAlignment.middle,
            children: widget.rows,
          );
        }

        // 2. 表格确实超过可用宽度：仅该表格自身独立横向滚动，并附带滚动条与边缘渐隐提示
        final colWidths = measured.idealWidths;
        final totalWidth = math.max(available + 1, colWidths.fold<double>(0, (a, b) => a + b));

        WidgetsBinding.instance.addPostFrameCallback((_) => _syncEdges());

        final table = SizedBox(
          width: totalWidth,
          child: Table(
            key: const ValueKey('md-table-scrollable'),
            border: TableBorder.all(color: widget.style.border, width: 1),
            columnWidths: {
              for (var c = 0; c < colWidths.length; c++) c: FixedColumnWidth(colWidths[c]),
            },
            defaultVerticalAlignment: TableCellVerticalAlignment.middle,
            children: widget.rows,
          ),
        );

        final scrollable = Scrollbar(
          controller: _hScroll,
          thumbVisibility: true,
          style: const ScrollbarThemeData(
            thickness: 5,
            hoveringThickness: 7,
          ),
          child: ScrollConfiguration(
            behavior: const _HorizontalDragScrollBehavior().copyWith(scrollbars: false),
            child: SingleChildScrollView(
              key: const ValueKey('md-table-scroll-view'),
              controller: _hScroll,
              scrollDirection: Axis.horizontal,
              physics: const ClampingScrollPhysics(),
              padding: const EdgeInsets.only(bottom: 10),
              child: table,
            ),
          ),
        );

        return Stack(
          children: [
            scrollable,
            if (_canScrollLeft)
              Positioned(
                left: 0,
                top: 0,
                bottom: 10,
                width: 14,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.centerLeft,
                        end: Alignment.centerRight,
                        colors: [bg.withValues(alpha: 0.72), bg.withValues(alpha: 0.0)],
                      ),
                    ),
                  ),
                ),
              ),
            if (_canScrollRight)
              Positioned(
                right: 0,
                top: 0,
                bottom: 10,
                width: 16,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.centerRight,
                        end: Alignment.centerLeft,
                        colors: [bg.withValues(alpha: 0.72), bg.withValues(alpha: 0.0)],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
