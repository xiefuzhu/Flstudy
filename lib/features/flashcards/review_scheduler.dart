import 'dart:math' as math;

import '../../core/learning_day.dart';
import 'models.dart';

/// 纯逻辑复习排程器，移植自 mc00Flash `DefaultReviewScheduler`。
///
/// 规则不变：新卡/遗忘卡同一学习日记住 4 次后毕业；学习中「忘记」重置为 4 次；跨过换日点的
/// 学习中卡片回到 4 次；毕业后按 1、3、7、14、30 天间隔复习，忘记则 streak 归零、lapse+1 并重新学习。
/// 差异：换日改用 [learningDayKey]（固定上海时间 04:00），不再依赖设备时区。
class ReviewScheduler {
  const ReviewScheduler();

  int logicalDayKey(DateTime now) => learningDayKey(now);

  DateTime logicalDayStart(DateTime now) => learningDayStart(now);

  int computeNextDueAtMs(DateTime now, int intervalDays) => learningDueAtMs(now, intervalDays);

  CardReviewState normalizeForToday(CardReviewState state, DateTime now) {
    final todayKey = logicalDayKey(now);
    if (state.learningRemaining > 0 && state.learningDayKey != todayKey) {
      return state.copyWith(
        learningRemaining: kDailyLearningReps,
        learningDayKey: todayKey,
        dueAtMs: logicalDayStart(now).millisecondsSinceEpoch,
      );
    }
    return state;
  }

  SchedulerDecision applyRating({
    required String cardId,
    required CardReviewState? currentState,
    required Rating rating,
    required DateTime now,
  }) {
    final todayKey = logicalDayKey(now);
    final todayStartMs = logicalDayStart(now).millisecondsSinceEpoch;
    final nowMs = now.millisecondsSinceEpoch;

    if (currentState == null) {
      final nextRemaining = rating == Rating.remembered ? kDailyLearningReps - 1 : kDailyLearningReps;
      return SchedulerDecision(
        phaseBefore: ReviewPhase.newCard,
        nextState: CardReviewState(
          cardId: cardId,
          streak: 0,
          intervalDays: 0,
          dueAtMs: todayStartMs,
          learningRemaining: nextRemaining,
          learningDayKey: todayKey,
          lastReviewedAtMs: nowMs,
          totalReviews: 1,
          lapseCount: 0,
        ),
        prevStreak: 0,
        newStreak: 0,
        prevLearningRemaining: kDailyLearningReps,
        newLearningRemaining: nextRemaining,
        scheduledDueAtMs: null,
        reinsertInSession: true,
      );
    }

    final normalized = normalizeForToday(currentState, now);
    if (normalized.learningRemaining > 0) {
      if (rating == Rating.remembered) {
        final remaining = normalized.learningRemaining - 1;
        if (remaining == 0) {
          final intervalDays = kRememberIntervals.first;
          final dueMs = computeNextDueAtMs(now, intervalDays);
          return SchedulerDecision(
            phaseBefore: ReviewPhase.learning,
            nextState: normalized.copyWith(
              cardId: cardId,
              streak: 1,
              intervalDays: intervalDays,
              dueAtMs: dueMs,
              learningRemaining: 0,
              clearLearningDayKey: true,
              lastReviewedAtMs: nowMs,
              totalReviews: normalized.totalReviews + 1,
            ),
            prevStreak: normalized.streak,
            newStreak: 1,
            prevLearningRemaining: normalized.learningRemaining,
            newLearningRemaining: 0,
            scheduledDueAtMs: dueMs,
            reinsertInSession: false,
          );
        }
        return SchedulerDecision(
          phaseBefore: ReviewPhase.learning,
          nextState: normalized.copyWith(
            cardId: cardId,
            learningRemaining: remaining,
            learningDayKey: todayKey,
            dueAtMs: todayStartMs,
            lastReviewedAtMs: nowMs,
            totalReviews: normalized.totalReviews + 1,
          ),
          prevStreak: normalized.streak,
          newStreak: normalized.streak,
          prevLearningRemaining: normalized.learningRemaining,
          newLearningRemaining: remaining,
          scheduledDueAtMs: null,
          reinsertInSession: true,
        );
      }
      return SchedulerDecision(
        phaseBefore: ReviewPhase.learning,
        nextState: normalized.copyWith(
          cardId: cardId,
          learningRemaining: kDailyLearningReps,
          learningDayKey: todayKey,
          dueAtMs: todayStartMs,
          lastReviewedAtMs: nowMs,
          totalReviews: normalized.totalReviews + 1,
        ),
        prevStreak: normalized.streak,
        newStreak: normalized.streak,
        prevLearningRemaining: normalized.learningRemaining,
        newLearningRemaining: kDailyLearningReps,
        scheduledDueAtMs: null,
        reinsertInSession: true,
      );
    }

    if (rating == Rating.remembered) {
      final nextStreak = normalized.streak + 1;
      final ladderIndex = math.max(0, math.min(nextStreak - 1, kRememberIntervals.length - 1));
      final intervalDays = kRememberIntervals[ladderIndex];
      final dueMs = computeNextDueAtMs(now, intervalDays);
      return SchedulerDecision(
        phaseBefore: ReviewPhase.review,
        nextState: normalized.copyWith(
          cardId: cardId,
          streak: nextStreak,
          intervalDays: intervalDays,
          dueAtMs: dueMs,
          learningRemaining: 0,
          clearLearningDayKey: true,
          lastReviewedAtMs: nowMs,
          totalReviews: normalized.totalReviews + 1,
        ),
        prevStreak: normalized.streak,
        newStreak: nextStreak,
        prevLearningRemaining: 0,
        newLearningRemaining: 0,
        scheduledDueAtMs: dueMs,
        reinsertInSession: false,
      );
    }

    return SchedulerDecision(
      phaseBefore: ReviewPhase.review,
      nextState: normalized.copyWith(
        cardId: cardId,
        streak: 0,
        intervalDays: 0,
        dueAtMs: todayStartMs,
        learningRemaining: kDailyLearningReps,
        learningDayKey: todayKey,
        lastReviewedAtMs: nowMs,
        totalReviews: normalized.totalReviews + 1,
        lapseCount: normalized.lapseCount + 1,
      ),
      prevStreak: normalized.streak,
      newStreak: 0,
      prevLearningRemaining: 0,
      newLearningRemaining: kDailyLearningReps,
      scheduledDueAtMs: null,
      reinsertInSession: true,
    );
  }
}
