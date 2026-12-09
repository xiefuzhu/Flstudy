import 'package:fluent_ui/fluent_ui.dart';

/// 桌面端可拖拽垂直分隔条：
/// - 8px 宽容命中热区，悬停显示列宽调整光标并高亮 2px 强调色竖线；
/// - 拖拽中保持高亮反馈；双击可重置为默认列宽或比例。
class ResizableDivider extends StatefulWidget {
  const ResizableDivider({
    super.key,
    required this.onDragUpdate,
    this.onDragEnd,
    this.onDoubleTap,
    this.hitWidth = 8.0,
    this.showIdleLine = true,
    this.tooltip,
  });

  final void Function(double deltaDx) onDragUpdate;
  final VoidCallback? onDragEnd;
  final VoidCallback? onDoubleTap;
  final double hitWidth;
  final bool showIdleLine;
  final String? tooltip;

  @override
  State<ResizableDivider> createState() => _ResizableDividerState();
}

class _ResizableDividerState extends State<ResizableDivider> {
  bool _hovered = false;
  bool _dragging = false;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final active = _hovered || _dragging;
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    final idleColor = theme.resources.surfaceStrokeColorDefault;

    Widget bar = MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onDoubleTap: widget.onDoubleTap,
        onHorizontalDragStart: (_) {
          if (!_dragging) setState(() => _dragging = true);
        },
        onHorizontalDragUpdate: (d) => widget.onDragUpdate(d.delta.dx),
        onHorizontalDragEnd: (_) {
          if (_dragging) setState(() => _dragging = false);
          widget.onDragEnd?.call();
        },
        onHorizontalDragCancel: () {
          if (_dragging) setState(() => _dragging = false);
          widget.onDragEnd?.call();
        },
        child: SizedBox(
          width: widget.hitWidth,
          child: Center(
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 110),
              curve: Curves.easeOut,
              width: active ? 2.0 : (widget.showIdleLine ? 1.0 : 0.0),
              color: active ? accent : (widget.showIdleLine ? idleColor : Colors.transparent),
            ),
          ),
        ),
      ),
    );

    if (widget.tooltip != null && !_dragging) {
      bar = Tooltip(
        message: widget.tooltip!,
        style: const TooltipThemeData(waitDuration: Duration(milliseconds: 650)),
        child: bar,
      );
    }
    return bar;
  }
}
