import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';

/// 桌面端可拖拽垂直分隔条：
/// - 8px 宽容命中热区，悬停显示列宽调整光标并高亮 2px 强调色竖线；
/// - 基于原始 [Listener] 指针路由，零手势竞技场延迟，不被相邻 SelectionArea 抢占，
///   且拖拽全程保持固定组件树结构避免中断；
/// - 双击可重置为默认列宽或比例。
class ResizableDivider extends StatefulWidget {
  const ResizableDivider({
    super.key,
    required this.onDragUpdate,
    this.onDragStart,
    this.onDragEnd,
    this.onDoubleTap,
    this.hitWidth = 8.0,
    this.showIdleLine = true,
    this.tooltip,
  });

  final void Function(double deltaDx) onDragUpdate;
  final VoidCallback? onDragStart;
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
  int? _activePointer;
  double _dragDistance = 0;
  bool _dragNotified = false;
  DateTime? _lastTapUpAt;

  bool get _dragging => _activePointer != null;

  void _handlePointerDown(PointerDownEvent event) {
    if (_activePointer != null) return;
    if (event.kind == PointerDeviceKind.mouse && (event.buttons & kPrimaryMouseButton) == 0) {
      return;
    }
    setState(() {
      _activePointer = event.pointer;
      _dragDistance = 0;
      _dragNotified = false;
    });
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (_activePointer != event.pointer) return;
    final dx = event.delta.dx;
    _dragDistance += dx.abs() + event.delta.dy.abs();
    if (!_dragNotified && dx != 0) {
      _dragNotified = true;
      widget.onDragStart?.call();
    }
    if (dx != 0) {
      widget.onDragUpdate(dx);
    }
  }

  void _finishPointer(int pointer, {required bool cancelled}) {
    if (_activePointer != pointer) return;
    final wasDragging = _dragNotified;
    final wasTap = !cancelled && _dragDistance < 4.0;
    setState(() {
      _activePointer = null;
      _dragDistance = 0;
      _dragNotified = false;
    });
    if (wasDragging) {
      widget.onDragEnd?.call();
      _lastTapUpAt = null;
      return;
    }
    if (wasTap && widget.onDoubleTap != null) {
      final now = DateTime.now();
      if (_lastTapUpAt != null && now.difference(_lastTapUpAt!) <= const Duration(milliseconds: 350)) {
        _lastTapUpAt = null;
        widget.onDoubleTap!();
      } else {
        _lastTapUpAt = now;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final active = _hovered || _dragging;
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    final idleColor = theme.resources.surfaceStrokeColorDefault;

    Widget visual = SizedBox(
      width: widget.hitWidth,
      child: Center(
        child: Container(
          width: active ? 2.0 : (widget.showIdleLine ? 1.0 : 0.0),
          color: active ? accent : (widget.showIdleLine ? idleColor : Colors.transparent),
        ),
      ),
    );

    // 始终保留在 Listener 内部，避免因拖拽状态切换增删外层 Tooltip 导致手势中断
    if (widget.tooltip != null) {
      visual = Tooltip(
        message: widget.tooltip!,
        style: const TooltipThemeData(waitDuration: Duration(milliseconds: 650)),
        child: visual,
      );
    }

    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: _handlePointerDown,
        onPointerMove: _handlePointerMove,
        onPointerUp: (e) => _finishPointer(e.pointer, cancelled: false),
        onPointerCancel: (e) => _finishPointer(e.pointer, cancelled: true),
        child: visual,
      ),
    );
  }
}
