import 'dart:ui' show lerpDouble;

import 'package:fluent_ui/fluent_ui.dart';

/// Windows 11 (WinUI 3) 风格的连通式导航指示器容器。
///
/// 在容器坐标系内通过单条圆角胶囊（CustomPaint）实现真正的跨项弹性滑动：
/// - 前沿先加速冲向目标项，后沿稍晚跟上收拢，形成 WinUI 3 原生“拉伸滑行”手感；
/// - 动画中途连点其他项时，从当前实时位置无缝转向，不卡顿、不瞬移；
/// - 按住当前已选项时胶囊轻微缩短，松手回弹；
/// - 布局尺寸或同级展开状态变化时，自动重新对齐目标项坐标。
class FluentNavTrack<T extends Object> extends StatefulWidget {
  const FluentNavTrack({
    super.key,
    required this.selectedKey,
    required this.axis,
    required this.child,
    this.color,
    this.thickness = 3.0,
    this.indicatorLength,
    this.edgeInset = 2.0,
    this.duration = const Duration(milliseconds: 240),
  });

  /// 当前选中项的唯一标识；为 null 时隐藏指示条。
  final T? selectedKey;

  /// [Axis.vertical] 用于左侧垂直导航栏；[Axis.horizontal] 用于顶部水平选项卡栏。
  final Axis axis;

  final Widget child;

  /// 指示条颜色；默认使用当前主题的强调色。
  final Color? color;

  /// 指示条粗细（垂直栏为宽度，水平栏为高度），WinUI 3 标准为 3px。
  final double thickness;

  /// 指示条静止长度；默认垂直 16px，水平 22px。
  final double? indicatorLength;

  /// 垂直栏距目标项左缘的内边距，或水平栏距目标项底缘的内边距。
  final double edgeInset;

  /// 跨项滑动时长。
  final Duration duration;

  @override
  State<FluentNavTrack<T>> createState() => _FluentNavTrackState<T>();
}

