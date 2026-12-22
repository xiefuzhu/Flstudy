import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../../app/theme.dart';
import '../markdown/md_model.dart';
import '../render/block_renderer.dart';
import 'mermaid_renderer.dart';

/// Renders a ```mermaid code block via [MermaidRenderer] with compact inline
/// preview, click-to-zoom lightbox, and fallback to source code on failure.
class MermaidBlock extends StatefulWidget {
  const MermaidBlock({
    super.key,
    required this.source,
    required this.style,
    this.maxPreviewHeight = 360.0,
  });

  final String source;
  final ReaderStyle style;

  /// 内联卡片最大预览高度，防止超长纵向图占满整个聊天区或阅读页。
  final double maxPreviewHeight;

  @override
  State<MermaidBlock> createState() => _MermaidBlockState();
}

class _MermaidBlockState extends State<MermaidBlock> {
  Future<MermaidRenderResult>? _future;
  MermaidRenderResult? _syncResult;
  bool _showSource = false;

  @override
  void initState() {
    super.initState();
    _kick();
  }

  @override
  void didUpdateWidget(covariant MermaidBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source || oldWidget.style.dark != widget.style.dark) {
      _kick();
    }
  }

  void _kick() {
    final cached = MermaidRenderer.instance.cachedPngSync(
      widget.source,
      dark: widget.style.dark,
    );
    if (cached != null) {
      _syncResult = MermaidRenderResult(pngFile: cached);
      _future = null;
      return;
    }
    final cachedSvg = MermaidRenderer.instance.cachedSvgSync(
      widget.source,
      dark: widget.style.dark,
    );
    if (cachedSvg != null) {
      _syncResult = MermaidRenderResult(svgText: cachedSvg);
      _future = null;
      return;
    }
    _syncResult = null;
    _future = MermaidRenderer.instance.render(
      widget.source,
      dark: widget.style.dark,
    );
  }

  void _openLightbox(MermaidRenderResult res) {
    showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (dialogCtx) => _MermaidLightboxDialog(
        result: res,
        style: widget.style,
      ),
    );
  }

  Widget _buildResolved(MermaidRenderResult? res) {
    final s = widget.style;
    if (res != null && res.ok && !_showSource) {
      final preview = res.pngFile != null
          ? Image.file(
              res.pngFile!,
              scale: 2.0,
              fit: BoxFit.scaleDown,
              filterQuality: FilterQuality.medium,
            )
          : FittedBox(
              fit: BoxFit.scaleDown,
              child: SvgPicture.string(res.svgText!),
            );

      return Container(
        key: const ValueKey('mermaid-preview-card'),
        decoration: BoxDecoration(
          color: s.surface,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: s.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(12, 2, 4, 2),
              decoration: BoxDecoration(border: Border(bottom: BorderSide(color: s.border))),
              child: Row(
                children: [
                  Text('mermaid', style: TextStyle(fontSize: 12, color: s.muted)),
                  const Spacer(),
                  HyperlinkButton(
                    key: const ValueKey('mermaid-zoom-button'),
                    onPressed: () => _openLightbox(res),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(FluentIcons.full_screen, size: 11),
                        SizedBox(width: 4),
                        Text('放大查看', style: TextStyle(fontSize: 12)),
                      ],
                    ),
                  ),
                  HyperlinkButton(
                    key: const ValueKey('mermaid-source-button'),
                    onPressed: () => setState(() => _showSource = true),
                    child: const Text('查看源码', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ),
            MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                key: const ValueKey('mermaid-preview-tap-area'),
                behavior: HitTestBehavior.opaque,
                onTap: () => _openLightbox(res),
                child: Stack(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 12, 12, 28),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight: widget.maxPreviewHeight,
                        ),
                        child: Center(
                          widthFactor: 1.0,
                          heightFactor: 1.0,
                          child: preview,
                        ),
                      ),
                    ),
                    Positioned(
                      right: 8,
                      bottom: 8,
                      child: IgnorePointer(
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                          decoration: BoxDecoration(
                            color: s.surface.withValues(alpha: 0.86),
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(color: s.border),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(FluentIcons.full_screen, size: 10, color: s.muted),
                              const SizedBox(width: 4),
                              Text('点击放大', style: TextStyle(fontSize: 10.5, color: s.muted)),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    }

    // Fallback or user chose source view.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (res != null && !res.ok)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: InfoBar(
              title: const Text('Mermaid 渲染失败'),
              content: Text(res.error ?? '未知错误'),
              severity: InfoBarSeverity.warning,
              isLong: false,
            ),
          )
        else if (_showSource)
          Align(
            alignment: Alignment.centerRight,
            child: HyperlinkButton(
              onPressed: () => setState(() => _showSource = false),
              child: const Text('查看图表', style: TextStyle(fontSize: 12)),
            ),
          ),
        CodeBlockView(
          language: 'mermaid',
          run: InlineRun([Seg(widget.source, styles: const {SegStyle.code})]),
          style: s,
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_syncResult != null) {
      return _buildResolved(_syncResult);
    }
    final s = widget.style;
    return FutureBuilder<MermaidRenderResult>(
      future: _future,
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: s.codeBg,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: s.border),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              const SizedBox(width: 14, height: 14, child: ProgressRing(strokeWidth: 2)),
              const SizedBox(width: 10),
              Text('正在渲染 Mermaid 图表…', style: TextStyle(fontSize: 13, color: s.muted)),
            ]),
          );
        }
        return _buildResolved(snap.data);
      },
    );
  }
}

