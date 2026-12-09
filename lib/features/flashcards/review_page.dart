import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/learning_navigation.dart';
import 'models.dart';
import 'review_controller.dart';

/// 翻面抽背复习页：展示卡片正面/背面、当前排程阶段，以及「忘记 / 记住」答题按钮。
class ReviewPage extends ConsumerStatefulWidget {
  const ReviewPage({super.key, this.deckId, this.includeDeckNew = false});

  final String? deckId;
  final bool includeDeckNew;

  @override
  ConsumerState<ReviewPage> createState() => _ReviewPageState();
}

class _ReviewPageState extends ConsumerState<ReviewPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        ref.read(reviewControllerProvider.notifier).start(
              deckId: widget.deckId,
              includeDeckNew: widget.includeDeckNew,
            );
      }
    });
  }

  void _close() {
    ref.read(reviewControllerProvider.notifier).endSession();
    ref.read(learningNavProvider.notifier).closeReview();
  }

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(reviewControllerProvider);
    final ctl = ref.read(reviewControllerProvider.notifier);
    final theme = FluentTheme.of(context);
    final res = theme.resources;
    final pageBg = theme.scaffoldBackgroundColor;
    final chromeBg = res.solidBackgroundFillColorBase;
    final border = res.surfaceStrokeColorDefault;
    final muted = res.textFillColorSecondary;

    return ColoredBox(
      color: pageBg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: chromeBg,
              border: Border(bottom: BorderSide(color: border)),
            ),
            child: Row(
              children: [
                IconButton(
                  icon: const Icon(FluentIcons.back, size: 15),
                  onPressed: _close,
                ),
                const SizedBox(width: 6),
                Text('闪卡抽背', style: theme.typography.bodyStrong?.copyWith(fontSize: 16)),
                const Spacer(),
                Text(
                  '剩余 ${st.remainingCount} · 已答 ${st.completedCount}',
                  style: theme.typography.caption?.copyWith(fontSize: 13, color: muted),
                ),
              ],
            ),
          ),
          Expanded(
            child: st.finished || st.currentCard == null
                ? Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 420),
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(FluentIcons.completed_solid, size: 40, color: res.systemFillColorSuccess),
                            const SizedBox(height: 12),
                            Text(
                              st.completedCount == 0 ? '当前没有待复习的卡片' : '本轮复习完成',
                              style: theme.typography.subtitle?.copyWith(fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: 8),
                            if (st.completedCount > 0)
                              Text(
                                '本次共答 ${st.completedCount} 次（记住 ${st.rememberedCount} / 忘记 ${st.forgotCount}）',
                                style: theme.typography.body?.copyWith(color: muted),
                              ),
                            const SizedBox(height: 18),
                            FilledButton(
                              onPressed: _close,
                              child: const Text('返回闪卡'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  )
                : Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 640),
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(20),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            _PhaseBadge(card: st.currentCard!, state: st.currentState),
                            const SizedBox(height: 12),
                            HoverButton(
                              onPressed: st.revealed ? null : ctl.reveal,
                              cursor: st.revealed ? SystemMouseCursors.basic : SystemMouseCursors.click,
                              builder: (context, states) {
                                final bg = !st.revealed && states.isPressed
                                    ? res.cardBackgroundFillColorSecondary
                                    : !st.revealed && states.isHovered
                                        ? res.subtleFillColorSecondary
                                        : theme.cardColor;
                                final cardBorder = !st.revealed && states.isHovered
                                    ? res.controlStrokeColorSecondary
                                    : res.cardStrokeColorDefault;
                                return FocusBorder(
                                  focused: states.isFocused,
                                  child: Card(
                                    padding: const EdgeInsets.all(22),
                                    borderRadius: BorderRadius.circular(8),
                                    backgroundColor: bg,
                                    borderColor: cardBorder,
                                    child: ConstrainedBox(
                                      constraints: const BoxConstraints(minHeight: 176),
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.stretch,
                                        children: [
                                          Text('问题', style: theme.typography.caption?.copyWith(color: muted)),
                                          const SizedBox(height: 8),
                                          Text(
                                            st.currentCard!.front,
                                            style: theme.typography.subtitle?.copyWith(height: 1.4),
                                          ),
                                          if (st.revealed) ...[
                                            const SizedBox(height: 18),
                                            const Divider(style: DividerThemeData(horizontalMargin: EdgeInsets.zero)),
                                            const SizedBox(height: 16),
                                            Text('答案', style: theme.typography.caption?.copyWith(color: muted)),
                                            const SizedBox(height: 8),
                                            Text(
                                              st.currentCard!.back,
                                              style: theme.typography.bodyLarge?.copyWith(fontSize: 15.5, height: 1.6),
                                            ),
                                            if (st.currentCard!.tags.isNotEmpty) ...[
                                              const SizedBox(height: 14),
                                              Wrap(
                                                spacing: 6,
                                                children: [
                                                  for (final t in st.currentCard!.tags)
                                                    Text('#$t', style: theme.typography.caption?.copyWith(color: muted)),
                                                ],
                                              ),
                                            ],
                                          ],
                                        ],
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                            const SizedBox(height: 18),
                            if (!st.revealed)
                              FilledButton(
                                style: const ButtonStyle(
                                  padding: WidgetStatePropertyAll(EdgeInsets.symmetric(vertical: 14)),
                                ),
                                onPressed: ctl.reveal,
                                child: const Text('显示答案', style: TextStyle(fontSize: 15)),
                              )
                            else
                              Row(
                                children: [
                                  Expanded(
                                    child: Button(
                                      style: const ButtonStyle(
                                        padding: WidgetStatePropertyAll(EdgeInsets.symmetric(vertical: 14)),
                                      ),
                                      onPressed: () => ctl.submit(Rating.forgot),
                                      child: const Text('忘记 · 重新巩固', style: TextStyle(fontSize: 14.5)),
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: FilledButton(
                                      style: const ButtonStyle(
                                        padding: WidgetStatePropertyAll(EdgeInsets.symmetric(vertical: 14)),
                                      ),
                                      onPressed: () => ctl.submit(Rating.remembered),
                                      child: const Text('记住', style: TextStyle(fontSize: 14.5)),
                                    ),
                                  ),
                                ],
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class _PhaseBadge extends StatelessWidget {
  const _PhaseBadge({required this.card, required this.state});

  final Flashcard card;
  final CardReviewState? state;

  @override
  Widget build(BuildContext context) {
    final muted = FluentTheme.of(context).resources.textFillColorSecondary;
    final phaseText = state == null
        ? '新卡（今日需记住 $kDailyLearningReps 次）'
        : state!.learningRemaining > 0
            ? '学习中 · 剩余 ${state!.learningRemaining} 次'
            : '间隔复习 · 连续 ${state!.streak} 次';
    final sourceText = switch (card.source) {
      'daily' => '每日新卡',
      'code_review' => '代码审查追加卡',
      'import' => '旧库迁入',
      _ => '自建卡片',
    };
    return Row(
      children: [
        Text(phaseText, style: TextStyle(fontSize: 12.5, color: muted)),
        const Spacer(),
        Text(sourceText, style: TextStyle(fontSize: 12.5, color: muted)),
      ],
    );
  }
}
