import 'package:fluent_ui/fluent_ui.dart';

import '../../../app/platform_text_menu.dart';
import '../plan_import.dart';

/// 独立确认验收对话框：提交结果摘要后才正式验收当前核心任务并推进路线。
Future<String?> showAcceptanceDialog(BuildContext context, {required PlanDay day, bool Function(String)? onConfirm}) {
  final controller = TextEditingController();
  return showDialog<String>(
    context: context,
    builder: (ctx) {
      String? err;
      return StatefulBuilder(
        builder: (ctx, setState) => ContentDialog(
          title: Text('确认验收 · Day ${day.day}'),
          content: PlatformSelectionArea(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    day.title,
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: FluentTheme.of(ctx).resources.cardBackgroundFillColorSecondary,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '验收条件',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: FluentTheme.of(ctx).resources.textFillColorSecondary,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(day.acceptance, style: const TextStyle(fontSize: 13)),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  const Text('验收结果摘要', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500)),
                  const SizedBox(height: 6),
                  TextBox(
                    controller: controller,
                    selectionControls: platformTextSelectionControls(),
                    magnifierConfiguration: platformTextMagnifierConfiguration(),
                    contextMenuBuilder: platformTextContextMenuBuilder,
                    maxLines: 4,
                    minLines: 2,
                    placeholder: '简述运行结果、测试通过情况或自查结论…',
                    autofocus: true,
                  ),
                  if (err != null) ...[
                    const SizedBox(height: 6),
                    Text(err!, style: TextStyle(fontSize: 12, color: Colors.red)),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            Button(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                final text = controller.text.trim();
                if (text.isEmpty) {
                  setState(() => err = '请填写验收结果摘要后再确认');
                  return;
                }
                if (onConfirm != null && !onConfirm(text)) {
                  setState(() => err = '当前任务或验收条件已更新，请保留摘要并重新确认');
                  return;
                }
                Navigator.of(ctx).pop(text);
              },
              child: const Text('确认验收'),
            ),
          ],
        ),
      );
    },
  );
}
