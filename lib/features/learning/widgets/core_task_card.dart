import 'package:fluent_ui/fluent_ui.dart';

import '../plan_import.dart';
import '../postpone_rules.dart';

/// 今日核心目标卡片：标题、描述、关联资料入口、可勾选 Todo（含分钟数）和全部勾完后的「确认验收」按钮。
class CoreTaskCard extends StatelessWidget {
  const CoreTaskCard({
    super.key,
    required this.day,
    required this.progress,
    required this.todoDone,
    required this.allTodosDone,
    required this.canConfirmAcceptance,
    required this.onToggleTodo,
    required this.onOpenFlashcards,
    required this.onOpenReference,
    this.unavailableReferences = const {},
    required this.onConfirmAcceptance,
  });

  final PlanDay day;
  final LearningProgress progress;
  final Map<String, bool> todoDone;
  final bool allTodosDone;
  final bool canConfirmAcceptance;
  final ValueChanged<PlanTodo> onToggleTodo;
  final VoidCallback onOpenFlashcards;
  final ValueChanged<String> onOpenReference;
  final Set<String> unavailableReferences;
  final VoidCallback onConfirmAcceptance;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final cardBg = dark ? const Color(0xFF26282C) : const Color(0xFFFFFFFF);
    final borderColor = dark ? const Color(0xFF383B42) : const Color(0xFFE5E7EB);
    final primaryText = dark ? const Color(0xFFF3F4F6) : const Color(0xFF111827);
    final secondaryText = dark ? const Color(0xFFD1D5DB) : const Color(0xFF374151);
    final mutedText = dark ? const Color(0xFF9CA3AF) : const Color(0xFF6B7280);
    const doneGreen = Color(0xFF16A34A);

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                '今日核心目标',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: mutedText),
              ),
              const Spacer(),
              Text(
                '计划 ${day.totalMinutes} min',
                style: TextStyle(fontSize: 12, color: mutedText),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            day.title,
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w700,
              height: 1.3,
              color: primaryText,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            day.description,
            style: TextStyle(fontSize: 14, height: 1.5, color: secondaryText),
          ),
          const SizedBox(height: 10),
          // 验收条件提示
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: dark ? const Color(0xFF1F2125) : const Color(0xFFF9FAFB),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: borderColor),
            ),
            child: Text(
              '验收条件：${day.acceptance}',
              style: TextStyle(fontSize: 12.5, height: 1.45, color: mutedText),
            ),
          ),
          if (day.references.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final ref in day.references)
                  Button(
                    style: ButtonStyle(
                      padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 10, vertical: 5)),
                      shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: BorderRadius.circular(10))),
                    ),
                    onPressed: unavailableReferences.contains(ref) ? null : () => onOpenReference(ref),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(FluentIcons.reading_mode, size: 12),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            unavailableReferences.contains(ref) ? '$ref · 未随路线共享' : ref,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 14),
          Container(height: 1, color: borderColor),
          const SizedBox(height: 8),
          // Todo 列表：完成项绿色圆圈对勾 + 删除线；未完成项灰色圆点；右侧显示分钟数
          for (final todo in day.todos)
            _TodoRow(
              todo: todo,
              done: todoDone[todo.id] == true,
              primaryText: primaryText,
              mutedText: mutedText,
              doneGreen: doneGreen,
              onTap: () {
                if (todo.category == TodoCategory.flashcard) {
                  onOpenFlashcards();
                } else {
                  onToggleTodo(todo);
                }
              },
            ),
          if (progress.todayDone) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: dark ? const Color(0xFF052E16) : const Color(0xFFF0FDF4),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: dark ? const Color(0xFF166534) : const Color(0xFFBBF7D0),
                ),
              ),
              child: Row(
                children: [
                  const Icon(FluentIcons.check_mark, size: 15, color: doneGreen),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      progress.finished
                          ? '全部 ${progress.totalDays} 天学习路线已完成验收！'
                          : '今日任务已验收完成。不可提前学后续课程，可在「路线」页预览明日安排。',
                      style: TextStyle(
                        fontSize: 13,
                        color: dark ? const Color(0xFF86EFAC) : const Color(0xFF15803D),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ] else if (canConfirmAcceptance) ...[
            const SizedBox(height: 14),
            FilledButton(
              style: ButtonStyle(
                padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 16, vertical: 11)),
                shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: BorderRadius.circular(10))),
              ),
              onPressed: onConfirmAcceptance,
              child: const Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(FluentIcons.completed_solid, size: 15),
                  SizedBox(width: 8),
                  Text('确认验收', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                ],
              ),
            ),
          ] else if (allTodosDone) ...[
            const SizedBox(height: 10),
            Text(
              '全部 Todo 已完成，等待课程到期后可确认验收。',
              style: TextStyle(fontSize: 12.5, color: mutedText),
            ),
          ],
        ],
      ),
    );
  }
}

class _TodoRow extends StatelessWidget {
  const _TodoRow({
    required this.todo,
    required this.done,
    required this.primaryText,
    required this.mutedText,
    required this.doneGreen,
    required this.onTap,
  });

  final PlanTodo todo;
  final bool done;
  final Color primaryText;
  final Color mutedText;
  final Color doneGreen;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isFlashcard = todo.category == TodoCategory.flashcard;
    final duration = MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 140);
    return Button(
      onPressed: onTap,
      style: const ButtonStyle(padding: WidgetStatePropertyAll(EdgeInsets.symmetric(vertical: 8, horizontal: 3))),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
            AnimatedContainer(
              duration: duration,
              width: 18,
              height: 18,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: done ? doneGreen : const Color(0xFF6B7280),
              ),
              alignment: Alignment.center,
              child: AnimatedOpacity(
                opacity: done ? 1 : 0,
                duration: duration,
                child: const Icon(FluentIcons.check_mark, size: 11, color: Colors.white),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Wrap(
                spacing: 6,
                runSpacing: 2,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    todo.title,
                    style: TextStyle(
                      fontSize: 14.5,
                      color: done ? mutedText : primaryText,
                      decoration: done ? TextDecoration.lineThrough : TextDecoration.none,
                    ),
                  ),
                  if (isFlashcard)
                    Text(
                      '(闪卡自动)',
                      style: TextStyle(fontSize: 11.5, color: mutedText),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${todo.minutes} min',
              style: TextStyle(fontSize: 13, color: mutedText),
            ),
          ],
        ),
    );
  }
}
