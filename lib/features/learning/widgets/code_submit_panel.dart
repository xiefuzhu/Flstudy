import 'dart:convert';
import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';

/// 独立编码提交与 AI 代码审查面板：提交代码审查并展示生成的针对性追加复习卡。
class CodeSubmitPanel extends StatefulWidget {
  const CodeSubmitPanel({
    super.key,
    required this.submitting,
    required this.recentSubmissions,
    required this.onSubmit,
    required this.onOpenReviewCards,
  });

  final bool submitting;
  final List<Map<String, Object?>> recentSubmissions;
  final Future<void> Function(String language, String code) onSubmit;
  final VoidCallback onOpenReviewCards;

  @override
  State<CodeSubmitPanel> createState() => _CodeSubmitPanelState();
}

class _CodeSubmitPanelState extends State<CodeSubmitPanel> {
  final _codeCtrl = TextEditingController();
  String _lang = 'kotlin';

  static const _langs = <String>['kotlin', 'java', 'dart', 'other'];

  @override
  void dispose() {
    _codeCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final cardBg = dark ? const Color(0xFF26282C) : const Color(0xFFFFFFFF);
    final borderColor = dark ? const Color(0xFF383B42) : const Color(0xFFE5E7EB);
    final muted = dark ? const Color(0xFF9CA3AF) : const Color(0xFF6B7280);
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

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(FluentIcons.code, size: 15),
              const SizedBox(width: 6),
              const Expanded(
                child: Text('提交独立编码 · AI 审查', style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
              ),
              ComboBox<String>(
                value: _lang,
                items: [for (final l in _langs) ComboBoxItem(value: l, child: Text(l))],
                onChanged: (v) {
                  if (v != null) setState(() => _lang = v);
                },
              ),
            ],
          ),
          const SizedBox(height: 8),
          TextBox(
            controller: _codeCtrl,
            minLines: 4,
            maxLines: 8,
            style: TextStyle(fontFamily: mono, fontFamilyFallback: const ['Microsoft YaHei UI', 'PingFang SC', 'Noto Sans CJK SC'], fontSize: 12.5, height: 1.45),
            placeholder: '粘贴或输入代码',
          ),
          const SizedBox(height: 8),
          Row(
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
              const SizedBox(width: 8),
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
                color: dark ? const Color(0xFF1F2125) : const Color(0xFFF9FAFB),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: borderColor),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('最近审查意见', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: muted)),
                  const SizedBox(height: 4),
                  Text(latestReview, style: const TextStyle(fontSize: 13, height: 1.45)),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}
