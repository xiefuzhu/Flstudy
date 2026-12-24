import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/learning_day.dart';
import '../flashcards/review_repository.dart';
import '../sync/sync_controller.dart';
import 'learning_ai_client.dart';
import 'learning_repository.dart';
import 'plan_import.dart';
import 'postpone_rules.dart';

typedef StudyTask = ({String? instanceId, String? taskId});
typedef _AssistantResult = ({AssistantKind kind, String? reply, String? error});

/// 今日工作台汇总状态。
class LearningState {
  const LearningState({
    required this.todayKey,
    this.plan,
    this.selection,
    this.progress,
    this.currentDay,
    this.todoDone = const {},
    this.cardStats,
    this.codingMinutesToday = 0,
    this.algorithmMinutesToday = 0,
    this.extraStudyMinutesToday = 0,
    this.algorithmRecords = const {},
    this.interviewRecords = const {},
    this.acceptedDays = const {},
    this.acceptances = const [],
    this.postponeDayKeys = const [],
    this.codingSessions = const [],
    this.codeSubmissions = const [],
    this.versions = const [],
    this.timerRunning = false,
    this.timerStartedAt,
    this.timerElapsedSeconds = 0,
    this.submittingCode = false,
    this.assistantBusy = false,
    this.assistantReply,
    this.assistantKind = AssistantKind.explain,
    this.assistantError,
  });

  final int todayKey;
  final PlanVersion? plan;
  final PlanSelection? selection;
  final LearningProgress? progress;

  /// 今日页应展示的任务（有实际任务时为实际任务，否则为计划日完成态）。
  final PlanDay? currentDay;

  /// 当前任务的 Todo 完成状态（闪卡类已由卡片数据自动推导）。
  final Map<String, bool> todoDone;

  final TodayCardStats? cardStats;
  final int codingMinutesToday;
  final int algorithmMinutesToday;
  final int extraStudyMinutesToday;
  final Map<int, Map<String, Object?>> algorithmRecords;
  final Map<int, Map<String, Object?>> interviewRecords;
  final Set<int> acceptedDays;
  final List<Map<String, Object?>> acceptances;
  final List<int> postponeDayKeys;
  final List<Map<String, Object?>> codingSessions;
  final List<Map<String, Object?>> codeSubmissions;
  final List<({String id, String title, bool isSample})> versions;

  // 独立编码计时器
  final bool timerRunning;
  final DateTime? timerStartedAt;
  final int timerElapsedSeconds;

  // 代码审查与学习助手
  final bool submittingCode;
  final bool assistantBusy;
  final String? assistantReply;
  final AssistantKind assistantKind;
  final String? assistantError;

  bool get hasPlan => plan != null && selection != null && progress != null;

  StudyTask get task => (instanceId: selection?.instanceId, taskId: currentDay?.taskId);
  bool get canStudy => progress?.canStudy(currentDay?.day ?? 0) == true;

  bool get allTodosDone {
    final day = currentDay;
    if (day == null || day.todos.isEmpty) return false;
    return day.todos.every((t) => todoDone[t.id] == true);
  }

  /// 是否可以点击「确认验收」：必须是实际任务且全部 Todo 已完成。
  bool get canConfirmAcceptance {
    final p = progress;
    final d = currentDay;
    if (p == null || d == null) return false;
    return p.canAccept(d.day) && allTodosDone;
  }

  /// 当天编码目标（分钟），取当天编码类 Todo 的分钟数之和。
  int get codingTargetMinutes => currentDay?.codingMinutes ?? 0;

  /// 今日总训练用时（编码 + 算法 + 其他登记），超过 60 分钟仅统计不拦截。
  int get totalStudyMinutesToday => codingMinutesToday + algorithmMinutesToday + extraStudyMinutesToday;

  int get algorithmTotal => plan?.algorithmDays.length ?? 0;

  int get algorithmDone => algorithmRecords.values.where((r) => (r['done'] as int? ?? 0) == 1).length;

  /// 下一道尚未完成的算法题及其顺延后的目标学习日。
  PlanDay? get nextAlgorithmDay {
    final p = plan;
    if (p == null) return null;
    for (final d in p.algorithmDays) {
      final rec = algorithmRecords[d.day];
      if ((rec?['done'] as int? ?? 0) != 1) return d;
    }
    return null;
  }

