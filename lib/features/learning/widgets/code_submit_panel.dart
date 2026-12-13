import 'dart:convert';
import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';

import '../../../app/linkified_text.dart';
import '../../../app/platform_text_menu.dart';

/// 独立编码提交与 AI 代码审查面板：提交代码审查并展示生成的针对性追加复习卡。
class CodeSubmitPanel extends StatefulWidget {
  const CodeSubmitPanel({
    super.key,
    this.initialLanguage = 'kotlin',
    this.initialCode = '',
    this.onDraft,
    required this.submitting,
    required this.recentSubmissions,
    required this.onSubmit,
    required this.onOpenReviewCards,
  });

  final String initialLanguage;
  final String initialCode;
  final void Function(String language, String code)? onDraft;
  final bool submitting;
  final List<Map<String, Object?>> recentSubmissions;
  final Future<void> Function(String language, String code) onSubmit;
  final VoidCallback onOpenReviewCards;

  @override
  State<CodeSubmitPanel> createState() => _CodeSubmitPanelState();
}

class _CodeSubmitPanelState extends State<CodeSubmitPanel> {
  late final _codeCtrl = TextEditingController(text: widget.initialCode);
  late String _lang = widget.initialLanguage;

  static const _langs = <String>['kotlin', 'java', 'dart', 'other'];

  @override
  void dispose() {
    _codeCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final res = theme.resources;
    final muted = res.textFillColorSecondary;
    final mono = Platform.isMacOS ? 'Menlo' : (Platform.isAndroid ? 'monospace' : 'Consolas');

    final latest = widget.recentSubmissions.isEmpty ? null : widget.recentSubmissions.first;
    final latestReview = latest?['review_text'] as String?;
    int latestCards = 0;
    if (latest != null && latest['card_ids_json'] is String) {
      try {
        final decoded = jsonDecode(latest['card_ids_json'] as String);
        if (decoded is List) latestCards = decoded.length;
      } catch (_) {}
    }

    return Card(
      padding: const EdgeInsets.all(14),
      borderRadius: BorderRadius.circular(8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(FluentIcons.code, size: 15),
              const SizedBox(width: 6),
              Expanded(
                child: Text('提交独立编码 · AI 审查', style: theme.typography.bodyStrong),
              ),
              ComboBox<String>(
                value: _lang,
                items: [for (final l in _langs) ComboBoxItem(value: l, child: Text(l))],
                onChanged: (v) {
                  if (v == null) return;
                  setState(() => _lang = v);
                  widget.onDraft?.call(v, _codeCtrl.text);
                },
              ),
            ],
          ),
          const SizedBox(height: 8),
          TextBox(
            controller: _codeCtrl,
            onChanged: (text) => widget.onDraft?.call(_lang, text),
            selectionControls: platformTextSelectionControls(),
            magnifierConfiguration: platformTextMagnifierConfiguration(),
            contextMenuBuilder: platformTextContextMenuBuilder,
            minLines: 4,
            maxLines: 8,
            style: TextStyle(fontFamily: mono, fontFamilyFallback: const ['Microsoft YaHei UI', 'PingFang SC', 'Noto Sans CJK SC'], fontSize: 12.5, height: 1.45),
            placeholder: '粘贴或输入代码',
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton(
                onPressed: widget.submitting
                    ? null
                    : () async {
                        final text = _codeCtrl.text;
                        if (text.trim().isEmpty) return;
                        await widget.onSubmit(_lang, text);
                      },
                child: widget.submitting
                    ? const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(width: 12, height: 12, child: ProgressRing(strokeWidth: 2)),
                          SizedBox(width: 8),
                          Text('正在审查…'),
                        ],
                      )
                    : const Text('提交代码审查'),
              ),
              if (latestCards > 0)
                Button(
                  onPressed: widget.onOpenReviewCards,
                  child: Text('复习追加卡 ($latestCards)'),
                ),
            ],
          ),
          if (latestReview != null && latestReview.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: res.cardBackgroundFillColorSecondary,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: res.cardStrokeColorDefault),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('最近审查意见', style: theme.typography.caption?.copyWith(fontWeight: FontWeight.w600, color: muted)),
                  const SizedBox(height: 4),
                  LinkifiedText(latestReview, style: theme.typography.body?.copyWith(fontSize: 13, height: 1.45)),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}
