import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/learning_navigation.dart';
import '../../app/linkified_text.dart';
import '../../app/platform_text_menu.dart';
import '../../app/providers.dart';
import '../../core/learning_day.dart';
import 'learning_controller.dart';
import 'plan_import.dart';

/// 成长页：查看核心任务验收、推迟记录、独立编码与审查记录、复习历史、算法训练和模拟面试登记。
/// Android 手机端设置入口在本页右上角（[showSettingsAction] 为 true）。
class GrowthPage extends ConsumerWidget {
  const GrowthPage({super.key, this.showSettingsAction = false});

  final bool showSettingsAction;

  Future<void> _showInterviewDialog(BuildContext context, WidgetRef ref, PlanDay day, Map<String, Object?>? existing) async {
    final resultCtrl = TextEditingController(text: existing?['result'] as String? ?? '通过');
    final scoreCtrl = TextEditingController(text: existing?['score']?.toString() ?? '');
    final noteCtrl = TextEditingController(text: existing?['note'] as String? ?? '');
    final original = ref.read(learningControllerProvider);
    final repo = ref.read(learningRepositoryProvider);
    String? error;
    await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, update) => ContentDialog(
        title: Text('登记模拟面试 · Day ${day.day}'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (error != null) InfoBar(title: Text(error!), severity: InfoBarSeverity.warning),
              Text('主题：${day.interview}', style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
              const SizedBox(height: 4),
              const Text('说明：模拟面试由专人线下辅助，应用仅登记计划与结果。', style: TextStyle(fontSize: 12)),
              const SizedBox(height: 10),
              const Text('面试结果', style: TextStyle(fontSize: 13)),
              const SizedBox(height: 4),
              TextBox(
                controller: resultCtrl,
                selectionControls: platformTextSelectionControls(),
                magnifierConfiguration: platformTextMagnifierConfiguration(),
                contextMenuBuilder: platformTextContextMenuBuilder,
                placeholder: '如：通过 / 需复盘',
              ),
              const SizedBox(height: 8),
              const Text('评分（可选）', style: TextStyle(fontSize: 13)),
              const SizedBox(height: 4),
              TextBox(
                controller: scoreCtrl,
                selectionControls: platformTextSelectionControls(),
                magnifierConfiguration: platformTextMagnifierConfiguration(),
                contextMenuBuilder: platformTextContextMenuBuilder,
                placeholder: '0 - 100',
              ),
              const SizedBox(height: 8),
              const Text('复盘备注', style: TextStyle(fontSize: 13)),
              const SizedBox(height: 4),
              TextBox(
                controller: noteCtrl,
                selectionControls: platformTextSelectionControls(),
                magnifierConfiguration: platformTextMagnifierConfiguration(),
                contextMenuBuilder: platformTextContextMenuBuilder,
                minLines: 2,
                maxLines: 4,
                placeholder: '记录薄弱点与改进方向…',
              ),
            ],
          ),
        ),
        actions: [
          Button(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(
            onPressed: () {
              if (!context.mounted || !identical(repo, ref.read(learningRepositoryProvider))) {
                update(() => error = '账号已切换，请保留输入并关闭窗口');
                return;
              }
              final ctl = ref.read(learningControllerProvider.notifier);
              ctl.refresh();
              if (!ctl.stillCurrent(original) || !ctl.canRegister(day) ||
                  !mapEquals(existing, ref.read(learningControllerProvider).interviewRecords[day.day])) {
                update(() => error = '路线或面试记录已更新，请保留输入并重新确认');
                return;
              }
              final score = int.tryParse(scoreCtrl.text.trim());
              if (scoreCtrl.text.trim().isNotEmpty && (score == null || score < 0 || score > 100)) {
                update(() => error = '请填写 0 到 100 之间的整数评分，或留空');
                return;
              }
              ctl.recordInterview(day,
                result: resultCtrl.text.trim().isEmpty ? '已完成' : resultCtrl.text.trim(),
                score: score, note: noteCtrl.text.trim(),
              );
              Navigator.of(ctx).pop(true);
            },
            child: const Text('保存登记'),
          ),
        ],
      )),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final st = ref.watch(learningControllerProvider);
    final syncStatus = ref.watch(syncStatusProvider);
    final reviewRepo = ref.watch(reviewRepositoryProvider);
    final reviewsByDay = reviewRepo.reviewsPerDay(days: 14);
    final recentLogs = reviewRepo.history(limit: 20);
    final theme = FluentTheme.of(context);
    final res = theme.resources;
    final pageBg = theme.scaffoldBackgroundColor;
    final muted = res.textFillColorSecondary;

    Widget sectionCard(String title, Widget child, {String? trailing}) => Card(
          padding: const EdgeInsets.all(16),
          borderRadius: BorderRadius.circular(8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(title, style: theme.typography.bodyStrong?.copyWith(fontSize: 15)),
                  ),
                  if (trailing != null) Text(trailing, style: theme.typography.caption?.copyWith(color: muted)),
                ],
              ),
              const SizedBox(height: 10),
              child,
            ],
          ),
        );

    final plan = st.plan;
    final progress = st.progress;
    final archived = ref.read(learningRepositoryProvider).revisionAcceptances();

    return ColoredBox(
      color: pageBg,
      child: PlatformSelectionArea(
        child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 28),
        children: [
          // 页头：手机端设置入口固定在「成长」页右上角
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('成长记录', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
                    Text(
                      syncStatus.isBound
                          ? '账号：${syncStatus.accountName ?? syncStatus.accountId} · ${syncStatus.connection.label}'
                          : '本机离线学习（可在设置中绑定同步账号）',
                      style: TextStyle(fontSize: 12.5, color: muted),
                    ),
                  ],
                ),
              ),
              if (showSettingsAction)
                Tooltip(
                  message: '设置',
                  child: Button(
                    key: const ValueKey('mobile-growth-settings-btn'),
                    onPressed: () => ref.read(learningNavProvider.notifier).openSettings(),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(FluentIcons.settings, size: 15),
                        SizedBox(width: 6),
                        Text('设置'),
                      ],
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 14),
          // 概览数字
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              _MiniStat(label: '已验收天数', value: '${st.acceptedDays.length} / ${plan?.totalDays ?? 0}'),
              _MiniStat(label: '累计推迟', value: '${st.postponeDayKeys.length} 天'),
              _MiniStat(label: '今日总用时', value: '${st.totalStudyMinutesToday} min'),
              _MiniStat(label: '算法完成', value: '${st.algorithmDone} / ${st.algorithmTotal}'),
              _MiniStat(label: '面试已登记', value: '${st.interviewRecords.length} / ${plan?.interviewDays.length ?? 0}'),
              _MiniStat(label: '近14天答卡', value: '${reviewsByDay.values.fold(0, (a, b) => a + b)} 次'),
            ],
          ),
          const SizedBox(height: 14),

          // 核心任务验收记录
          sectionCard(
            '核心任务验收记录',
            st.acceptances.isEmpty
                ? Text('暂无验收记录，在「今日」完成全部 Todo 后提交结果摘要即可验收。', style: TextStyle(fontSize: 13, color: muted))
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final a in st.acceptances.reversed.take(10))
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 5),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(FluentIcons.completed_solid, size: 14, color: res.systemFillColorSuccess),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text('Day ${a['day']} · ${plan?.dayAt(a['day'] as int)?.title ?? ''}',
                                        style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                                    LinkifiedText(a['summary'] as String? ?? '', style: TextStyle(fontSize: 12.5, color: muted)),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
            trailing: '共 ${st.acceptances.length} 项',
          ),
          const SizedBox(height: 12),
          if (archived.isNotEmpty) ...[
            sectionCard('旧版本验收', Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              for (final item in archived)
                Padding(padding: const EdgeInsets.only(bottom: 6), child: Text('Day ${item.day} · ${item.title}\n${item.summary}')),
            ])),
            const SizedBox(height: 12),
          ],

          // 推迟记录
          sectionCard(
            '推迟记录',
            st.postponeDayKeys.isEmpty
                ? Text('尚未使用推迟额度，最多可推迟 3 天。', style: TextStyle(fontSize: 13, color: muted))
                : Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (final dk in st.postponeDayKeys)
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                          decoration: BoxDecoration(
                            color: res.cardBackgroundFillColorSecondary,
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(color: res.cardStrokeColorDefault),
                          ),
                          child: Text(formatDayKey(dk), style: theme.typography.body?.copyWith(fontSize: 13)),
                        ),
                    ],
                  ),
            trailing: '连续 ${progress?.consecutivePostpones ?? 0} / 3 天',
          ),
          const SizedBox(height: 12),

          // 算法训练
          if (plan != null && plan.algorithmDays.isNotEmpty) ...[
            sectionCard(
              '算法训练',
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final d in plan.algorithmDays)
                    Builder(
                      builder: (context) {
                        final rec = st.algorithmRecords[d.day];
                        final done = (rec?['done'] as int? ?? 0) == 1;
                        final unlocked = progress?.canStudy(d.day) == true;
                        final dateStr = progress == null ? '' : formatDayKey(progress.dayKeyOfPlanDay(d.day));
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Row(
                            children: [
                              Checkbox(
                                checked: done,
                                onChanged: unlocked
                                    ? (v) => ref.read(learningControllerProvider.notifier).toggleAlgorithm(
                                          d,
                                          done: v == true,
                                          minutes: v == true ? 20 : 0,
                                        )
                                    : null,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Day ${d.day} · ${d.algorithm}',
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    decoration: done ? TextDecoration.lineThrough : null,
                                    color: done ? muted : null,
                                  ),
                                ),
                              ),
                              Text(dateStr, style: TextStyle(fontSize: 12, color: muted)),
                            ],
                          ),
                        );
                      },
                    ),
                ],
              ),
              trailing: '${st.algorithmDone} / ${st.algorithmTotal}',
            ),
            const SizedBox(height: 12),
          ],

          // 模拟面试计划与线下结果登记
          if (plan != null && plan.interviewDays.isNotEmpty) ...[
            sectionCard(
              '模拟面试计划与登记',
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final d in plan.interviewDays)
                    Builder(
                      builder: (context) {
                        final rec = st.interviewRecords[d.day];
                        final dateStr = progress == null ? '' : formatDayKey(progress.dayKeyOfPlanDay(d.day));
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 5),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text('Day ${d.day} · ${d.interview}',
                                        style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                                    LinkifiedText(
                                      rec == null
                                          ? '计划日期：$dateStr · 未登记'
                                          : '结果：${rec['result']}${rec['score'] != null ? '（${rec['score']} 分）' : ''}'
                                              '${(rec['note'] as String? ?? '').isNotEmpty ? ' · ${rec['note']}' : ''}',
                                      style: TextStyle(fontSize: 12.5, color: muted),
                                    ),
                                  ],
                                ),
                              ),
                              Button(
                                onPressed: progress?.canStudy(d.day) == true ? () => _showInterviewDialog(context, ref, d, rec) : null,
                                child: Text(rec == null ? '登记结果' : '修改'),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                ],
              ),
            ),
            const SizedBox(height: 12),
          ],

          // 独立编码与代码提交历史
          sectionCard(
            '独立编码与代码审查',
            st.codingSessions.isEmpty && st.codeSubmissions.isEmpty
                ? Text('暂无编码记录。', style: TextStyle(fontSize: 13, color: muted))
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final s in st.codingSessions.take(8))
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 3),
                          child: Text(
                            '编码计时 · Day ${s['day']} · ${s['minutes']} 分钟（${formatDayKey(s['day_key'] as int)}）',
                            style: const TextStyle(fontSize: 13),
                          ),
                        ),
                      for (final sub in st.codeSubmissions.take(8))
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 3),
                          child: Text(
                            '代码提交 · Day ${sub['day']} (${sub['language']}) · 状态：${sub['status']}',
                            style: const TextStyle(fontSize: 13),
                          ),
                        ),
                    ],
                  ),
          ),
          const SizedBox(height: 12),

          // 最近闪卡复习历史
          sectionCard(
            '最近复习历史',
            recentLogs.isEmpty
                ? Text('暂无闪卡答题历史。', style: TextStyle(fontSize: 13, color: muted))
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final l in recentLogs.take(10))
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 3),
                          child: Text(
                            '卡片 ${l['card_id']} · ${switch (l['rating']) {
                              'familiar' || 'remembered' => '熟悉',
                              'fuzzy' => '模糊',
                              _ => '忘记',
                            }}'
                            '${l['schedule_applied'] == 0 ? '（仅保留历史）' : ''}',
                            style: const TextStyle(fontSize: 13),
                          ),
                        ),
                    ],
                  ),
            trailing: '显示最近 ${recentLogs.take(10).length} 条',
          ),
        ],
        ),
      ),
    );
  }
}

class _MiniStat extends StatelessWidget {
  const _MiniStat({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    return ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 112),
      child: Card(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        borderRadius: BorderRadius.circular(8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: theme.typography.caption?.copyWith(color: theme.resources.textFillColorSecondary),
            ),
            const SizedBox(height: 4),
            Text(value, style: theme.typography.bodyStrong?.copyWith(fontSize: 16, fontWeight: FontWeight.w700)),
          ],
        ),
      ),
    );
  }
}
