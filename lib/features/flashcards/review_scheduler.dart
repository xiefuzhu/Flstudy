import 'dart:math' as math;

import '../../core/learning_day.dart';
import 'models.dart';

/// 标准 FSRS-5 默认 19 维权重参数。
const List<double> kDefaultFsrs5Weights = <double>[
  0.40255, 1.18385, 3.173, 15.69105, // w0..w3: 初始稳定性 S0(1..4)
  7.1949, 0.5345, 1.4604, 0.0046, // w4..w7: 初始难度与难度更新
  1.54575, 0.1192, 1.01925, // w8..w10: 复习成功稳定性增长
  1.9395, 0.11, 0.29605, 2.2698, // w11..w14: 遗忘后稳定性
  0.2315, 2.9898, // w15: Hard 惩罚系数, w16: Easy 奖励系数
  0.51655, 0.6621, // w17..w18: 同日短期稳定性更新
];

/// FSRS-4.5 / FSRS-5 遗忘曲线常数。
const double _kFsrsFactor = 19.0 / 81.0;
const double _kFsrsDecay = -0.5;
const double _kMinStability = 0.01;
const double _kMinDifficulty = 1.0;
const double _kMaxDifficulty = 10.0;

/// 基于 FSRS-5 的纯逻辑闪卡复习排程器。
///
/// - 支持三档自评：[Rating.forgot]（忘记 / Again）、[Rating.fuzzy]（模糊 / Hard）、[Rating.familiar]（熟悉 / Good）。
/// - 跨天复习的到期时间对齐上海学习日 04:00 换日点；短时学习/重学步骤插回本轮会话继续巩固。
/// - 对未迁移 FSRS 字段的历史状态自动做无损平滑初始化。
class ReviewScheduler {
  const ReviewScheduler({
    this.weights = kDefaultFsrs5Weights,
    this.desiredRetention = 0.9,
    this.maximumIntervalDays = 36500,
    this.learningSteps = const <Duration>[Duration(minutes: 1), Duration(minutes: 10)],
    this.relearningSteps = const <Duration>[Duration(minutes: 5)],
  });

  final List<double> weights;
  final double desiredRetention;
  final int maximumIntervalDays;
  final List<Duration> learningSteps;
  final List<Duration> relearningSteps;

  int logicalDayKey(DateTime now) => learningDayKey(now);

  DateTime logicalDayStart(DateTime now) => learningDayStart(now);

  int computeNextDueAtMs(DateTime now, int intervalDays) => learningDueAtMs(now, intervalDays);

  /// 遗忘曲线：经过 [elapsedDays] 天后、稳定性为 [stability] 时的回忆概率 R ∈ (0, 1]。
  double retrievability(double elapsedDays, double stability) {
    if (stability <= 0) return 0;
    if (elapsedDays <= 0) return 1;
    return math.pow(1.0 + _kFsrsFactor * elapsedDays / stability, _kFsrsDecay).toDouble();
  }

  /// 根据稳定性 [stability] 与目标留存率反推下次复习天数（至少 1 天）。
  int nextIntervalDays(double stability) {
    final safeS = math.max(stability, _kMinStability);
    final raw = safeS / _kFsrsFactor * (math.pow(desiredRetention, 1.0 / _kFsrsDecay) - 1.0);
    return raw.round().clamp(1, maximumIntervalDays);
  }

  double _initStability(int grade) => math.max(weights[grade - 1], 0.1);

  double _initDifficulty(int grade) {
    final d = weights[4] - math.exp(weights[5] * (grade - 1)) + 1.0;
    return d.clamp(_kMinDifficulty, _kMaxDifficulty);
  }

  double _nextDifficulty(double d, int grade) {
    final deltaD = -weights[6] * (grade - 3);
    // FSRS-5 线性阻尼 + 向 D0(4) 均值回归
    final damped = d + deltaD * (10.0 - d) / 9.0;
    final meanReverted = weights[7] * _initDifficulty(4) + (1.0 - weights[7]) * damped;
    return meanReverted.clamp(_kMinDifficulty, _kMaxDifficulty);
  }

