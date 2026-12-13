import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/learning_navigation.dart';
import '../../app/linkified_text.dart';
import '../../app/platform_text_menu.dart';
import '../../app/providers.dart';
import '../sync/sync_controller.dart';
import 'models.dart';
import 'review_controller.dart';
import 'widgets/flip_flashcard.dart';

/// FSRS 闪卡翻面抽背复习页：
/// - 3D 双向翻卡动画，支持随时翻回正面核对题目再翻回背面看答案；
/// - 提供「忘记 / 模糊 / 熟悉」三档评分并实时预览 FSRS 下次复习间隔；
/// - 数据实时落盘本地 SQLite，并由 SyncController 自动同步到云端。
class ReviewPage extends ConsumerStatefulWidget {
  const ReviewPage({super.key, this.deckId, this.includeDeckNew = false});

  final String? deckId;
  final bool includeDeckNew;

  @override
  ConsumerState<ReviewPage> createState() => _ReviewPageState();
}

class _ReviewPageState extends ConsumerState<ReviewPage> {
  final FocusNode _focusNode = FocusNode(debugLabel: 'ReviewPageFocus');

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

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  void _close() {
    ref.read(learningNavProvider.notifier).closeReview();
  }

  void _submitIfReady(ReviewSessionState st, Rating rating) {
    if (!st.hasRevealed || st.finished || st.currentCard == null) return;
    ref.read(reviewControllerProvider.notifier).submit(rating, token: st.currentActionToken);
  }

  static Widget _transitionLayout(Widget? current, List<Widget> previous) => Stack(
    alignment: Alignment.center,
    children: [
      for (final child in previous) IgnorePointer(child: ExcludeSemantics(child: child)),
      ?current,
    ],
  );

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(reviewControllerProvider);
    final ctl = ref.read(reviewControllerProvider.notifier);
    final syncStatus = ref.watch(syncStatusProvider);
    final theme = FluentTheme.of(context);
    final res = theme.resources;
    final pageBg = theme.scaffoldBackgroundColor;
    final chromeBg = res.solidBackgroundFillColorBase;
    final border = res.surfaceStrokeColorDefault;
    final muted = res.textFillColorSecondary;

    void flip() => ctl.toggleFlip(token: st.currentActionToken);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final shortcuts = <ShortcutActivator, VoidCallback>{
      const SingleActivator(LogicalKeyboardKey.space): flip,
      const SingleActivator(LogicalKeyboardKey.digit1): () => _submitIfReady(st, Rating.forgot),
      const SingleActivator(LogicalKeyboardKey.numpad1): () => _submitIfReady(st, Rating.forgot),
      const SingleActivator(LogicalKeyboardKey.digit2): () => _submitIfReady(st, Rating.fuzzy),
      const SingleActivator(LogicalKeyboardKey.numpad2): () => _submitIfReady(st, Rating.fuzzy),
      const SingleActivator(LogicalKeyboardKey.digit3): () => _submitIfReady(st, Rating.familiar),
      const SingleActivator(LogicalKeyboardKey.numpad3): () => _submitIfReady(st, Rating.familiar),
    };

