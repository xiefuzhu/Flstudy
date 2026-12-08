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
    final dark = theme.brightness == Brightness.dark;
    final pageBg = dark ? const Color(0xFF1B1C1F) : const Color(0xFFF7F8FA);
    final cardBg = dark ? const Color(0xFF26282C) : const Color(0xFFFFFFFF);
    final border = dark ? const Color(0xFF383B42) : const Color(0xFFE5E7EB);
    final muted = dark ? const Color(0xFF9CA3AF) : const Color(0xFF6B7280);

    return ColoredBox(
      color: pageBg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: cardBg,
              border: Border(bottom: BorderSide(color: border)),
            ),
            child: Row(
              children: [
                IconButton(
                  icon: const Icon(FluentIcons.back, size: 15),
                  onPressed: _close,
                ),
                const SizedBox(width: 6),
                const Text('闪卡抽背', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                const Spacer(),
                Text(
                  '剩余 ${st.remainingCount} · 已答 ${st.completedCount}',
                  style: TextStyle(fontSize: 13, color: muted),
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
                            const Icon(FluentIcons.completed_solid, size: 40, color: Color(0xFF16A34A)),
                            const SizedBox(height: 12),
                            Text(
                              st.completedCount == 0 ? '当前没有待复习的卡片' : '本轮复习完成',
                              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: 8),
                            if (st.completedCount > 0)
                              Text(
                                '本次共答 ${st.completedCount} 次（记住 ${st.rememberedCount} / 忘记 ${st.forgotCount}）',
                                style: TextStyle(fontSize: 13.5, color: muted),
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
                            GestureDetector(
                              onTap: st.revealed ? null : ctl.reveal,
                              child: Container(
                                constraints: const BoxConstraints(minHeight: 220),
                                padding: const EdgeInsets.all(22),
                                decoration: BoxDecoration(
                                  color: cardBg,
                                  borderRadius: BorderRadius.circular(18),
                                  border: Border.all(color: border),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    Text('问题', style: TextStyle(fontSize: 12, color: muted)),
                                    const SizedBox(height: 8),
                                    Text(
                                      st.currentCard!.front,
                                      style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w600, height: 1.4),
                                    ),
                                    if (st.revealed) ...[
                                      const SizedBox(height: 18),
                                      Container(height: 1, color: border),
                                      const SizedBox(height: 16),
                                      Text('答案', style: TextStyle(fontSize: 12, color: muted)),
                                      const SizedBox(height: 8),
                                      Text(
                                        st.currentCard!.back,
                                        style: const TextStyle(fontSize: 15.5, height: 1.6),
                                      ),
                                      if (st.currentCard!.tags.isNotEmpty) ...[
                                        const SizedBox(height: 14),
                                        Wrap(
                                          spacing: 6,
                                          children: [
                                            for (final t in st.currentCard!.tags)
                                              Text('#$t', style: TextStyle(fontSize: 12, color: muted)),
                                          ],
                                        ),
                                      ],
                                    ],
                                  ],
                                ),
                              ),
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