  double _shortTermStability(double s, int grade) {
    final next = s * math.exp(weights[17] * (grade - 3 + weights[18]));
    return math.max(next, _kMinStability);
  }

  double _nextRecallStability(double d, double s, double r, int grade) {
    final hardPenalty = grade == 2 ? weights[15] : 1.0;
    final easyBonus = grade == 4 ? weights[16] : 1.0;
    final gain = math.exp(weights[8]) *
        (11.0 - d) *
        math.pow(s, -weights[9]) *
        (math.exp(weights[10] * (1.0 - r)) - 1.0) *
        hardPenalty *
        easyBonus;
    return math.max(s * (1.0 + gain), _kMinStability);
  }

  double _nextForgetStability(double d, double s, double r) {
    final sMin = weights[11] *
        math.pow(d, -weights[12]) *
        (math.pow(s + 1.0, weights[13]) - 1.0) *
        math.exp(weights[14] * (1.0 - r));
    return math.max(math.min(sMin, s), _kMinStability);
  }

  /// 将旧版无 FSRS 字段的状态平滑补齐为 FSRS 状态，不修改原记录其他统计字段。
  CardReviewState ensureFsrsInitialized(CardReviewState state, DateTime now) {
    if (state.hasFsrsData) return state;
    final effective = state.effectiveFsrsState;
    final double initS;
    final double initD;
    final int initStep;
    switch (effective) {
      case FsrsState.newCard:
        initS = _initStability(3);
        initD = _initDifficulty(3);
        initStep = 0;
      case FsrsState.learning:
        initS = _initStability(2);
        initD = _initDifficulty(3);
        initStep = state.learningRemaining <= 1 ? 1 : 0;
      case FsrsState.relearning:
        initS = _initStability(1);
        initD = (_initDifficulty(3) + state.lapseCount * 0.5).clamp(_kMinDifficulty, _kMaxDifficulty);
        initStep = 0;
      case FsrsState.review:
        initS = math.max(state.intervalDays.toDouble(), 1.0);
        initD = (_initDifficulty(3) + state.lapseCount * 0.5).clamp(_kMinDifficulty, _kMaxDifficulty);
        initStep = 0;
    }
    return state.copyWith(
      fsrsState: effective.code,
      fsrsStability: _round4(initS),
      fsrsDifficulty: _round4(initD),
      fsrsStep: initStep,
      fsrsReps: state.totalReviews,
      fsrsScheduledDays: state.intervalDays.toDouble(),
    );
  }

  CardReviewState normalizeForToday(CardReviewState state, DateTime now) {
    final migrated = ensureFsrsInitialized(state, now);
    final todayKey = logicalDayKey(now);
    if (migrated.learningRemaining > 0 && migrated.learningDayKey != todayKey) {
      return migrated.copyWith(
        learningDayKey: todayKey,
        dueAtMs: logicalDayStart(now).millisecondsSinceEpoch,
      );
    }
    return migrated;
  }

  /// 预览三种档位对应的排程决策，供 UI 按钮实时展示下次复习间隔。
  Map<Rating, SchedulerDecision> previewRatings({
    required String cardId,
    required CardReviewState? currentState,
    required DateTime now,
  }) =>
      {
        for (final r in Rating.values)
          r: applyRating(cardId: cardId, currentState: currentState, rating: r, now: now),
      };