  /// 下一次尚未登记结果的模拟面试，及其距离今天的倒计时天数（随推迟顺延）。
  PlanDay? get nextInterviewDay {
    final p = plan;
    if (p == null) return null;
    for (final d in p.interviewDays) {
      if (!interviewRecords.containsKey(d.day)) return d;
    }
    return null;
  }

  int? get daysUntilNextInterview {
    final d = nextInterviewDay;
    final p = progress;
    if (d == null || p == null) return null;
    return p.daysUntilPlanDay(d.day).clamp(0, 999);
  }

  LearningState copyWith({
    int? todayKey,
    PlanVersion? plan,
    PlanSelection? selection,
    LearningProgress? progress,
    PlanDay? currentDay,
    Map<String, bool>? todoDone,
    TodayCardStats? cardStats,
    int? codingMinutesToday,
    int? algorithmMinutesToday,
    int? extraStudyMinutesToday,
    Map<int, Map<String, Object?>>? algorithmRecords,
    Map<int, Map<String, Object?>>? interviewRecords,
    Set<int>? acceptedDays,
    List<Map<String, Object?>>? acceptances,
    List<int>? postponeDayKeys,
    List<Map<String, Object?>>? codingSessions,
    List<Map<String, Object?>>? codeSubmissions,
    List<({String id, String title, bool isSample})>? versions,
    bool? timerRunning,
    DateTime? timerStartedAt,
    bool clearTimerStartedAt = false,
    int? timerElapsedSeconds,
    bool? submittingCode,
    bool? assistantBusy,
    String? assistantReply,
    AssistantKind? assistantKind,
    String? assistantError,
    bool clearAssistantError = false,
  }) =>
      LearningState(
        todayKey: todayKey ?? this.todayKey,
        plan: plan ?? this.plan,
        selection: selection ?? this.selection,
        progress: progress ?? this.progress,
        currentDay: currentDay ?? this.currentDay,
        todoDone: todoDone ?? this.todoDone,
        cardStats: cardStats ?? this.cardStats,
        codingMinutesToday: codingMinutesToday ?? this.codingMinutesToday,
        algorithmMinutesToday: algorithmMinutesToday ?? this.algorithmMinutesToday,
        extraStudyMinutesToday: extraStudyMinutesToday ?? this.extraStudyMinutesToday,
        algorithmRecords: algorithmRecords ?? this.algorithmRecords,
        interviewRecords: interviewRecords ?? this.interviewRecords,
        acceptedDays: acceptedDays ?? this.acceptedDays,
        acceptances: acceptances ?? this.acceptances,
        postponeDayKeys: postponeDayKeys ?? this.postponeDayKeys,
        codingSessions: codingSessions ?? this.codingSessions,
        codeSubmissions: codeSubmissions ?? this.codeSubmissions,
        versions: versions ?? this.versions,
        timerRunning: timerRunning ?? this.timerRunning,
        timerStartedAt: clearTimerStartedAt ? null : (timerStartedAt ?? this.timerStartedAt),
        timerElapsedSeconds: timerElapsedSeconds ?? this.timerElapsedSeconds,
        submittingCode: submittingCode ?? this.submittingCode,
        assistantBusy: assistantBusy ?? this.assistantBusy,
        assistantReply: assistantReply ?? this.assistantReply,
        assistantKind: assistantKind ?? this.assistantKind,
        assistantError: clearAssistantError ? null : (assistantError ?? this.assistantError),
      );
}

final learningControllerProvider = NotifierProvider<LearningController, LearningState>(LearningController.new);

class LearningController extends Notifier<LearningState> {
  StreamSubscription<Set<String>>? _dbSub;
  Timer? _codingTicker;
  late ValueNotifier<int> _elapsed;
  ValueListenable<int> get elapsed => _elapsed;
  Duration _active = Duration.zero;
  DateTime? _startedInterval;
  final _submissions = <StudyTask>{};
  final _questions = <StudyTask, AssistantKind>{};
  final _answers = <StudyTask, _AssistantResult>{};
  Timer? _dayTicker;
  ({PlanSelection selection, PlanDay day})? _timerOwner;

