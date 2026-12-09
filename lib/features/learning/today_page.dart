import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/learning_navigation.dart';
import '../../app/providers.dart';
import '../../core/learning_day.dart';
import '../ai/ai_controller.dart';
import '../flashcards/models.dart';
import 'learning_controller.dart';
import 'plan_import.dart';
import 'postpone_rules.dart';
import 'widgets/acceptance_dialog.dart';
import 'widgets/code_submit_panel.dart';
import 'widgets/coding_timer.dart';
import 'widgets/core_task_card.dart';
import 'widgets/day_header.dart';
import 'widgets/learning_assistant_card.dart';

/// 今日页：工作台默认入口。
/// 窄屏（手机/窄窗）采用单列结构，对齐首页参考截图；宽屏（平板/桌面）采用主任务区 + 右侧统计与 AI 助手两栏布局。
class TodayPage extends ConsumerStatefulWidget {
  const TodayPage({super.key, this.wide = false});

  final bool wide;

  @override
  ConsumerState<TodayPage> createState() => _TodayPageState();
}

class _TodayPageState extends ConsumerState<TodayPage> {
  bool _showCodingTools = false;

  Future<void> _handleAcceptance(LearningState st) async {
    final day = st.currentDay;
    if (day == null) return;
    final summary = await showAcceptanceDialog(context, day: day);
    if (summary == null || !mounted) return;
    final current = ref.read(learningControllerProvider);
    if (current.selection?.instanceId != st.selection?.instanceId || current.currentDay?.taskId != day.taskId) {
      ref.read(noticeProvider.notifier).show('当前任务已更新，请重新确认验收');
      return;
    }
    ref.read(learningControllerProvider.notifier).confirmAcceptance(summary);
  }

