import 'package:fluent_ui/fluent_ui.dart';

import '../plan_import.dart';
import '../postpone_rules.dart';
import 'postpone_button.dart';

/// 今日页顶部标题区、Day 行（实际 Day、阶段、落后天数、推迟按钮）与总进度条。
class DayHeader extends StatelessWidget {
  const DayHeader({
    super.key,
    required this.plan,
    required this.progress,
    required this.day,
    required this.onOpenCalendar,
    required this.onPostpone,
    required this.onUndoPostpone,
    this.sidePaneVisible,
    this.onToggleSidePane,
  });

  final PlanVersion plan;
  final LearningProgress progress;
  final PlanDay day;
  final VoidCallback onOpenCalendar;
  final VoidCallback onPostpone;
  final VoidCallback onUndoPostpone;
  final bool? sidePaneVisible;
  final VoidCallback? onToggleSidePane;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final res = theme.resources;
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    final primaryText = res.textFillColorPrimary;
    final mutedText = res.textFillColorSecondary;
    final cautionText = res.systemFillColorCaution;

    final fraction = (progress.displayDay / plan.totalDays).clamp(0.0, 1.0);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 顶部小标 + 标题 + 日历入口
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '今日学习',
                    style: theme.typography.title?.copyWith(color: primaryText),
                  ),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        plan.title,
                        style: theme.typography.body?.copyWith(color: mutedText),
                      ),
                      if (plan.isSample)
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: accent.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Text(
                            '测试样例',
                            style: theme.typography.caption?.copyWith(
                              fontSize: 11,
                              color: accent,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (onToggleSidePane != null) ...[
              Tooltip(
                message: sidePaneVisible == false ? '显示统计与学习助手栏' : '隐藏统计与学习助手栏',
                child: IconButton(
                  key: const ValueKey('today-toggle-side-pane-button'),
                  icon: Icon(
                    sidePaneVisible == false ? FluentIcons.open_pane : FluentIcons.close_pane,
                    size: 18,
                    color: sidePaneVisible == false ? accent : mutedText,
                  ),
                  onPressed: onToggleSidePane,
                ),
              ),
              const SizedBox(width: 2),
            ],
            Tooltip(
              message: '学习日历与路线进度',
              child: IconButton(
                icon: Icon(FluentIcons.calendar, size: 18, color: mutedText),
                onPressed: onOpenCalendar,
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        // Day 行：实际 Day / 总天数 + 落后徽标 + 阶段名 + 推迟按钮（支持窄屏与大字自动折行）
        Wrap(
          spacing: 10,
          runSpacing: 8,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  'Day ${progress.displayDay} / ${plan.totalDays}',
                  style: theme.typography.bodyStrong?.copyWith(fontSize: 15, color: primaryText),
                ),
                if (progress.behindDays > 0)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: res.systemFillColorCautionBackground,
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(color: cautionText.withValues(alpha: 0.4)),
                    ),
                    child: Text(
                      '落后 ${progress.behindDays} 天',
                      style: theme.typography.caption?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: cautionText,
                      ),
                    ),
                  ),
                if (progress.paused || progress.notStarted || progress.postponedToday || !progress.todayDone)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: accent.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      progress.statusLabel,
                      style: theme.typography.caption?.copyWith(color: accent),
                    ),
                  ),
              ],
            ),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  day.phase,
                  style: theme.typography.caption?.copyWith(fontSize: 13, color: mutedText),
                ),
                PostponeButton(
                  progress: progress,
                  onPostpone: onPostpone,
                  onUndoPostpone: onUndoPostpone,
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 8),
        ProgressBar(value: fraction * 100),
      ],
    );
  }
}