  @override
  LearningState build() {
    final db = ref.watch(learningDatabaseProvider);
    _dbSub?.cancel();
    _codingTicker?.cancel();
    _timerOwner = null;
    _active = Duration.zero;
    _startedInterval = null;
    _elapsed = ValueNotifier(0);
    _submissions.clear();
    _questions.clear();
    _answers.clear();
    ref.onDispose(_elapsed.dispose);
    _dbSub = db.changes.listen((_) => refresh());
    ref.onDispose(() {
      _dbSub?.cancel();
      _codingTicker?.cancel();
      _dayTicker?.cancel();
    });
    _scheduleDayRefresh();
    return _snapshot();
  }

  LearningRepository get _repo => ref.read(learningRepositoryProvider);
  ReviewRepository get _reviewRepo => ref.read(reviewRepositoryProvider);
  DateTime Function() get _now => ref.read(learningClockProvider);

  LearningState _snapshot({LearningState? prev}) {
    final today = _repo.todayKey;
    final sel = _repo.selection();
    final plan = sel == null ? null : _repo.planVersion(sel.versionId);
    final prog = _repo.progress();
    final day = (plan != null && prog != null) ? plan.dayAt(prog.displayDay) : null;
    final task = (instanceId: sel?.instanceId, taskId: day?.taskId);
    final answer = _answers[task];
    final stats = _reviewRepo.todayStats();

    final todoMap = <String, bool>{};
    if (sel != null && day != null && prog != null) {
      final raw = _repo.todoStates(sel.versionId, day.day);
      final batch = _repo.db.getRecord('card_batch', 'batch-$today');
      final carried = _repo.db.getRecord('card_batch', 'batch-${addLearningDays(today, 1)}');
      final owner = batch ?? (carried?['carried_from'] == today ? carried : null);
      final otherInstance = owner?['instance_id'] != null
          ? owner!['instance_id'] != sel.instanceId
          : owner?['route_version_id'] != null && (!sel.isLegacy || owner!['route_version_id'] != sel.versionId);
      final flashcardDone = otherInstance
          ? stats.oldDue == 0
          : stats.flashcardTodoDone(postponedToday: prog.postponedToday);
      for (final t in day.todos) {
        if (t.category == TodoCategory.flashcard) {
          // 闪卡类 Todo 由卡片数据推导，仅在当天新卡学完且到期旧卡清零时自动勾选
          todoMap[t.id] = flashcardDone;
        } else {
          todoMap[t.id] = raw[t.id] ?? false;
        }
      }
    }

    return LearningState(
      todayKey: today,
      plan: plan,
      selection: sel,
      progress: prog,
      currentDay: day,
      todoDone: todoMap,
      cardStats: stats,
      codingMinutesToday: _repo.codingMinutes(today),
      algorithmMinutesToday: _repo.algorithmMinutes(today),
      extraStudyMinutesToday: _repo.studyMinutes(today),
      algorithmRecords: sel == null ? const {} : _repo.algorithmRecords(sel.versionId),
      interviewRecords: sel == null ? const {} : _repo.interviewRecords(sel.versionId),
      acceptedDays: sel == null ? const {} : _repo.acceptedDays(sel.versionId),
      acceptances: sel == null ? const [] : _repo.acceptances(sel.versionId),
      postponeDayKeys: _repo.postponeDayKeys(),
      codingSessions: _repo.codingSessions(),
      codeSubmissions: _repo.codeSubmissions(),
      versions: _repo.planVersions(),
      timerRunning: prev?.timerRunning ?? false,
      timerStartedAt: prev?.timerStartedAt,
      timerElapsedSeconds: prev?.timerElapsedSeconds ?? 0,
      submittingCode: _submissions.contains(task),
      assistantBusy: _questions.containsKey(task),
      assistantReply: answer?.reply,
      assistantKind: _questions[task] ?? answer?.kind ?? AssistantKind.explain,
      assistantError: answer?.error,
    );
  }

  void refresh() {
    final next = _snapshot(prev: state);
    if (_timerOwner != null && (next.task != state.task || !next.canStudy)) {
      // 在切换任务或暂停路线时结算原任务，计时不能随当前选择漂移。
      finishCodingTimer();
      return;
    }
    state = next;
  }

