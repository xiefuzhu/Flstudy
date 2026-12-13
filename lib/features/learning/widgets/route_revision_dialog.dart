import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/platform_text_menu.dart';
import '../../../app/providers.dart';
import '../learning_ai_client.dart';
import '../route_revision.dart';

/// 手工和助手发起的修订必须经同一份差异预览逐项选择继承。
Future<Set<int>?> showRouteRevisionDialog(
  BuildContext context, WidgetRef ref, RouteRevisionPreview preview,
) async {
  final active = preview.old;
  final next = preview.next;
  final checked = <int>{};
  final manual = <int, int>{};
  String? advice;
  var advising = false;
  final sync = ref.read(syncControllerProvider);
  final confirmed = await showDialog<bool>(context: context, builder: (ctx) => StatefulBuilder(
    builder: (ctx, update) => ContentDialog(
      title: Text('预览 ${next.title}'),
      content: PlatformSelectionArea(
        child: SizedBox(width: 520, height: 400, child: ListView(children: [
        const Text('内容相同的任务会继承进度。勾选后，改动任务也可继承验收；原结果和原路线仍可查阅。'),
        const SizedBox(height: 6),
        for (final entry in preview.matches.entries)
          if (preview.changed.contains(entry.key))
            Checkbox(checked: checked.contains(entry.key),
              onChanged: (value) => update(() { if (value == true) { checked.add(entry.key); } else { checked.remove(entry.key); } }),
              content: Text('改动 · Day ${entry.value} → Day ${entry.key} · ${next.dayAt(entry.key)!.title}'))
          else if (entry.key != entry.value)
            Text('移动 · Day ${entry.value} → Day ${entry.key} · ${next.dayAt(entry.key)!.title}'),
        for (final day in preview.added) ...[
          Text('新增 · Day ${day.day} · ${day.title}'),
          if (preview.removed.isNotEmpty)
            ComboBox<int>(
              value: manual[day.day] ?? 0,
              items: [
                const ComboBoxItem(value: 0, child: Text('作为新任务')),
                for (final original in preview.removed)
                  if (manual[day.day] == original.day || !manual.containsValue(original.day))
                    ComboBoxItem(value: original.day, child: Text('继承 Day ${original.day} · ${original.title}')),
              ],
              onChanged: (value) => update(() {
                if (value == null || value == 0) { manual.remove(day.day); } else { manual[day.day] = value; }
              }),
            ),
        ],
        for (final day in preview.removed)
          if (!manual.containsValue(day.day)) Text('删除或待对应 · Day ${day.day} · ${day.title}'),
        if (advice != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(advice!)),
      ])),
      ),
      actions: [
        if (sync.status.isBound && (preview.changed.isNotEmpty || (preview.added.isNotEmpty && preview.removed.isNotEmpty)))
          Button(
            onPressed: advising ? null : () async {
              update(() => advising = true);
              try {
                final reply = await sync.askAssistant(kind: AssistantKind.explain,
                  question: '请比较新旧任务标题和验收条件，为拆分、合并或改动的任务建议对应关系。仅给建议，不替用户确认。',
                  context: {
                    'old_tasks': [for (final day in active.days.take(60)) {'day': day.day, 'title': day.title, 'acceptance': day.acceptance}],
                    'new_tasks': [for (final day in next.days.take(60)) {'day': day.day, 'title': day.title, 'acceptance': day.acceptance}],
                  });
                if (ctx.mounted) update(() => advice = reply);
              } catch (error) {
                if (ctx.mounted) update(() => advice = '暂时无法取得建议：$error');
              } finally {
                if (ctx.mounted) update(() => advising = false);
              }
            },
            child: Text(advising ? '正在获取建议…' : '获取 AI 对应建议'),
          ),
        Button(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('确认修订')),
      ],
    ),
  ));
  if (confirmed != true || !context.mounted) return null;
  preview.matches.addAll(manual);
  preview.changed.addAll(manual.keys);
  checked.addAll(manual.keys);
  return checked;
}
