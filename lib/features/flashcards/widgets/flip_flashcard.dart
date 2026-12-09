import 'dart:math' as math;

import 'package:fluent_ui/fluent_ui.dart';

/// 支持正反面自由来回翻转的 3D 闪卡组件。
///
/// 通过带透视的 Y 轴 180° 旋转、翻动中点微缩放与动态阴影模拟纸卡翻转手感；
/// 支持在翻转中途连续点击平滑折返，切换新卡时通过 [cardKey] 立即复位正面避免答案闪现。
class FlipFlashcard extends StatefulWidget {
  const FlipFlashcard({
    super.key,
    required this.cardKey,
    required this.isFlipped,
    required this.onToggleFlip,
    required this.front,
    required this.back,
    this.duration = const Duration(milliseconds: 380),
  });

  final String cardKey;
  final bool isFlipped;
  final VoidCallback onToggleFlip;
  final Widget front;
  final Widget back;
  final Duration duration;

  @override
  State<FlipFlashcard> createState() => _FlipFlashcardState();
}

class _FlipFlashcardState extends State<FlipFlashcard> with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _curve;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: widget.duration,
      value: widget.isFlipped ? 1.0 : 0.0,
    );
    _curve = CurvedAnimation(
      parent: _controller,
      curve: Curves.easeInOutCubic,
      reverseCurve: Curves.easeInOutCubic,
    );
  }

  @override
  void didUpdateWidget(covariant FlipFlashcard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.duration != oldWidget.duration) {
      _controller.duration = widget.duration;
    }
    if (widget.cardKey != oldWidget.cardKey) {
      _controller.value = widget.isFlipped ? 1.0 : 0.0;
      return;
    }
    if (widget.isFlipped != oldWidget.isFlipped) {
      if (widget.isFlipped) {
        _controller.forward();
      } else {
        _controller.reverse();
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final res = theme.resources;
    final dark = theme.brightness == Brightness.dark;

    return HoverButton(
      key: const ValueKey('flashcard-flip-surface'),
      onPressed: widget.onToggleFlip,
      cursor: SystemMouseCursors.click,
      builder: (context, states) {
        final hovered = states.isHovered;
        final pressed = states.isPressed;
        final bg = pressed
            ? res.cardBackgroundFillColorSecondary
            : hovered
                ? res.subtleFillColorSecondary
                : theme.cardColor;
        final cardBorder = hovered ? res.controlStrokeColorSecondary : res.cardStrokeColorDefault;

        return FocusBorder(
          focused: states.isFocused,
          child: AnimatedBuilder(
            animation: _curve,
            builder: (context, _) {
              final t = _curve.value;
              final angle = t * math.pi;
              final showBack = angle > math.pi / 2;
              final midProgress = math.sin(angle); // 0 -> 1 -> 0
              final scale = 1.0 - 0.045 * midProgress;
              final shadowOpacity = (dark ? 0.34 : 0.10) + (dark ? 0.18 : 0.09) * midProgress;
              final blurRadius = 10.0 + 14.0 * midProgress;
              final offsetY = 3.0 + 7.0 * midProgress;

              final matrix = Matrix4.identity()
                ..setEntry(3, 2, 0.0012)
                ..rotateY(angle);

              final face = showBack
                  ? Transform(
                      alignment: Alignment.center,
                      transform: Matrix4.rotationY(math.pi),
                      child: widget.back,
                    )
                  : widget.front;

              return Transform.scale(
                scale: scale,
                child: Transform(
                  alignment: Alignment.center,
                  transform: matrix,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: bg,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: showBack ? theme.accentColor.withValues(alpha: dark ? 0.42 : 0.32) : cardBorder,
                        width: showBack ? 1.2 : 1.0,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: shadowOpacity),
                          blurRadius: blurRadius,
                          offset: Offset(0, offsetY),
                        ),
                      ],
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(22),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 248),
                        child: face,
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }
}