  void _scheduleDayRefresh() {
    _dayTicker?.cancel();
    final now = _now();
    final next = learningDayStartOfKey(addLearningDays(learningDayKey(now), 1));
    _dayTicker = Timer(next.difference(now), () {
      refresh();
      _scheduleDayRefresh();
    });
  }

  // ---- 路线导入与选择 ----

  /// 导入自定义 Markdown 路线，并设为当前路线。
  PlanVersion importAndSelectPlan(String markdown, {int? startDayKey, int? expectedDays}) {
    final plan = _repo.db.transaction(() {
      final plan = _repo.importPlan(markdown, expectedDays: expectedDays);
      _repo.selectPlan(plan.id, startDayKey ?? _repo.todayKey);
      return plan;
    });
    refresh();
    return plan;
  }

  List<PlanSelection> routeInstances(String versionId) => _repo.routeInstances(versionId);
  bool hasLegacyProgress(String versionId) => _repo.hasLegacyProgress(versionId);
  bool routeHasProgress(String versionId) => _repo.routeHasProgress(versionId);
  int get unassignedPostpones => _repo.unassignedPostpones;

  void selectPlanVersion(String versionId, int startDayKey, {bool startNew = false, String? instanceId}) {
    _routeAction(() => _repo.selectPlan(versionId, startDayKey, startNew: startNew, instanceId: instanceId));
  }

  void updateStartDay(String instanceId, int startDayKey) {
    _routeAction(() => _repo.updateStartDay(instanceId, startDayKey));
  }

  void setRoutePaused(bool paused) => _routeAction(() => _repo.setPaused(paused));

  void _routeAction(void Function() action) {
    try {
      action();
      refresh();
    } on LearningRuleException catch (e) {
      ref.read(noticeProvider.notifier).show(e.message, isError: true);
    }
  }

  // ---- Todo 与验收 ----

  bool stillCurrent(LearningState previous) {
    final selected = _repo.selection();
    return previous.task == state.task && previous.todayKey == _repo.todayKey &&
        previous.selection?.instanceId == selected?.instanceId &&
        previous.selection?.versionId == selected?.versionId &&
        previous.selection?.startDayKey == selected?.startDayKey &&
        previous.selection?.paused == selected?.paused &&
        previous.selection?.advanceDays == selected?.advanceDays &&
        previous.progress?.plannedDay == _repo.progress()?.plannedDay;
  }

  void toggleTodo(PlanTodo todo) {
    final sel = state.selection;
    final day = state.currentDay;
    if (sel == null || day == null) return;
    if (!state.canStudy || !day.todos.any((t) => t.id == todo.id) || !stillCurrent(state)) return;
    if (todo.category == TodoCategory.flashcard) {
      ref.read(noticeProvider.notifier).show('「${todo.title}」由闪卡进度自动勾选，清空到期旧卡后自动打勾');
      return;
    }
    final next = !(state.todoDone[todo.id] ?? false);
    try {
      _repo.setTodo(sel.versionId, day.day, todo.id, next);
      refresh();
    } on LearningRuleException catch (e) {
      ref.read(noticeProvider.notifier).show(e.message, isError: true);
    }
  }

  bool confirmAcceptance(String summary) {
    final sel = state.selection;
    final day = state.currentDay;
    if (sel == null || day == null) return false;
    try {
      _repo.accept(
        versionId: sel.versionId,
        day: day.day,
        summary: summary,
        allTodosDone: state.allTodosDone,
      );
      refresh();
      ref.read(noticeProvider.notifier).show('Day ${day.day} 核心任务已确认验收');
      return true;
    } on LearningRuleException catch (e) {
      ref.read(noticeProvider.notifier).show(e.message, isError: true);
      return false;
    }
  }

  // ---- 推迟与撤销 ----

  bool postponeToday() {
    try {
      _repo.postponeToday();
      refresh();
      ref.read(noticeProvider.notifier).show('已推迟一天，路线整体顺延，今日不生成新卡');
      return true;
    } on LearningRuleException catch (e) {
      ref.read(noticeProvider.notifier).show(e.message, isError: true);
      return false;
    }
  }

  bool undoPostponeToday() {
    try {
      _repo.undoPostpone();
      refresh();
      ref.read(noticeProvider.notifier).show('已撤销今日推迟，推迟额度已退回');
      return true;
    } on LearningRuleException catch (e) {
      ref.read(noticeProvider.notifier).show(e.message, isError: true);
      return false;
    }
  }