  void _showCalendarDialog(LearningState st) {
    final p = st.progress;
    final plan = st.plan;
    if (p == null || plan == null) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => ContentDialog(
        title: const Text('学习日历与进度概览'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _kv('今日上海学习日', formatDayKey(p.todayKey)),
            _kv('路线开始日', formatDayKey(p.startDayKey)),
            _kv('预计结束日', formatDayKey(p.endDayKey)),
            _kv('计划进度', 'Day ${p.plannedDay} / ${plan.totalDays}'),
            _kv('实际任务', p.actualDay == null ? '今日已验收' : 'Day ${p.actualDay}'),
            _kv('落后天数', '${p.behindDays} 天'),
            _kv('推迟状态', '累计 ${p.postponesUsed} 天 · 当前连续 ${p.consecutivePostpones}/$kMaxPostponeDays 天（余 ${p.postponesRemaining} 天）'),
            _kv('今日已记录用时', '${st.totalStudyMinutesToday} 分钟（预算 $kDailyBudgetMinutes 分钟，超出仅统计）'),
          ],
        ),
        actions: [
          Button(
            onPressed: () {
              Navigator.of(ctx).pop();
              ref.read(learningNavProvider.notifier).selectTab(LearningTab.route);
            },
            child: const Text('查看完整路线'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Widget _kv(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          children: [
            SizedBox(width: 112, child: Text(k, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500))),
            Expanded(child: Text(v, style: const TextStyle(fontSize: 13))),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(learningControllerProvider);
    final syncStatus = ref.watch(syncStatusProvider);
    final ctl = ref.read(learningControllerProvider.notifier);
    final theme = FluentTheme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final pageBg = dark ? const Color(0xFF1B1C1F) : const Color(0xFFF7F8FA);

    if (!st.hasPlan || st.currentDay == null || st.progress == null || st.plan == null) {
      return ColoredBox(
        color: pageBg,
        child: _EmptyPlanView(
          onChatGenerate: () {
            ref.read(aiControllerProvider.notifier).openWithDraft(
                  '请帮我生成并导入一条学习路线（告诉我你的学习主题、总天数和每天可用时长即可）：',
                );
          },
          onImportFile: () async {
            final res = await FilePicker.pickFiles(
              dialogTitle: '选择学习路线 Markdown',
              type: FileType.custom,
              allowedExtensions: const ['md', 'markdown', 'txt'],
            );
            final path = res?.files.single.path;
            if (path == null || !mounted) return;
            try {
              final text = await File(path).readAsString();
              if (!mounted) return;
              final plan = ctl.importAndSelectPlan(text);
              ref.read(noticeProvider.notifier).show('已导入路线「${plan.title}」（${plan.totalDays} 天）');
            } on PlanImportException catch (e) {
              ref.read(noticeProvider.notifier).show(e.toString(), isError: true, title: '路线校验未通过');
            } catch (e) {
              ref.read(noticeProvider.notifier).show('导入失败：$e', isError: true);
            }
          },
          onGoRoute: () => ref.read(learningNavProvider.notifier).selectTab(LearningTab.route),
          onGoSettings: () => ref.read(learningNavProvider.notifier).openSettings(section: 'sync'),
        ),
      );
    }

    final plan = st.plan!;
    final progress = st.progress!;
    final day = st.currentDay!;
    final cardStats = st.cardStats;
    final newTotal = cardStats == null || cardStats.newTotal == 0 ? kDailyNewCards : cardStats.newTotal;
    final newLearned = cardStats?.newLearned ?? 0;
    final extraTotal = cardStats?.extraTotal ?? 0;
    final oldDue = cardStats?.oldDue ?? 0;

    final header = DayHeader(
      plan: plan,
      progress: progress,
      day: day,
      onOpenCalendar: () => _showCalendarDialog(st),
      onPostpone: ctl.postponeToday,
      onUndoPostpone: ctl.undoPostponeToday,
    );

    final coreCard = AnimatedSwitcher(
      duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 150),
      layoutBuilder: (current, previous) => Stack(alignment: Alignment.topCenter, children: [
        for (final child in previous)
          Positioned(top: 0, left: 0, right: 0, child: IgnorePointer(child: ExcludeSemantics(child: child))),
        ?current,
      ]),
      child: CoreTaskCard(
        key: ValueKey((st.selection?.instanceId, day.taskId)),
        day: day,
        progress: progress,
        todoDone: st.todoDone,
        allTodosDone: st.allTodosDone,
        canConfirmAcceptance: st.canConfirmAcceptance,
        onToggleTodo: ctl.toggleTodo,
        onOpenFlashcards: () => ref.read(learningNavProvider.notifier).openReview(),
        onOpenReference: (refStr) => openLearningReference(ref, refStr, plan: plan),
        unavailableReferences: {for (final entry in plan.sharedReferences.entries) if (entry.value.fileId == null) entry.key},
        onConfirmAcceptance: () => _handleAcceptance(st),
      ),
    );

    final statsGrid = _StatsGrid(
      newLearned: newLearned,
      newTotal: newTotal,
      extraTotal: extraTotal,
      oldDue: oldDue,
      batchStatus: syncStatus.dailyBatchStatus,
      batchReady: cardStats?.batchReady ?? false,
      postponedToday: progress.postponedToday,
      codingMinutes: st.codingMinutesToday,
      codingTarget: st.codingTargetMinutes,
      algorithmDone: st.algorithmDone,
      algorithmTotal: st.algorithmTotal,
      nextAlgorithm: st.nextAlgorithmDay?.algorithm,
      nextInterviewDays: st.daysUntilNextInterview,
      nextInterviewTopic: st.nextInterviewDay?.interview,
      onTapFlashcards: () => ref.read(learningNavProvider.notifier).openReview(),
      onRetryDailyBatch: () => ref.read(syncControllerProvider).retryDailyCards(),
      onTapCoding: () => setState(() => _showCodingTools = !_showCodingTools),
      onTapAlgorithm: () => ref.read(learningNavProvider.notifier).selectTab(LearningTab.growth),
      onTapInterview: () => ref.read(learningNavProvider.notifier).selectTab(LearningTab.growth),
    );

    final codingTools = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        CodingTimerPanel(
          recordedMinutes: st.codingMinutesToday,
          targetMinutes: st.codingTargetMinutes,
          running: st.timerRunning,
          elapsedSeconds: st.timerElapsedSeconds,
          onStart: ctl.startCodingTimer,
          onPause: ctl.pauseCodingTimer,
          onFinish: ctl.finishCodingTimer,
          onManualAdd: ctl.addManualCodingMinutes,
        ),
        const SizedBox(height: 12),
        CodeSubmitPanel(
          submitting: st.submittingCode,
          recentSubmissions: st.codeSubmissions,
          onSubmit: (lang, code) async {
            await ctl.submitCode(language: lang, code: code);
          },
          onOpenReviewCards: () => ref.read(learningNavProvider.notifier).openReview(deckId: kReviewDeckId),
        ),
      ],
    );

    final assistantCard = LearningAssistantCard(
      day: day,
      progress: progress,
      busy: st.assistantBusy,
      activeKind: st.assistantKind,
      reply: st.assistantReply,
      error: st.assistantError,
      onAsk: (kind, q) => ctl.askAssistant(kind: kind, question: q),
    );

    return ColoredBox(
      color: pageBg,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final twoPane = widget.wide && constraints.maxWidth >= 880;
          if (twoPane) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  flex: 6,
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(24, 20, 14, 28),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        header,
                        const SizedBox(height: 16),
                        coreCard,
                        const SizedBox(height: 14),
                        codingTools,
                      ],
                    ),
                  ),
                ),
                Expanded(
                  flex: 4,
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(10, 20, 24, 28),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        statsGrid,
                        const SizedBox(height: 14),
                        assistantCard,
                      ],
                    ),
                  ),
                ),
              ],
            );
          }

          return SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    header,
                    const SizedBox(height: 14),
                    coreCard,
                    const SizedBox(height: 14),
                    statsGrid,
                    if (_showCodingTools || st.timerRunning || st.timerElapsedSeconds > 0) ...[
                      const SizedBox(height: 14),
                      codingTools,
                    ] else ...[
                      const SizedBox(height: 10),
                      Button(
                        onPressed: () => setState(() => _showCodingTools = true),
                        child: const Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(FluentIcons.code, size: 14),
                            SizedBox(width: 8),
                            Text('展开编码计时与代码提交审查'),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 14),
                    assistantCard,
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _StatsGrid extends StatelessWidget {
  const _StatsGrid({
    required this.newLearned,
    required this.newTotal,
    required this.extraTotal,
    required this.oldDue,
    required this.batchStatus,
    required this.batchReady,
    required this.postponedToday,
    required this.codingMinutes,
    required this.codingTarget,
    required this.algorithmDone,
    required this.algorithmTotal,
    required this.nextAlgorithm,
    required this.nextInterviewDays,
    required this.nextInterviewTopic,
    required this.onTapFlashcards,
    required this.onRetryDailyBatch,
    required this.onTapCoding,
    required this.onTapAlgorithm,
    required this.onTapInterview,
  });

  final int newLearned;
  final int newTotal;
  final int extraTotal;
  final int oldDue;
  final String? batchStatus;
  final bool batchReady;
  final bool postponedToday;
  final int codingMinutes;
  final int codingTarget;
  final int algorithmDone;
  final int algorithmTotal;
  final String? nextAlgorithm;
  final int? nextInterviewDays;
  final String? nextInterviewTopic;
  final VoidCallback onTapFlashcards;
  final VoidCallback onRetryDailyBatch;
  final VoidCallback onTapCoding;
  final VoidCallback onTapAlgorithm;
  final VoidCallback onTapInterview;

  @override
  Widget build(BuildContext context) {
    final flashcardSub = postponedToday
        ? '今日已推迟 · 旧卡待复习 $oldDue 张'
        : extraTotal > 0
            ? '旧卡待复习 $oldDue 张 · +$extraTotal 追加卡'
            : '旧卡待复习 $oldDue 张';

    final cards = [
      _StatTile(
        title: '今日新增闪卡',
        value: postponedToday ? '推迟' : (batchReady ? '$newLearned / $newTotal' : '0 / $newTotal'),
        subtitle: batchStatus == 'failed' && !batchReady ? '生成失败，点击重试' : flashcardSub,
        progress: postponedToday ? null : (newTotal == 0 ? 0 : (newLearned / newTotal).clamp(0.0, 1.0)),
        progressColor: const Color(0xFF16A34A),
        onTap: batchStatus == 'failed' && !batchReady ? onRetryDailyBatch : onTapFlashcards,
      ),
      _StatTile(
        title: '独立编码时间',
        value: '$codingMinutes min',
        subtitle: '目标 $codingTarget 分钟',
        progress: codingTarget <= 0 ? 0 : (codingMinutes / codingTarget).clamp(0.0, 1.0),
        progressColor: const Color(0xFF334155),
        onTap: onTapCoding,
      ),
      _StatTile(
        title: '算法掌握',
        value: '$algorithmDone / $algorithmTotal',
        subtitle: nextAlgorithm == null ? '已全部完成' : '下次：$nextAlgorithm',
        onTap: onTapAlgorithm,
      ),
      _StatTile(
        title: '下一次模拟面试',
        value: nextInterviewDays == null ? '已完成' : '$nextInterviewDays 天',
        subtitle: nextInterviewTopic ?? '所有面试已登记',
        onTap: onTapInterview,
      ),
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        final cols = constraints.maxWidth >= 300 ? 2 : 1;
        if (cols == 1) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < cards.length; i++) ...[
                if (i > 0) const SizedBox(height: 10),
                cards[i],
              ],
            ],
          );
        }
        return Column(
          children: [
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: cards[0]),
                  const SizedBox(width: 10),
                  Expanded(child: cards[1]),
                ],
              ),
            ),
            const SizedBox(height: 10),
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: cards[2]),
                  const SizedBox(width: 10),
                  Expanded(child: cards[3]),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _StatTile extends StatelessWidget {
  const _StatTile({
    required this.title,
    required this.value,
    required this.subtitle,
    this.progress,
    this.progressColor,
    required this.onTap,
  });

  final String title;
  final String value;
  final String subtitle;
  final double? progress;
  final Color? progressColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final cardBg = dark ? const Color(0xFF26282C) : const Color(0xFFFFFFFF);
    final borderColor = dark ? const Color(0xFF383B42) : const Color(0xFFE5E7EB);
    final primary = dark ? const Color(0xFFF3F4F6) : const Color(0xFF111827);
    final muted = dark ? const Color(0xFF9CA3AF) : const Color(0xFF6B7280);
    final track = dark ? const Color(0xFF374151) : const Color(0xFFE5E7EB);

    return GestureDetector(
      onTap: onTap,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: cardBg,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: borderColor),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: TextStyle(fontSize: 12.5, color: muted)),
              const SizedBox(height: 8),
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(
                  value,
                  style: TextStyle(fontSize: 26, fontWeight: FontWeight.w700, height: 1.15, color: primary),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                subtitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: muted),
              ),
              if (progress != null) ...[
                const SizedBox(height: 10),
                ClipRRect(
                  borderRadius: BorderRadius.circular(3),
                  child: SizedBox(
                    height: 5,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        ColoredBox(color: track),
                        FractionallySizedBox(
                          alignment: Alignment.centerLeft,
                          widthFactor: progress!.clamp(0.0, 1.0),
                          child: ColoredBox(color: progressColor ?? const Color(0xFF16A34A)),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyPlanView extends StatelessWidget {
  const _EmptyPlanView({
    required this.onChatGenerate,
    required this.onImportFile,
    required this.onGoRoute,
    required this.onGoSettings,
  });

  final VoidCallback onChatGenerate;
  final VoidCallback onImportFile;
  final VoidCallback onGoRoute;
  final VoidCallback onGoSettings;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final muted = dark ? const Color(0xFF9CA3AF) : const Color(0xFF6B7280);
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('欢迎来到 Flstudy 学习工作台', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700)),
              const SizedBox(height: 8),
              Text(
                '当前尚未载入学习路线。你可以直接让右侧学习 Agent 通过对话生成或导入路线，也可以选择本地 Markdown 路线文件。',
                style: TextStyle(fontSize: 13.5, height: 1.5, color: muted),
              ),
              const SizedBox(height: 18),
              FilledButton(
                onPressed: onChatGenerate,
                child: const Text('用 AI 对话生成或导入路线'),
              ),
              const SizedBox(height: 10),
              Button(
                onPressed: onImportFile,
                child: const Text('导入本地 Markdown 路线'),
              ),
              const SizedBox(height: 10),
              Button(
                onPressed: onGoRoute,
                child: const Text('前往路线页管理已有路线'),
              ),
              const SizedBox(height: 10),
              Button(
                onPressed: onGoSettings,
                child: const Text('前往设置绑定同步账号'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
