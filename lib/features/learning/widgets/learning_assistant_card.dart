import 'package:fluent_ui/fluent_ui.dart';

import '../learning_ai_client.dart';
import '../plan_import.dart';
import '../postpone_rules.dart';

/// 今日页底部/右侧「AI 学习助手」卡片：概念解释、最小提示与追赶建议。
class LearningAssistantCard extends StatefulWidget {
  const LearningAssistantCard({
    super.key,
    required this.day,
    required this.progress,
    required this.busy,
    required this.activeKind,
    required this.reply,
    required this.error,
    required this.onAsk,
  });

  final PlanDay day;
  final LearningProgress progress;
  final bool busy;
  final AssistantKind activeKind;
  final String? reply;
  final String? error;
  final Future<void> Function(AssistantKind kind, String question) onAsk;

  @override
  State<LearningAssistantCard> createState() => _LearningAssistantCardState();
}

class _LearningAssistantCardState extends State<LearningAssistantCard> {
  final _inputCtrl = TextEditingController();
  late AssistantKind _kind;

  @override
  void initState() {
    super.initState();
    _kind = widget.progress.behindDays > 0 ? AssistantKind.catchup : widget.activeKind;
  }

  @override
  void dispose() {
    _inputCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final bg = dark ? const Color(0xFF23252A) : const Color(0xFFF3F4F6);
    final borderColor = dark ? const Color(0xFF383B42) : const Color(0xFFE5E7EB);
    final primaryText = dark ? const Color(0xFFF3F4F6) : const Color(0xFF111827);
    final bodyText = dark ? const Color(0xFFD1D5DB) : const Color(0xFF374151);
    final muted = dark ? const Color(0xFF9CA3AF) : const Color(0xFF6B7280);

    final defaultSummary = widget.progress.behindDays > 0
        ? '当前计划 Day ${widget.progress.plannedDay}，实际 Day ${widget.progress.actualDay ?? widget.progress.plannedDay}（落后 ${widget.progress.behindDays} 天，剩余推迟 ${widget.progress.postponesRemaining} 次）。点击下方「追赶建议」获取按当前进度的拆分建议，验收与推迟仍由你决定。'
        : '今天重点围绕「${widget.day.title}」，先完成资料与闪卡再独立编码。提交独立编码后，我将根据你的代码生成针对性复习卡片。';

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(FluentIcons.lightbulb, size: 16, color: primaryText),
              const SizedBox(width: 7),
              Text(
                'AI 学习助手',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: primaryText),
              ),
              const Spacer(),
              if (widget.busy) const SizedBox(width: 14, height: 14, child: ProgressRing(strokeWidth: 2)),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            widget.reply ?? defaultSummary,
            style: TextStyle(fontSize: 13.5, height: 1.55, color: bodyText),
          ),
          if (widget.error != null) ...[
            const SizedBox(height: 8),
            Text('请求失败：${widget.error}', style: TextStyle(fontSize: 12, color: Colors.red)),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final k in AssistantKind.values)
                _kind == k
                    ? FilledButton(
                        style: const ButtonStyle(
                          padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 10, vertical: 5)),
                        ),
                        onPressed: widget.busy ? null : () => widget.onAsk(k, _inputCtrl.text),
                        child: Text(k.label, style: const TextStyle(fontSize: 12)),
                      )
                    : Button(
                        style: const ButtonStyle(
                          padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 10, vertical: 5)),
                        ),
                        onPressed: widget.busy
                            ? null
                            : () {
                                setState(() => _kind = k);
                                widget.onAsk(k, _inputCtrl.text);
                              },
                        child: Text(k.label, style: const TextStyle(fontSize: 12)),
                      ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextBox(
                  controller: _inputCtrl,
                  placeholder: '输入问题（如：如何拆解今天的任务？）…',
                  onSubmitted: (_) => widget.busy ? null : widget.onAsk(_kind, _inputCtrl.text),
                ),
              ),
              const SizedBox(width: 8),
              Button(
                onPressed: widget.busy ? null : () => widget.onAsk(_kind, _inputCtrl.text),
                child: Text('发送', style: TextStyle(color: muted)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