  /// 在设置中手动开启下一天（提前学习）。
  bool advanceNextDay() {
    try {
      final nextDay = _repo.advanceNextDay();
      refresh();
      ref.read(noticeProvider.notifier).show('已手动开启 Day $nextDay，现在可以开始学习');
      return true;
    } on LearningRuleException catch (e) {
      ref.read(noticeProvider.notifier).show(e.message, isError: true);
      return false;
    }
  }

  // ---- 独立编码计时器 ----

  Duration _elapsedAt(DateTime now) {
    final start = _startedInterval;
    return start == null || now.isBefore(start) ? _active : _active + now.difference(start);
  }

  void startCodingTimer() {
    if (state.timerRunning || !state.canStudy || !stillCurrent(state)) return;
    final selection = state.selection!;
    final day = state.currentDay!;
    _timerOwner ??= (selection: selection, day: day);
    _startedInterval = _now();
    state = state.copyWith(timerRunning: true, timerStartedAt: state.timerStartedAt ?? _startedInterval);
    _codingTicker?.cancel();
    _codingTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      // 仅计时面板监听秒数，学习页不需要每秒重算统计。
      _elapsed.value = _elapsedAt(_now()).inSeconds;
    });
  }

  void pauseCodingTimer() {
    if (!state.timerRunning) return;
    _codingTicker?.cancel();
    _active = _elapsedAt(_now());
    _startedInterval = null;
    _elapsed.value = _active.inSeconds;
    state = state.copyWith(timerRunning: false, timerElapsedSeconds: _active.inSeconds);
  }

  void finishCodingTimer() {
    final end = _now();
    final seconds = _elapsedAt(end).inSeconds;
    final owner = _timerOwner;
    if (owner != null && seconds > 0) {
      _repo.addCodingSession(
        taskId: owner.day.taskId, day: owner.day.day, owner: owner.selection,
        start: state.timerStartedAt!, end: end, activeSeconds: seconds,
      );
      final minutes = seconds < 60 ? 1 : (seconds / 60).round();
      ref.read(noticeProvider.notifier).show('已记录编码用时 $minutes 分钟');
    }
    _codingTicker?.cancel();
    _timerOwner = null;
    _active = Duration.zero;
    _startedInterval = null;
    _elapsed.value = 0;
    state = _snapshot();
  }

  /// 手动补录编码分钟数。
  void addManualCodingMinutes(int minutes) {
    final day = state.currentDay;
    if (day == null || minutes <= 0 || !state.canStudy || !stillCurrent(state)) return;
    final end = _now();
    final start = end.subtract(Duration(minutes: minutes));
    _repo.addCodingSession(taskId: day.taskId, day: day.day, start: start, end: end);
    refresh();
    ref.read(noticeProvider.notifier).show('已记录编码用时 $minutes 分钟');
  }

  // ---- 代码提交与 AI 审查 ----

  Future<CodeReviewResult?> submitCode({required String language, required String code}) async {
    final day = state.currentDay;
    final trimmed = code.trim();
    final task = state.task;
    if (_submissions.contains(task)) return null;
    if (!state.canStudy || !stillCurrent(state)) {
      ref.read(noticeProvider.notifier).show('当前任务未到期、已暂停或已切换', isError: true);
      return null;
    }
    if (day == null || trimmed.isEmpty) {
      ref.read(noticeProvider.notifier).show('请输入要审查的独立编码内容', isError: true);
      return null;
    }
    final repo = _repo;
    final sync = ref.read(syncControllerProvider);
    final submissionId = repo.addCodeSubmission(
      taskId: day.taskId,
      day: day.day,
      language: language,
      code: trimmed,
    );
    _submissions.add(task);
    refresh();
    try {
      if (!sync.status.isBound) {
        ref.read(noticeProvider.notifier).show('代码已保存在本机，绑定同步服务后可发起 AI 审查与追加卡片');
        return null;
      }
      final res = await sync.submitCodeForReview(
        submissionId: submissionId,
        language: language,
        code: trimmed,
        taskTitle: day.title,
      );
      if (!ref.mounted || !sync.isActive) return null;
      repo.updateCodeSubmission(
        submissionId,
        status: 'reviewed',
        reviewText: res.review,
        cardIds: res.cardIds,
      );
      ref.read(noticeProvider.notifier).show(
            '代码审查完成，已追加 ${res.cardIds.length} 张针对性复习卡（不计入每日 10 张）',
          );
      return res;
    } catch (e) {
      if (!ref.mounted || !sync.isActive || e is SyncBindingChanged) return null;
      repo.updateCodeSubmission(submissionId, status: 'failed');
      ref.read(noticeProvider.notifier).show('代码审查失败：$e', isError: true);
      return null;
    } finally {
      if (ref.mounted && sync.isActive) {
        _submissions.remove(task);
        refresh();
      }
    }
  }

  // ---- 算法与模拟面试登记 ----

  void toggleAlgorithm(PlanDay day, {required bool done, int minutes = 0, String note = ''}) {
    final sel = state.selection;
    if (sel == null || !canRegister(day)) return;
    try {
      _repo.setAlgorithmDone(sel.versionId, day, done: done, minutes: minutes, note: note);
      refresh();
    } on LearningRuleException catch (e) {
      ref.read(noticeProvider.notifier).show(e.message, isError: true);
    }
  }

  bool canRegister(PlanDay day) =>
      state.plan?.dayAt(day.day)?.taskId == day.taskId &&
      state.progress?.canStudy(day.day) == true && stillCurrent(state);

  void recordInterview(PlanDay day, {required String result, int? score, String note = ''}) {
    final sel = state.selection;
    if (sel == null || !canRegister(day)) return;
    _routeAction(() {
      _repo.recordInterview(sel.versionId, day, result: result, score: score, note: note);
      ref.read(noticeProvider.notifier).show('已登记 Day ${day.day} 模拟面试结果');
    });
  }

  // ---- 应用内学习助手 ----

  Future<void> askAssistant({required AssistantKind kind, String question = ''}) async {
    final task = state.task;
    if (_questions.containsKey(task)) return;
    final sync = ref.read(syncControllerProvider);
    _questions[task] = kind;
    _answers.remove(task);
    refresh();
    try {
      if (!sync.status.isBound) {
        _answers[task] = (kind: kind, reply: _offlineGuidance(kind), error: null);
        return;
      }
      final q = question.trim().isNotEmpty
          ? question.trim()
          : switch (kind) {
              AssistantKind.hint => '给我当前核心任务的最小实现提示，不要给完整答案。',
              AssistantKind.explain => '简要解释当前核心任务涉及的关键概念。',
              AssistantKind.catchup => '请结合我目前的计划进度、实际进度和推迟额度，给出追赶建议。',
            };
      final text = await sync.askAssistant(kind: kind, question: q);
      if (!ref.mounted || !sync.isActive) return;
      _answers[task] = (kind: kind, reply: text, error: null);
    } catch (e) {
      if (!ref.mounted || !sync.isActive || e is SyncBindingChanged) return;
      _answers[task] = (kind: kind, reply: null, error: '$e');
    } finally {
      if (ref.mounted && identical(sync, ref.read(syncControllerProvider))) {
        _questions.remove(task);
        if (state.task == task) refresh();
      }
    }
  }

  String _offlineGuidance(AssistantKind kind) {
    final p = state.progress;
    final d = state.currentDay;
    if (p == null || d == null) return '请先导入学习路线，再开启今日任务。';
    return switch (kind) {
      AssistantKind.catchup => '当前计划 Day ${p.plannedDay}，实际 Day ${p.actualDay ?? p.plannedDay}，'
          '落后 ${p.behindDays} 天，当前连续推迟 ${p.consecutivePostpones}/$kMaxPostponeDays 天（余 ${p.postponesRemaining} 次）。建议优先完成当前任务的核心编码与验收；'
          '也可在右侧学习 Agent 对话中直接调整路线或生成补充闪卡。',
      AssistantKind.hint => '当前任务「${d.title}」最小提示：先拆出最小数据结构与输入输出，围绕验收条件「${d.acceptance}」写出第一版可运行代码。',
      AssistantKind.explain => '当前任务重点围绕「${d.title}」（${d.phase}）。先完成资料阅读与闪卡抽背，再独立编码并提交代码审查。绑定同步服务后支持在线问答。',
    };
  }
}