    return CallbackShortcuts(
      bindings: shortcuts,
      child: Focus(
        focusNode: _focusNode,
        autofocus: true,
        child: ColoredBox(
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
                child: Wrap(
                  runSpacing: 6,
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Row(mainAxisSize: MainAxisSize.min, children: [
                    IconButton(
                      icon: const Icon(FluentIcons.back, size: 15),
                      onPressed: _close,
                    ),
                    const SizedBox(width: 6),
                    Text('闪卡抽背', style: theme.typography.bodyStrong?.copyWith(fontSize: 16)),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: res.cardBackgroundFillColorSecondary,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: res.cardStrokeColorDefault),
                      ),
                      child: Text('FSRS', style: theme.typography.caption?.copyWith(fontSize: 11, color: muted)),
                    ),
                    ]),
                    Wrap(spacing: 10, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                    _SyncPill(
                      status: syncStatus,
                      onRetry: syncStatus.isBound && syncStatus.connection != SyncConnectionState.revoked
                          ? () => ref
                              .read(syncControllerProvider)
                              .syncNow(ensureDailyCards: false, includeLibrary: false)
                          : null,
                    ),
                    Text(
                      '剩余 ${st.remainingCount} · 已答 ${st.completedCount}',
                      style: theme.typography.caption?.copyWith(fontSize: 13, color: muted),
                    ),
                    ]),
                  ],
                ),
              ),
              Expanded(
                child: PlatformSelectionArea(
                  child: st.finished || st.currentCard == null
                    ? Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 440),
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(FluentIcons.completed_solid, size: 42, color: res.systemFillColorSuccess),
                                const SizedBox(height: 12),
                                Text(
                                  st.completedCount == 0 ? '当前没有待复习的卡片' : '本轮复习完成',
                                  style: theme.typography.subtitle?.copyWith(fontWeight: FontWeight.w700),
                                ),
                                const SizedBox(height: 8),
                                if (st.completedCount > 0)
                                  Text(
                                    '本次共答 ${st.completedCount} 次（熟悉 ${st.familiarCount} / 模糊 ${st.fuzzyCount} / 忘记 ${st.forgotCount}）',
                                    textAlign: TextAlign.center,
                                    style: theme.typography.body?.copyWith(color: muted),
                                  ),
                                const SizedBox(height: 18),
                                FilledButton(
                                  onPressed: _close,
                                  child: const Text('返回上一页'),
                                ),
                              ],
                            ),
                          ),
                        ),
                      )
                    : Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 660),
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.all(20),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                _PhaseBadge(card: st.currentCard!, state: st.currentState),
                                const SizedBox(height: 12),
                                AnimatedSwitcher(
                                  layoutBuilder: _transitionLayout,
                                  duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 260),
                                  switchInCurve: Curves.easeOutCubic,
                                  switchOutCurve: Curves.easeInCubic,
                                  transitionBuilder: (child, animation) {
                                    final isIncoming = child.key == ValueKey(st.currentActionToken);
                                    final exitDx = switch (st.lastRating) {
                                      Rating.forgot => -0.10,
                                      Rating.fuzzy => 0.0,
                                      Rating.familiar => 0.10,
                                      null => -0.06,
                                    };
                                    final exitDy = st.lastRating == Rating.fuzzy ? -0.06 : 0.0;
                                    final offsetTween = isIncoming
                                        ? Tween<Offset>(begin: const Offset(0.06, 0), end: Offset.zero)
                                        : Tween<Offset>(begin: Offset(exitDx, exitDy), end: Offset.zero);
                                    return FadeTransition(
                                      opacity: animation,
                                      child: SlideTransition(
                                        position: offsetTween.animate(animation),
                                        child: ScaleTransition(
                                          scale: Tween<double>(begin: 0.97, end: 1.0).animate(animation),
                                          child: child,
                                        ),
                                      ),
                                    );
                                  },
                                  child: FlipFlashcard(
                                    key: ValueKey(st.currentActionToken),
                                    cardKey: st.currentActionToken,
                                    duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 380),
                                    isFlipped: st.isFlipped,
                                    onToggleFlip: flip,
                                    front: _CardFrontFace(card: st.currentCard!),
                                    back: _CardBackFace(card: st.currentCard!),
                                  ),
                                ),
                                const SizedBox(height: 16),
                                AnimatedSwitcher(
                                  layoutBuilder: _transitionLayout,
                                  duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 220),
                                  switchInCurve: Curves.easeOutCubic,
                                  switchOutCurve: Curves.easeInCubic,
                                  child: !st.hasRevealed
                                      ? SizedBox(
                                          key: const ValueKey('reveal-action'),
                                          width: double.infinity,
                                          child: FilledButton(
                                            style: const ButtonStyle(
                                              padding: WidgetStatePropertyAll(EdgeInsets.symmetric(vertical: 14)),
                                            ),
                                            onPressed: flip,
                                            child: const Text('翻转查看答案', style: TextStyle(fontSize: 15)),
                                          ),
                                        )
                                      : Column(
                                          key: const ValueKey('rating-actions'),
                                          crossAxisAlignment: CrossAxisAlignment.stretch,
                                          children: [
                                            Row(
                                              mainAxisAlignment: MainAxisAlignment.center,
                                              children: [
                                                HyperlinkButton(
                                                  onPressed: flip,
                                                  child: Row(
                                                    mainAxisSize: MainAxisSize.min,
                                                    children: [
                                                      const Icon(FluentIcons.sync, size: 12),
                                                      const SizedBox(width: 5),
                                                      Text(
                                                        st.isFlipped ? '翻回正面看问题' : '翻到背面看答案',
                                                        style: const TextStyle(fontSize: 12.5),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              ],
                                            ),
                                            const SizedBox(height: 8),
                                            Row(
                                              children: [
                                                Expanded(
                                                  child: _RatingButton(
                                                    key: const ValueKey('rate-forgot'),
                                                    rating: Rating.forgot,
                                                    shortcutHint: '1',
                                                    preview: st.previews[Rating.forgot],
                                                    accentColor: res.systemFillColorCritical,
                                                    onPressed: () => ctl.submit(Rating.forgot, token: st.currentActionToken),
                                                  ),
                                                ),
                                                const SizedBox(width: 10),
                                                Expanded(
                                                  child: _RatingButton(
                                                    key: const ValueKey('rate-fuzzy'),
                                                    rating: Rating.fuzzy,
                                                    shortcutHint: '2',
                                                    preview: st.previews[Rating.fuzzy],
                                                    accentColor: res.systemFillColorCaution,
                                                    onPressed: () => ctl.submit(Rating.fuzzy, token: st.currentActionToken),
                                                  ),
                                                ),
                                                const SizedBox(width: 10),
                                                Expanded(
                                                  child: _RatingButton(
                                                    key: const ValueKey('rate-familiar'),
                                                    rating: Rating.familiar,
                                                    shortcutHint: '3',
                                                    preview: st.previews[Rating.familiar],
                                                    accentColor: res.systemFillColorSuccess,
                                                    filled: true,
                                                    onPressed: () => ctl.submit(Rating.familiar, token: st.currentActionToken),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ],
                                        ),
                                ),
                              ],
                            ),
                          ),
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

class _CardFrontFace extends StatelessWidget {
  const _CardFrontFace({required this.card});

  final Flashcard card;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final muted = theme.resources.textFillColorSecondary;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Text('问题', style: theme.typography.caption?.copyWith(color: muted, fontWeight: FontWeight.w600)),
                const Spacer(),
                Icon(FluentIcons.sync, size: 12, color: muted),
                const SizedBox(width: 4),
                Text('点击翻转', style: theme.typography.caption?.copyWith(color: muted)),
              ],
            ),
            const SizedBox(height: 18),
            LinkifiedText(
              card.front,
              style: theme.typography.subtitle?.copyWith(height: 1.45),
            ),
          ],
        ),
        if (card.tags.isNotEmpty) ...[
          const SizedBox(height: 20),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final t in card.tags) Text('#$t', style: theme.typography.caption?.copyWith(color: muted)),
            ],
          ),
        ],
      ],
    );
  }
}

