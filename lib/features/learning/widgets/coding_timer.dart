import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';

/// 独立编码计时面板：记录实际编码时长并保存到学习库，支持手动补录。
class CodingTimerPanel extends StatelessWidget {
  const CodingTimerPanel({
    super.key,
    required this.recordedMinutes,
    required this.targetMinutes,
    required this.running,
    required this.elapsedSeconds,
    required this.onStart,
    required this.onPause,
    required this.onFinish,
    required this.onManualAdd,
  });

  final int recordedMinutes;
  final int targetMinutes;
  final bool running;
  final int elapsedSeconds;
  final VoidCallback onStart;
  final VoidCallback onPause;
  final VoidCallback onFinish;
  final ValueChanged<int> onManualAdd;

  String _formatClock(int secs) {
    final m = (secs ~/ 60).toString().padLeft(2, '0');
    final s = (secs % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final muted = theme.resources.textFillColorSecondary;
    final mono = Platform.isMacOS ? 'Menlo' : (Platform.isAndroid ? 'monospace' : 'Consolas');

    return Card(
      padding: const EdgeInsets.all(14),
      borderRadius: BorderRadius.circular(8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(FluentIcons.timer, size: 15),
              const SizedBox(width: 6),
              Text('独立编码计时', style: theme.typography.bodyStrong),
              const SizedBox(width: 8),
              Expanded(child: Text(
                '已记 $recordedMinutes / 目标 $targetMinutes 分钟',
                textAlign: TextAlign.end,
                style: theme.typography.caption?.copyWith(color: muted),
              )),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Text(
                _formatClock(elapsedSeconds),
                style: TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.w700,
                  fontFamily: mono,
                ),
              ),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  if (!running)
                    FilledButton(
                      onPressed: onStart,
                      child: Text(elapsedSeconds > 0 ? '继续' : '开始计时'),
                    )
                  else
                    Button(
                      onPressed: onPause,
                      child: const Text('暂停'),
                    ),
                  if (elapsedSeconds > 0)
                    Button(
                      onPressed: onFinish,
                      child: const Text('结束并保存'),
                    ),
                  Button(
                    onPressed: () => onManualAdd(15),
                    child: const Text('+15 分钟'),
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }
}
