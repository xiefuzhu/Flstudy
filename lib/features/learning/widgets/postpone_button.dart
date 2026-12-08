import 'package:fluent_ui/fluent_ui.dart';

import '../postpone_rules.dart';

/// Day 行推迟按钮：显示剩余推迟次数；当天已推迟且未换日时提供「撤销推迟」；额度用完时禁用。
class PostponeButton extends StatelessWidget {
  const PostponeButton({
    super.key,
    required this.progress,
    required this.onPostpone,
    required this.onUndoPostpone,
  });

  final LearningProgress progress;
  final VoidCallback onPostpone;
  final VoidCallback onUndoPostpone;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final dark = theme.brightness == Brightness.dark;

    if (progress.postponedToday) {
      return Tooltip(
        message: '今天 04:00 换日前可撤销推迟并退回额度',
        child: Button(
          style: ButtonStyle(
            padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 10, vertical: 5)),
            shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
          ),
          onPressed: onUndoPostpone,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(FluentIcons.undo, size: 12, color: dark ? const Color(0xFFFBBF24) : const Color(0xFFB45309)),
              const SizedBox(width: 5),
              Text(
                '撤销推迟 (余${progress.postponesRemaining})',
                style: const TextStyle(fontSize: 12),
              ),
            ],
          ),
        ),
      );
    }

    final check = progress.checkPostpone();
    return Tooltip(
      message: check.allowed ? '整条路线顺延 1 天，今天不生成新卡（168 天内最多 3 天）' : (check.reason ?? '当前不可推迟'),
      child: Button(
        style: ButtonStyle(
          padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 10, vertical: 5)),
          shape: WidgetStatePropertyAll(RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
        ),
        onPressed: check.allowed ? onPostpone : null,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(FluentIcons.snooze, size: 12),
            const SizedBox(width: 5),
            Text(
              '推迟一天 (余${progress.postponesRemaining})',
              style: const TextStyle(fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }
}