class _CardBackFace extends StatelessWidget {
  const _CardBackFace({required this.card});

  final Flashcard card;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final muted = theme.resources.textFillColorSecondary;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text('答案', style: theme.typography.caption?.copyWith(color: theme.accentColor, fontWeight: FontWeight.w600)),
            const Spacer(),
            Icon(FluentIcons.sync, size: 12, color: muted),
            const SizedBox(width: 4),
            Text('点击翻回正面', style: theme.typography.caption?.copyWith(color: muted)),
          ],
        ),
        const SizedBox(height: 14),
        LinkifiedText(
          card.back,
          style: theme.typography.bodyLarge?.copyWith(fontSize: 15.5, height: 1.65),
        ),
        const SizedBox(height: 18),
        const Divider(style: DividerThemeData(horizontalMargin: EdgeInsets.zero)),
        const SizedBox(height: 10),
        Text(
          '原问题：${card.front}',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: theme.typography.caption?.copyWith(color: muted, height: 1.4),
        ),
        if (card.tags.isNotEmpty) ...[
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              for (final t in card.tags) Text('#$t', style: theme.typography.caption?.copyWith(color: muted)),
            ],
          ),
        ],
      ],
    );
  }
}

class _RatingButton extends StatelessWidget {
  const _RatingButton({
    super.key,
    required this.rating,
    required this.shortcutHint,
    required this.preview,
    required this.accentColor,
    required this.onPressed,
    this.filled = false,
  });

  final Rating rating;
  final String shortcutHint;
  final SchedulerDecision? preview;
  final Color accentColor;
  final VoidCallback onPressed;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final muted = theme.resources.textFillColorSecondary;
    final subText = preview == null
        ? ''
        : formatIntervalPreview(preview!.interval, reinsertInSession: preview!.reinsertInSession);