class _FluentNavTrackState<T extends Object> extends State<FluentNavTrack<T>>
    with TickerProviderStateMixin {
  final GlobalKey _stackKey = GlobalKey();
  final Map<T, BuildContext> _targets = <T, BuildContext>{};

  late final AnimationController _slideCtrl;
  late final AnimationController _pressCtrl;
  late final AnimationController _fadeCtrl;

  // 当前动画的起止状态（均在 _stackKey 局部坐标系下）
  _PillSpan? _fromSpan;
  _PillSpan? _toSpan;
  T? _lastSelectedKey;
  bool _syncScheduled = false;

  double get _defaultLength => widget.indicatorLength ?? (widget.axis == Axis.vertical ? 16.0 : 22.0);

  @override
  void initState() {
    super.initState();
    _slideCtrl = AnimationController(vsync: this, duration: widget.duration, value: 1.0);
    _pressCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 100),
      value: 0.0,
    );
    _fadeCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 140),
      value: widget.selectedKey == null ? 0.0 : 1.0,
    );
    _lastSelectedKey = widget.selectedKey;
    _scheduleSync(animate: false);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 监听 MediaQuery（如基础字号/缩放变化）后重新同步指示条坐标
    MediaQuery.textScalerOf(context);
    if (widget.selectedKey != null) {
      _scheduleSync(animate: false);
    }
  }

  @override
  void didUpdateWidget(covariant FluentNavTrack<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.duration != oldWidget.duration) {
      _slideCtrl.duration = widget.duration;
    }

    final selectionChanged = widget.selectedKey != _lastSelectedKey;
    if (selectionChanged) {
      _lastSelectedKey = widget.selectedKey;
      // 切换选项时重置按压缩放
      if (_pressCtrl.value > 0) {
        _pressCtrl.animateBack(0.0, curve: Curves.easeOut);
      }
      if (widget.selectedKey == null) {
        _fadeCtrl.reverse();
      } else {
        if (_fadeCtrl.value < 1.0) _fadeCtrl.forward();
        _scheduleSync(animate: true);
      }
    } else if (widget.selectedKey != null && _toSpan == null) {
      // 尚未完成初次坐标测量时再调度一次
      _scheduleSync(animate: false);
    }
  }

  @override
  void dispose() {
    _slideCtrl.dispose();
    _pressCtrl.dispose();
    _fadeCtrl.dispose();
    _targets.clear();
    super.dispose();
  }

  void _register(T key, BuildContext ctx) {
    _targets[key] = ctx;
    if (key == widget.selectedKey && _toSpan == null) {
      _scheduleSync(animate: false);
    }
  }

  void _unregister(T key, BuildContext ctx) {
    if (_targets[key] == ctx) {
      _targets.remove(key);
    }
  }

  void _setPressed(T key, bool pressed) {
    if (key != widget.selectedKey) return;
    if (pressed) {
      _pressCtrl.forward();
    } else {
      _pressCtrl.reverse();
    }
  }

  bool _pendingAnimate = false;

  void _scheduleSync({required bool animate}) {
    if (animate) _pendingAnimate = true;
    if (_syncScheduled) return;
    _syncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncScheduled = false;
      final shouldAnimate = _pendingAnimate;
      _pendingAnimate = false;
      if (!mounted) return;
      _syncToSelected(animate: shouldAnimate);
    });
  }

  _PillSpan? _measureSpan(T key) {
    final stackBox = _stackKey.currentContext?.findRenderObject() as RenderBox?;
    final targetCtx = _targets[key];
    if (stackBox == null || !stackBox.attached || targetCtx == null || !targetCtx.mounted) {
      return null;
    }
    final targetBox = targetCtx.findRenderObject() as RenderBox?;
    if (targetBox == null || !targetBox.attached || !targetBox.hasSize) {
      return null;
    }
    final offset = targetBox.localToGlobal(Offset.zero, ancestor: stackBox);
    final size = targetBox.size;
    if (size.width <= 0 || size.height <= 0) return null;

    if (widget.axis == Axis.vertical) {
      final len = _defaultLength.clamp(6.0, (size.height - 6.0).clamp(6.0, double.infinity));
      final centerY = offset.dy + size.height / 2;
      return _PillSpan(
        start: centerY - len / 2,
        end: centerY + len / 2,
        cross: offset.dx + widget.edgeInset,
      );
    } else {
      final len = _defaultLength.clamp(8.0, (size.width - 12.0).clamp(8.0, double.infinity));
      final centerX = offset.dx + size.width / 2;
      return _PillSpan(
        start: centerX - len / 2,
        end: centerX + len / 2,
        cross: offset.dy + size.height - widget.thickness - widget.edgeInset,
      );
    }
  }

  _PillSpan? _currentInterpolatedSpan() {
    final to = _toSpan;
    if (to == null) return null;
    final from = _fromSpan ?? to;
    final t = _slideCtrl.value;
    if (t >= 1.0) return to;

    const frontCurve = Cubic(0.1, 0.9, 0.2, 1.0);
    const backCurve = Interval(0.22, 1.0, curve: Curves.easeInOutCubic);

    final movingForward = (to.start + to.end) >= (from.start + from.end);
    final frontT = frontCurve.transform(t);
    final backT = backCurve.transform(t);

    final double curStart;
    final double curEnd;
    if (movingForward) {
      curStart = lerpDouble(from.start, to.start, backT)!;
      curEnd = lerpDouble(from.end, to.end, frontT)!;
    } else {
      curStart = lerpDouble(from.start, to.start, frontT)!;
      curEnd = lerpDouble(from.end, to.end, backT)!;
    }
    final curCross = lerpDouble(from.cross, to.cross, frontT)!;
    return _PillSpan(start: curStart, end: curEnd, cross: curCross);
  }

  void _syncToSelected({required bool animate}) {
    final key = widget.selectedKey;
    if (key == null) return;
    final measured = _measureSpan(key);
    if (measured == null) return;

    if (!animate || _toSpan == null) {
      // 首次挂载或仅因布局微调同步坐标；若坐标无变化则不触发冗余 setState
      final prevTo = _toSpan;
      if (prevTo != null &&
          !_slideCtrl.isAnimating &&
          (prevTo.start - measured.start).abs() < 0.25 &&
          (prevTo.end - measured.end).abs() < 0.25 &&
          (prevTo.cross - measured.cross).abs() < 0.25) {
        return;
      }
      if (_slideCtrl.isAnimating && _toSpan != null) {
        _toSpan = measured;
      } else {
        _fromSpan = measured;
        _toSpan = measured;
        _slideCtrl.value = 1.0;
      }
      if (mounted) setState(() {});
      return;
    }

    // 捕获当前视觉上的实时胶囊位置作为新起点（支持动画中途连点无缝重定向）
    final current = _currentInterpolatedSpan() ?? _toSpan!;
    if ((current.start - measured.start).abs() < 0.5 &&
        (current.end - measured.end).abs() < 0.5 &&
        (current.cross - measured.cross).abs() < 0.5) {
      _fromSpan = measured;
      _toSpan = measured;
      _slideCtrl.value = 1.0;
      if (mounted) setState(() {});
      return;
    }

    _fromSpan = current;
    _toSpan = measured;
    _slideCtrl.forward(from: 0.0);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final color = widget.color ?? theme.accentColor.defaultBrushFor(theme.brightness);

    return _FluentNavTrackScope<T>(
      register: _register,
      unregister: _unregister,
      setPressed: _setPressed,
      child: NotificationListener<SizeChangedLayoutNotification>(
        onNotification: (_) {
          if (widget.selectedKey != null) {
            _scheduleSync(animate: false);
          }
          return false;
        },
        child: SizeChangedLayoutNotifier(
          child: Stack(
            key: _stackKey,
            clipBehavior: Clip.none,
            children: [
              widget.child,
              Positioned.fill(
                child: IgnorePointer(
                  child: CustomPaint(
                    painter: _FluentNavPillPainter(
                      repaint: Listenable.merge([_slideCtrl, _pressCtrl, _fadeCtrl]),
                      axis: widget.axis,
                      thickness: widget.thickness,
                      color: color,
                      spanProvider: _currentInterpolatedSpan,
                      pressProgress: () => Curves.easeOut.transform(_pressCtrl.value),
                      opacityProvider: () => _fadeCtrl.value,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FluentNavTrackScope<T extends Object> extends InheritedWidget {
  const _FluentNavTrackScope({
    required this.register,
    required this.unregister,
    required this.setPressed,
    required super.child,
  });

  final void Function(T key, BuildContext ctx) register;
  final void Function(T key, BuildContext ctx) unregister;
  final void Function(T key, bool pressed) setPressed;

  static _FluentNavTrackScope<T>? maybeOf<T extends Object>(BuildContext context) {
    return context.getInheritedWidgetOfExactType<_FluentNavTrackScope<T>>();
  }

  @override
  bool updateShouldNotify(covariant _FluentNavTrackScope<T> oldWidget) => false;
}

/// 将单个导航项注册到上层 [FluentNavTrack]，供其测量位置与监听按压微缩。
class FluentNavTarget<T extends Object> extends StatefulWidget {
  const FluentNavTarget({
    super.key,
    required this.navKey,
    required this.child,
  });

  final T navKey;
  final Widget child;

  /// 通知上层 [FluentNavTrack] 当前项是否处于按压态。
  static void setPressed<T extends Object>(BuildContext context, T navKey, bool pressed) {
    _FluentNavTrackScope.maybeOf<T>(context)?.setPressed(navKey, pressed);
  }

  @override
  State<FluentNavTarget<T>> createState() => _FluentNavTargetState<T>();
}

class _FluentNavTargetState<T extends Object> extends State<FluentNavTarget<T>> {
  _FluentNavTrackScope<T>? _scope;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextScope = _FluentNavTrackScope.maybeOf<T>(context);
    if (_scope != nextScope) {
      _scope?.unregister(widget.navKey, context);
      _scope = nextScope;
      _scope?.register(widget.navKey, context);
    }
  }

  @override
  void didUpdateWidget(covariant FluentNavTarget<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.navKey != widget.navKey) {
      _scope?.unregister(oldWidget.navKey, context);
      _scope?.register(widget.navKey, context);
    } else {
      _scope?.register(widget.navKey, context);
    }
  }

  @override
  void dispose() {
    _scope?.unregister(widget.navKey, context);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _PillSpan {
  const _PillSpan({
    required this.start,
    required this.end,
    required this.cross,
  });

  final double start;
  final double end;
  final double cross;
}

class _FluentNavPillPainter extends CustomPainter {
  _FluentNavPillPainter({
    required super.repaint,
    required this.axis,
    required this.thickness,
    required this.color,
    required this.spanProvider,
    required this.pressProgress,
    required this.opacityProvider,
  });

  final Axis axis;
  final double thickness;
  final Color color;
  final _PillSpan? Function() spanProvider;
  final double Function() pressProgress;
  final double Function() opacityProvider;

  @override
  void paint(Canvas canvas, Size size) {
    final opacity = opacityProvider();
    if (opacity <= 0.001) return;

    final span = spanProvider();
    if (span == null) return;

    final rawLength = (span.end - span.start).abs();
    if (rawLength <= 0.5) return;

    // 按住已选项时向中心微缩 35%（WinUI 3 原生按压反馈）
    final shrink = rawLength * 0.35 * pressProgress();
    final start = span.start + shrink / 2;
    final end = span.end - shrink / 2;
    if (end <= start) return;

    final Rect rect;
    if (axis == Axis.vertical) {
      rect = Rect.fromLTRB(span.cross, start, span.cross + thickness, end);
    } else {
      rect = Rect.fromLTRB(start, span.cross, end, span.cross + thickness);
    }

    final paint = Paint()
      ..color = color.withValues(alpha: color.a * opacity)
      ..isAntiAlias = true;

    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(thickness / 2)),
      paint,
    );
  }

  @override
  bool shouldRepaint(covariant _FluentNavPillPainter oldDelegate) {
    return oldDelegate.axis != axis ||
        oldDelegate.thickness != thickness ||
        oldDelegate.color != color;
  }
}

/// 具备 WinUI 3 悬停/按压/选中底色与按压蓝条反馈的导航交互外壳。
class FluentNavItemSurface<T extends Object> extends StatefulWidget {
  const FluentNavItemSurface({
    super.key,
    required this.navKey,
    required this.selected,
    required this.onTap,
    required this.builder,
    this.borderRadius = 4.0,
    this.showSelectedBackground = true,
    this.tooltip,
  });

  final T navKey;
  final bool selected;
  final VoidCallback onTap;
  final Widget Function(BuildContext context, Set<WidgetState> states, Color bgColor) builder;
  final double borderRadius;
  final bool showSelectedBackground;
  final String? tooltip;

  @override
  State<FluentNavItemSurface<T>> createState() => _FluentNavItemSurfaceState<T>();
}

class _FluentNavItemSurfaceState<T extends Object> extends State<FluentNavItemSurface<T>> {
  bool _wasPressed = false;

  void _syncPress(BuildContext context, bool pressed) {
    if (_wasPressed == pressed) return;
    _wasPressed = pressed;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        FluentNavTarget.setPressed<T>(context, widget.navKey, pressed);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final res = FluentTheme.of(context).resources;

    Widget content = HoverButton(
      onPressed: widget.onTap,
      cursor: SystemMouseCursors.click,
      builder: (context, states) {
        _syncPress(context, states.isPressed);
        final bg = states.isPressed
            ? res.subtleFillColorTertiary
            : ((widget.selected && widget.showSelectedBackground) || states.isHovered)
                ? res.subtleFillColorSecondary
                : Colors.transparent;
        return FocusBorder(
          focused: states.isFocused,
          renderOutside: false,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 100),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(widget.borderRadius),
            ),
            child: widget.builder(context, states, bg),
          ),
        );
      },
    );

    if (widget.tooltip != null && widget.tooltip!.isNotEmpty) {
      content = Tooltip(message: widget.tooltip!, child: content);
    }

    return FluentNavTarget<T>(
      navKey: widget.navKey,
      child: content,
    );
  }
}