  SchedulerDecision applyRating({
    required String cardId,
    required CardReviewState? currentState,
    required Rating rating,
    required DateTime now,
  }) {
    final todayKey = logicalDayKey(now);
    final nowMs = now.millisecondsSinceEpoch;
    final grade = rating.fsrsGrade;

    // 1. 全新卡片
    if (currentState == null || currentState.effectiveFsrsState == FsrsState.newCard) {
      final s0 = _round4(_initStability(grade));
      final d0 = _round4(_initDifficulty(grade));
      final prevReviews = currentState?.totalReviews ?? 0;
      final prevLapses = currentState?.lapseCount ?? 0;

      if (rating == Rating.familiar) {
        final days = nextIntervalDays(s0);
        final dueMs = computeNextDueAtMs(now, days);
        return SchedulerDecision(
          phaseBefore: ReviewPhase.newCard,
          nextState: CardReviewState(
            cardId: cardId,
            streak: 1,
            intervalDays: days,
            dueAtMs: dueMs,
            learningRemaining: 0,
            learningDayKey: null,
            lastReviewedAtMs: nowMs,
            totalReviews: prevReviews + 1,
            lapseCount: prevLapses,
            fsrsState: FsrsState.review.code,
            fsrsStability: s0,
            fsrsDifficulty: d0,
            fsrsStep: 0,
            fsrsReps: prevReviews + 1,
            fsrsElapsedDays: 0,
            fsrsScheduledDays: days.toDouble(),
          ),
          prevStreak: 0,
          newStreak: 1,
          prevLearningRemaining: learningSteps.length,
          newLearningRemaining: 0,
          scheduledDueAtMs: dueMs,
          reinsertInSession: false,
          fsrsStateBefore: FsrsState.newCard,
          prevStability: null,
          prevDifficulty: null,
          nextStability: s0,
          nextDifficulty: d0,
          elapsedDays: 0,
          scheduledDays: days.toDouble(),
          interval: Duration(days: days),
        );
      }

      // 忘记 → step 0（1分钟）；模糊 → step 1（10分钟）
      final stepIdx = rating == Rating.forgot ? 0 : math.min(1, learningSteps.length - 1);
      final stepDelay = learningSteps[stepIdx];
      final remaining = rating == Rating.forgot ? learningSteps.length : 1;
      final dueMs = nowMs + stepDelay.inMilliseconds;
      return SchedulerDecision(
        phaseBefore: ReviewPhase.newCard,
        nextState: CardReviewState(
          cardId: cardId,
          streak: 0,
          intervalDays: 0,
          dueAtMs: dueMs,
          learningRemaining: remaining,
          learningDayKey: todayKey,
          lastReviewedAtMs: nowMs,
          totalReviews: prevReviews + 1,
          lapseCount: prevLapses,
          fsrsState: FsrsState.learning.code,
          fsrsStability: s0,
          fsrsDifficulty: d0,
          fsrsStep: stepIdx,
          fsrsReps: prevReviews + 1,
          fsrsElapsedDays: 0,
          fsrsScheduledDays: 0,
        ),
        prevStreak: 0,
        newStreak: 0,
        prevLearningRemaining: learningSteps.length,
        newLearningRemaining: remaining,
        scheduledDueAtMs: dueMs,
        reinsertInSession: true,
        fsrsStateBefore: FsrsState.newCard,
        prevStability: null,
        prevDifficulty: null,
        nextStability: s0,
        nextDifficulty: d0,
        elapsedDays: 0,
        scheduledDays: 0,
        interval: stepDelay,
      );
    }

    final normalized = normalizeForToday(currentState, now);
    final prevStateEnum = normalized.effectiveFsrsState;
    final prevS = normalized.fsrsStability!;
    final prevD = normalized.fsrsDifficulty!;
    final elapsedDays = normalized.lastReviewedAtMs > 0
        ? math.max(0.0, (nowMs - normalized.lastReviewedAtMs) / Duration.millisecondsPerDay)
        : 0.0;
    final roundedElapsed = _round4(elapsedDays);

    // 2. 学习中 / 重学中
    if (prevStateEnum == FsrsState.learning || prevStateEnum == FsrsState.relearning) {
      final isRelearning = prevStateEnum == FsrsState.relearning;
      final phaseBefore = isRelearning ? ReviewPhase.relearning : ReviewPhase.learning;
      final nextS = _round4(_shortTermStability(prevS, grade));
      final nextD = _round4(_nextDifficulty(prevD, grade));
      final steps = isRelearning ? relearningSteps : learningSteps;

      if (rating == Rating.familiar) {
        final nextStep = normalized.fsrsStep + 1;
        if (nextStep < steps.length) {
          final delay = steps[nextStep];
          final dueMs = nowMs + delay.inMilliseconds;
          final remaining = steps.length - nextStep;
          return SchedulerDecision(
            phaseBefore: phaseBefore,
            nextState: normalized.copyWith(
              cardId: cardId,
              dueAtMs: dueMs,
              learningRemaining: remaining,
              learningDayKey: todayKey,
              lastReviewedAtMs: nowMs,
              totalReviews: normalized.totalReviews + 1,
              fsrsState: prevStateEnum.code,
              fsrsStability: nextS,
              fsrsDifficulty: nextD,
              fsrsStep: nextStep,
              fsrsReps: normalized.fsrsReps + 1,
              fsrsElapsedDays: roundedElapsed,
              fsrsScheduledDays: 0,
            ),
            prevStreak: normalized.streak,
            newStreak: normalized.streak,
            prevLearningRemaining: normalized.learningRemaining,
            newLearningRemaining: remaining,
            scheduledDueAtMs: dueMs,
            reinsertInSession: true,
            fsrsStateBefore: prevStateEnum,
            prevStability: prevS,
            prevDifficulty: prevD,
            nextStability: nextS,
            nextDifficulty: nextD,
            elapsedDays: roundedElapsed,
            scheduledDays: 0,
            interval: delay,
          );
        }

        // 毕业进入间隔复习
        final days = nextIntervalDays(nextS);
        final dueMs = computeNextDueAtMs(now, days);
        return SchedulerDecision(
          phaseBefore: phaseBefore,
          nextState: normalized.copyWith(
            cardId: cardId,
            streak: 1,
            intervalDays: days,
            dueAtMs: dueMs,
            learningRemaining: 0,
            clearLearningDayKey: true,
            lastReviewedAtMs: nowMs,
            totalReviews: normalized.totalReviews + 1,
            fsrsState: FsrsState.review.code,
            fsrsStability: nextS,
            fsrsDifficulty: nextD,
            fsrsStep: 0,
            fsrsReps: normalized.fsrsReps + 1,
            fsrsElapsedDays: roundedElapsed,
            fsrsScheduledDays: days.toDouble(),
          ),
          prevStreak: normalized.streak,
          newStreak: 1,
          prevLearningRemaining: normalized.learningRemaining,
          newLearningRemaining: 0,
          scheduledDueAtMs: dueMs,
          reinsertInSession: false,
          fsrsStateBefore: prevStateEnum,
          prevStability: prevS,
          prevDifficulty: prevD,
          nextStability: nextS,
          nextDifficulty: nextD,
          elapsedDays: roundedElapsed,
          scheduledDays: days.toDouble(),
          interval: Duration(days: days),
        );
      }

      // 学习/重学中点「忘记」或「模糊」
      final stepIdx = rating == Rating.forgot ? 0 : math.min(normalized.fsrsStep, steps.length - 1);
      final delay = rating == Rating.fuzzy && isRelearning ? const Duration(minutes: 10) : steps[stepIdx];
      final remaining = rating == Rating.forgot ? steps.length : math.max(1, steps.length - stepIdx);
      final dueMs = nowMs + delay.inMilliseconds;
      return SchedulerDecision(
        phaseBefore: phaseBefore,
        nextState: normalized.copyWith(
          cardId: cardId,
          dueAtMs: dueMs,
          learningRemaining: remaining,
          learningDayKey: todayKey,
          lastReviewedAtMs: nowMs,
          totalReviews: normalized.totalReviews + 1,
          fsrsState: prevStateEnum.code,
          fsrsStability: nextS,
          fsrsDifficulty: nextD,
          fsrsStep: stepIdx,
          fsrsReps: normalized.fsrsReps + 1,
          fsrsElapsedDays: roundedElapsed,
          fsrsScheduledDays: 0,
        ),
        prevStreak: normalized.streak,
        newStreak: normalized.streak,
        prevLearningRemaining: normalized.learningRemaining,
        newLearningRemaining: remaining,
        scheduledDueAtMs: dueMs,
        reinsertInSession: true,
        fsrsStateBefore: prevStateEnum,
        prevStability: prevS,
        prevDifficulty: prevD,
        nextStability: nextS,
        nextDifficulty: nextD,
        elapsedDays: roundedElapsed,
        scheduledDays: 0,
        interval: delay,
      );
    }

    // 3. 间隔复习阶段（FsrsState.review）
    final nextD = _round4(_nextDifficulty(prevD, grade));
    final r = retrievability(elapsedDays, prevS);

    if (rating == Rating.forgot) {
      final nextS = _round4(
        elapsedDays < 1.0 ? _shortTermStability(prevS, grade) : _nextForgetStability(prevD, prevS, r),
      );
      final delay = relearningSteps.first;
      final dueMs = nowMs + delay.inMilliseconds;
      return SchedulerDecision(
        phaseBefore: ReviewPhase.review,
        nextState: normalized.copyWith(
          cardId: cardId,
          streak: 0,
          intervalDays: 0,
          dueAtMs: dueMs,
          learningRemaining: relearningSteps.length,
          learningDayKey: todayKey,
          lastReviewedAtMs: nowMs,
          totalReviews: normalized.totalReviews + 1,
          lapseCount: normalized.lapseCount + 1,
          fsrsState: FsrsState.relearning.code,
          fsrsStability: nextS,
          fsrsDifficulty: nextD,
          fsrsStep: 0,
          fsrsReps: normalized.fsrsReps + 1,
          fsrsElapsedDays: roundedElapsed,
          fsrsScheduledDays: 0,
        ),
        prevStreak: normalized.streak,
        newStreak: 0,
        prevLearningRemaining: 0,
        newLearningRemaining: relearningSteps.length,
        scheduledDueAtMs: dueMs,
        reinsertInSession: true,
        fsrsStateBefore: FsrsState.review,
        prevStability: prevS,
        prevDifficulty: prevD,
        nextStability: nextS,
        nextDifficulty: nextD,
        elapsedDays: roundedElapsed,
        scheduledDays: 0,
        interval: delay,
      );
    }

    // 复习阶段「模糊(Hard)」与「熟悉(Good)」：保证熟悉间隔严格区分于模糊
    final sHard = elapsedDays < 1.0 ? _shortTermStability(prevS, 2) : _nextRecallStability(prevD, prevS, r, 2);
    final sGood = elapsedDays < 1.0 ? _shortTermStability(prevS, 3) : _nextRecallStability(prevD, prevS, r, 3);
    final hardDays = nextIntervalDays(sHard);
    var goodDays = nextIntervalDays(sGood);
    if (goodDays <= hardDays && hardDays < maximumIntervalDays) {
      goodDays = hardDays + 1;
    }

    final isFamiliar = rating == Rating.familiar;
    final nextS = _round4(isFamiliar ? sGood : sHard);
    final days = isFamiliar ? goodDays : hardDays;
    final dueMs = computeNextDueAtMs(now, days);
    final nextStreak = normalized.streak + 1;
    return SchedulerDecision(
      phaseBefore: ReviewPhase.review,
      nextState: normalized.copyWith(
        cardId: cardId,
        streak: nextStreak,
        intervalDays: days,
        dueAtMs: dueMs,
        learningRemaining: 0,
        clearLearningDayKey: true,
        lastReviewedAtMs: nowMs,
        totalReviews: normalized.totalReviews + 1,
        fsrsState: FsrsState.review.code,
        fsrsStability: nextS,
        fsrsDifficulty: nextD,
        fsrsStep: 0,
        fsrsReps: normalized.fsrsReps + 1,
        fsrsElapsedDays: roundedElapsed,
        fsrsScheduledDays: days.toDouble(),
      ),
      prevStreak: normalized.streak,
      newStreak: nextStreak,
      prevLearningRemaining: 0,
      newLearningRemaining: 0,
      scheduledDueAtMs: dueMs,
      reinsertInSession: false,
      fsrsStateBefore: FsrsState.review,
      prevStability: prevS,
      prevDifficulty: prevD,
      nextStability: nextS,
      nextDifficulty: nextD,
      elapsedDays: roundedElapsed,
      scheduledDays: days.toDouble(),
      interval: Duration(days: days),
    );
  }
}

double _round4(double v) => (v * 10000).roundToDouble() / 10000;