    final compact = MediaQuery.sizeOf(context).width < 570;
    final child = Column(
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                color: filled ? Colors.white.withValues(alpha: 0.9) : accentColor,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              rating.label,
              style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
            ),
          ],
        ),
        if (subText.isNotEmpty) ...[
          const SizedBox(height: 3),
          SizedBox(
            height: compact ? MediaQuery.textScalerOf(context).scale(11.5) * 2.8 : null,
            child: Center(
              child: Text(
                compact ? subText.replaceFirst(' · ', '\n') : subText,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  color: filled ? Colors.white.withValues(alpha: 0.85) : muted,
                ),
              ),
            ),
          ),
        ],
      ],
    );

    const style = ButtonStyle(
      padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 10, vertical: 11)),
    );

    return Tooltip(
      message: '${rating.label}（快捷键 $shortcutHint）',
      child: filled
          ? FilledButton(style: style, onPressed: onPressed, child: child)
          : Button(
              style: style.copyWith(
                shape: WidgetStatePropertyAll(
                  RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(5),
                    side: BorderSide(color: accentColor.withValues(alpha: 0.45)),
                  ),
                ),
              ),
              onPressed: onPressed,
              child: child,
            ),
    );
  }
}

class _SyncPill extends StatelessWidget {
  const _SyncPill({required this.status, this.onRetry});

  final SyncStatus status;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final res = theme.resources;
    final muted = res.textFillColorSecondary;

    final (String text, Color dotColor, String? tip) = !status.isBound
        ? ('仅本地存储', muted, null)
        : status.connection == SyncConnectionState.error
            ? (
                status.pendingCount > 0
                    ? '等待自动重试 · 待同步 ${status.pendingCount}'
                    : '同步异常 · 等待重试',
                res.systemFillColorCritical,
                '${status.lastError ?? '网络连接异常'}\n系统会自动退避重试，点击可立即同步',
              )
            : status.pendingCount > 0
                ? (
                    '本地已存 · 待同步 ${status.pendingCount}',
                    res.systemFillColorCaution,
                    '点击立即推送待同步记录',
                  )
                : status.connection == SyncConnectionState.connected
                    ? ('已同步云端', res.systemFillColorSuccess, '点击立即检查云端更新')
                    : status.connection == SyncConnectionState.syncing
                        ? ('云端同步中', theme.accentColor, null)
                        : ('本地已存 · ${status.connection.label}', muted, '点击立即同步');

    final row = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Text(text, style: theme.typography.caption?.copyWith(fontSize: 12, color: muted)),
      ],
    );

    final interactive = onRetry == null
        ? row
        : MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onRetry,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: row,
              ),
            ),
          );

    return tip == null ? interactive : Tooltip(message: tip, child: interactive);
  }
}

class _PhaseBadge extends StatelessWidget {
  const _PhaseBadge({required this.card, required this.state});

  final Flashcard card;
  final CardReviewState? state;

  @override
  Widget build(BuildContext context) {
    final muted = FluentTheme.of(context).resources.textFillColorSecondary;
    final fsrsState = state?.effectiveFsrsState ?? FsrsState.newCard;
    final basePhase = switch (fsrsState) {
      FsrsState.newCard => '新卡 · FSRS 初次学习',
      FsrsState.learning => '学习中 · 本轮巩固',
      FsrsState.relearning => '重学中 · 遗忘巩固',
      FsrsState.review => '间隔复习 · 连续 ${state?.streak ?? 0} 次',
    };
    final metrics = (state != null && state!.hasFsrsData)
        ? ' · 稳定度 ${state!.fsrsStability!.toStringAsFixed(1)}天 · 难度 ${state!.fsrsDifficulty!.toStringAsFixed(1)}'
        : '';
    final sourceText = switch (card.source) {
      'daily' => '每日新卡',
      'code_review' => '代码审查追加卡',
      'import' => '旧库迁入',
      _ => '自建卡片',
    };
    return Row(
      children: [
        Expanded(
          child: Text(
            '$basePhase$metrics',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12.5, color: muted),
          ),
        ),
        const SizedBox(width: 8),
        Text(sourceText, style: TextStyle(fontSize: 12.5, color: muted)),
      ],
    );
  }
}
