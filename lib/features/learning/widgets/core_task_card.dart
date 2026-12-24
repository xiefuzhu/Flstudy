import 'package:fluent_ui/fluent_ui.dart';

import '../../../app/linkified_text.dart';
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
    final res = theme.resources;
    final primaryText = res.textFillColorPrimary;
    final secondaryText = res.textFillColorSecondary;

    return Card(
      padding: const EdgeInsets.all(18),
      borderRadius: BorderRadius.circular(8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                '今日核心目标',
                style: theme.typography.caption?.copyWith(
                  fontWeight: FontWeight.w500,
                  color: secondaryText,
                ),
              ),
              const Spacer(),
              Text(
                '计划 ${day.totalMinutes} min',
                style: theme.typography.caption?.copyWith(color: secondaryText),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            day.title,
            style: theme.typography.subtitle?.copyWith(
              fontWeight: FontWeight.w700,
              color: primaryText,
            ),
          ),
          const SizedBox(height: 8),
          LinkifiedText(
            day.description,
            style: theme.typography.body?.copyWith(height: 1.5, color: secondaryText),
          ),
          const SizedBox(height: 10),
          // 验收条件提示
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: res.cardBackgroundFillColorSecondary,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: res.cardStrokeColorDefault),
            ),
            child: LinkifiedText(
              '验收条件：${day.acceptance}',
              style: theme.typography.caption?.copyWith(
                fontSize: 12.5,
                height: 1.45,
                color: secondaryText,
              ),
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
                    style: const ButtonStyle(
                      padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 10, vertical: 5)),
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
          const Divider(style: DividerThemeData(horizontalMargin: EdgeInsets.zero)),
          const SizedBox(height: 6),
          // Todo 列表：Fluent UI 原生 ListTile + Checkbox
          for (final todo in day.todos)
            _TodoRow(
              todo: todo,
              done: todoDone[todo.id] == true,
              onTap: !progress.canStudy(day.day) && todo.category != TodoCategory.flashcard ? null : () {
                if (todo.category == TodoCategory.flashcard) {
                  onOpenFlashcards();
                } else {
                  onToggleTodo(todo);
                }
              },
            ),
          if (progress.todayDone && !progress.paused && !progress.postponedToday) ...[
            const SizedBox(height: 12),
            InfoBar(
              title: Text(progress.finished ? '学习路线已全部完成' : '今日任务已验收'),
              content: Text(
                progress.finished
                    ? '全部 ${progress.totalDays} 天学习路线已完成验收！'
                    : '今日任务已验收完成。不会自动开启下一天；如需提前学习，可前往「设置 → 常规」手动开启下一天。',
              ),
              severity: InfoBarSeverity.success,
              isLong: true,
            ),
          ] else if (canConfirmAcceptance) ...[
            const SizedBox(height: 14),
            FilledButton(
              style: const ButtonStyle(
                padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 16, vertical: 10)),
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
              style: theme.typography.caption?.copyWith(color: secondaryText),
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
    required this.onTap,
  });

  final PlanTodo todo;
  final bool done;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final res = theme.resources;
    final isFlashcard = todo.category == TodoCategory.flashcard;

    return AnimatedContainer(
      duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 210),
      curve: Curves.easeOut,
      decoration: BoxDecoration(
        color: theme.accentColor.withValues(alpha: done ? 0.08 : 0),
        borderRadius: BorderRadius.circular(5),
      ),
      child: ListTile(
      margin: const EdgeInsets.symmetric(vertical: 1),
      contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
      onPressed: onTap,
      leading: Checkbox(
        checked: done,
        onChanged: onTap == null ? null : (_) => onTap!(),
      ),
      title: Wrap(
        spacing: 6,
        runSpacing: 2,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          LinkifiedText(
            todo.title,
            textAlign: TextAlign.start,
            style: theme.typography.body?.copyWith(
              color: done ? res.textFillColorSecondary : res.textFillColorPrimary,
              decoration: done ? TextDecoration.lineThrough : TextDecoration.none,
            ),
          ),
          if (isFlashcard)
            Text(
              '(闪卡自动)',
              style: theme.typography.caption?.copyWith(color: res.textFillColorSecondary),
            ),
        ],
      ),
      trailing: Text(
        '${todo.minutes} min',
        style: theme.typography.caption?.copyWith(color: res.textFillColorSecondary),
      ),
      ),
    );
  }
}