/// Mermaid 全屏灯箱预览弹窗：支持鼠标滚轮缩放、按钮缩放、拖拽平移与一键重置。
class _MermaidLightboxDialog extends StatefulWidget {
  const _MermaidLightboxDialog({
    required this.result,
    required this.style,
  });

  final MermaidRenderResult result;
  final ReaderStyle style;

  @override
  State<_MermaidLightboxDialog> createState() => _MermaidLightboxDialogState();
}

class _MermaidLightboxDialogState extends State<_MermaidLightboxDialog> {
  final TransformationController _txCtrl = TransformationController();
  double _scale = 1.0;

  static const double _minScale = 0.5;
  static const double _maxScale = 6.0;

  @override
  void initState() {
    super.initState();
    _txCtrl.addListener(_syncScale);
  }

  @override
  void dispose() {
    _txCtrl.removeListener(_syncScale);
    _txCtrl.dispose();
    super.dispose();
  }

  void _syncScale() {
    final next = _txCtrl.value.getMaxScaleOnAxis();
    if ((next - _scale).abs() > 0.01 && mounted) {
      setState(() => _scale = next);
    }
  }

  void _zoomBy(double factor, Size viewport) {
    final current = _txCtrl.value.getMaxScaleOnAxis();
    final target = (current * factor).clamp(_minScale, _maxScale);
    final ratio = target / current;
    if ((ratio - 1.0).abs() < 0.001) return;
    final cx = viewport.width / 2;
    final cy = viewport.height / 2;
    final delta = Matrix4.identity()
      ..translateByDouble(cx, cy, 0.0, 1.0)
      ..scaleByDouble(ratio, ratio, 1.0, 1.0)
      ..translateByDouble(-cx, -cy, 0.0, 1.0);
    _txCtrl.value = delta * _txCtrl.value;
  }

  void _resetZoom() {
    _txCtrl.value = Matrix4.identity();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.style;
    final screen = MediaQuery.sizeOf(context);
    final compact = screen.width < 600;
    final horizontalPad = compact ? 16.0 : 48.0;
    final verticalPad = compact ? 24.0 : 48.0;
    final dialogW = (screen.width - horizontalPad).clamp(280.0, 1600.0);
    final dialogH = (screen.height - verticalPad).clamp(260.0, 1080.0);

    final content = widget.result.pngFile != null
        ? Image.file(
            widget.result.pngFile!,
            scale: 2.0,
            fit: BoxFit.contain,
            filterQuality: FilterQuality.high,
          )
        : FittedBox(
            fit: BoxFit.contain,
            child: SvgPicture.string(widget.result.svgText!),
          );

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () => Navigator.of(context).pop(),
      },
      child: Focus(
        autofocus: true,
        child: Center(
          child: Container(
            key: const ValueKey('mermaid-lightbox-dialog'),
            width: dialogW,
            height: dialogH,
            decoration: BoxDecoration(
              color: s.surface,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: s.border),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.36),
                  blurRadius: 28,
                  offset: const Offset(0, 10),
                ),
              ],
            ),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final viewport = Size(
                  constraints.maxWidth,
                  (constraints.maxHeight - 44).clamp(120.0, double.infinity),
                );
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Container(
                      height: 44,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      decoration: BoxDecoration(
                        border: Border(bottom: BorderSide(color: s.border)),
                      ),
                      child: Row(
                        children: [
                          Icon(FluentIcons.flow, size: 14, color: s.accent),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              compact ? 'Mermaid 预览' : 'Mermaid 图表预览（缩放 / 拖拽移动）',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: s.text),
                            ),
                          ),
                          Tooltip(
                            message: '缩小',
                            child: IconButton(
                              key: const ValueKey('mermaid-lightbox-zoom-out'),
                              icon: const Icon(FluentIcons.remove, size: 13),
                              onPressed: () => _zoomBy(1 / 1.25, viewport),
                            ),
                          ),
                          SizedBox(
                            width: 48,
                            child: Text(
                              '${(_scale * 100).round()}%',
                              textAlign: TextAlign.center,
                              style: TextStyle(fontSize: 12, color: s.muted),
                            ),
                          ),
                          Tooltip(
                            message: '放大',
                            child: IconButton(
                              key: const ValueKey('mermaid-lightbox-zoom-in'),
                              icon: const Icon(FluentIcons.add, size: 13),
                              onPressed: () => _zoomBy(1.25, viewport),
                            ),
                          ),
                          const SizedBox(width: 4),
                          HyperlinkButton(
                            key: const ValueKey('mermaid-lightbox-reset'),
                            onPressed: _resetZoom,
                            child: const Text('适应窗口', style: TextStyle(fontSize: 12)),
                          ),
                          const SizedBox(width: 4),
                          Tooltip(
                            message: '关闭 (Esc)',
                            child: IconButton(
                              key: const ValueKey('mermaid-lightbox-close'),
                              icon: const Icon(FluentIcons.chrome_close, size: 12),
                              onPressed: () => Navigator.of(context).pop(),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: ClipRRect(
                        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(10)),
                        child: InteractiveViewer(
                          key: const ValueKey('mermaid-lightbox-viewer'),
                          transformationController: _txCtrl,
                          minScale: _minScale,
                          maxScale: _maxScale,
                          boundaryMargin: const EdgeInsets.all(600),
                          child: SizedBox(
                            width: viewport.width,
                            height: viewport.height,
                            child: Padding(
                              padding: const EdgeInsets.all(20),
                              child: Center(child: content),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
