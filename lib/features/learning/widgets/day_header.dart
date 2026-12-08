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
  });

  final PlanVersion plan;
  final LearningProgress progress;
  final PlanDay day;
  final VoidCallback onOpenCalendar;
  final VoidCallback onPostpone;
  final VoidCallback onUndoPostpone;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final primaryText = dark ? const Color(0xFFF3F4F6) : const Color(0xFF111827);
    final mutedText = dark ? const Color(0xFF9CA3AF) : const Color(0xFF6B7280);
    final trackColor = dark ? const Color(0xFF374151) : const Color(0xFFE5E7EB);
    final fillColor = dark ? const Color(0xFF60A5FA) : const Color(0xFF334155);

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
                    'MY LEARNING SPACE',
                    style: TextStyle(
                      fontSize: 11,
                      letterSpacing: 1.1,
                      fontWeight: FontWeight.w500,
                      color: mutedText,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '今日学习',
                    style: TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.w700,
                      height: 1.2,
                      color: primaryText,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        plan.title,
                        style: TextStyle(fontSize: 14, color: mutedText),
                      ),
                      if (plan.isSample)
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: dark ? const Color(0xFF374151) : const Color(0xFFEFF6FF),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: dark ? const Color(0xFF4B5563) : const Color(0xFFBFDBFE),
                            ),
                          ),
                          child: Text(
                            '测试样例',
                            style: TextStyle(
                              fontSize: 11,
                              color: dark ? const Color(0xFF93C5FD) : const Color(0xFF1D4ED8),
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Tooltip(
              message: '学习日历与路线进度',
              child: IconButton(
                icon: Icon(FluentIcons.calendar, size: 20, color: mutedText),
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
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: primaryText,
                  ),
                ),
                if (progress.behindDays > 0)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: dark ? const Color(0xFF451A03) : const Color(0xFFFFF7ED),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: dark ? const Color(0xFF9A3412) : const Color(0xFFFDBA74),
                      ),
                    ),
                    child: Text(
                      '落后 ${progress.behindDays} 天',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: dark ? const Color(0xFFFDBA74) : const Color(0xFFC2410C),
                      ),
                    ),
                  ),
                if (progress.postponedToday)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: dark ? const Color(0xFF1E3A5F) : const Color(0xFFEFF6FF),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '今日已推迟',
                      style: TextStyle(
                        fontSize: 12,
                        color: dark ? const Color(0xFF93C5FD) : const Color(0xFF1D4ED8),
                      ),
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
                  style: TextStyle(fontSize: 13, color: mutedText),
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
        // 细长圆角总进度条
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: SizedBox(
            height: 5,
            child: Stack(
              fit: StackFit.expand,
              children: [
                ColoredBox(color: trackColor),
                FractionallySizedBox(
                  alignment: Alignment.centerLeft,
                  widthFactor: fraction,
                  child: ColoredBox(color: fillColor),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
