import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/theme.dart';
import '../../../core/paths.dart';
import '../../library/android_library_import.dart';
import '../settings_controller.dart';
import '../ui/ai_model_form.dart';
import '../ui/smooth_slider.dart';

/// 6-step First-Run OOBE Wizard (doc 06 §9).
class OobeDialog extends ConsumerStatefulWidget {
  const OobeDialog({
    super.key,
    required this.onComplete,
    required this.onCompleteAndImport,
    this.platform = TargetPlatform.windows,
  });

  final VoidCallback onComplete;
  final VoidCallback onCompleteAndImport;
  final TargetPlatform platform;

  @override
  ConsumerState<OobeDialog> createState() => _OobeDialogState();
}

class _OobeDialogState extends ConsumerState<OobeDialog> {
  int _step = 0;
  bool get _android => widget.platform == TargetPlatform.android;
  bool get _windows => widget.platform == TargetPlatform.windows;

  static const _stepTitles = [
    '欢迎使用 Flstudy',
    '配置文档库目录',
    '配置对话模型（可选）',
    '配置嵌入模型（可选）',
    '选择外观',
    '准备就绪',
  ];

  void _finish({required bool openImport}) {
    // Ensure default library root directory exists on disk.
    final roots = ref.read(settingsProvider).libraryRoots;
    if (roots.isNotEmpty) {
      try {
        Directory(roots.first).createSync(recursive: true);
      } catch (_) {}
    }
    ref.read(settingsProvider.notifier).set('oobeCompleted', true);
    if (openImport) {
      widget.onCompleteAndImport();
    } else {
      widget.onComplete();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);

    return Container(
      color: theme.resources.smokeFillColorDefault,
      alignment: Alignment.center,
      padding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620, maxHeight: 560),
        child: Card(
          padding: EdgeInsets.all(_android ? 14 : 24),
          backgroundColor: theme.resources.solidBackgroundFillColorBase,
          borderColor: theme.resources.surfaceStrokeColorFlyout,
          borderRadius: BorderRadius.circular(8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Step progress indicator
              Row(
                children: [
                  Expanded(child: Text(_stepTitles[_step], style: theme.typography.subtitle)),
                  Text('${_step + 1} / ${_stepTitles.length}',
                      style: TextStyle(fontSize: 12, color: theme.resources.textFillColorSecondary)),
                ],
              ),
              const SizedBox(height: 10),
              ProgressBar(value: ((_step + 1) / _stepTitles.length) * 100),
              const SizedBox(height: 18),
              // Step body
              Expanded(
                child: SingleChildScrollView(
                  child: switch (_step) {
                    0 => _stepWelcome(accent, theme),
                    1 => _stepLibraries(theme),
                    2 => const AiModelForm(key: ValueKey('ai-form-chat'), isEmbedding: false),
                    3 => const AiModelForm(key: ValueKey('ai-form-embed'), isEmbedding: true),
                    4 => _stepAppearance(theme),
                    _ => _stepDone(accent, theme),
                  },
                ),
              ),
              const SizedBox(height: 16),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (_step < _stepTitles.length - 1)
                    Button(
                      onPressed: () => setState(() => _step++),
                      child: const Text('跳过此步'),
                    ),
                  if (_step > 0) ...[
                    Button(onPressed: () => setState(() => _step--), child: const Text('上一步')),
                  ],
                  if (_step < _stepTitles.length - 1)
                    FilledButton(onPressed: () => setState(() => _step++), child: const Text('下一步'))
                  else ...[
                    Button(
                      onPressed: () => _finish(openImport: true),
                      child: const Text('导入资料包'),
                    ),
                    FilledButton(
                      onPressed: () => _finish(openImport: false),
                      child: const Text('进入文档库'),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _stepWelcome(Color accent, FluentThemeData theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          _windows
              ? 'Flstudy 是集今日任务、闪卡抽背、离线知识库与学习 Agent 于一体的学习工作台。支持随时置顶查阅、检索资料与管理学习路线。'
              : 'Flstudy 在本地管理学习路线、闪卡与 Markdown 文档库，支持离线检索与学习问答。',
          style: TextStyle(fontSize: 13.5, height: 1.6, color: theme.resources.textFillColorPrimary),
        ),
        const SizedBox(height: 18),
        _IntroStep(icon: FluentIcons.download, color: accent, title: '1. 导入', desc: '导入其他设备的资料包，或添加本地 Markdown 文档。'),
        _IntroStep(icon: FluentIcons.reading_mode, color: accent, title: '2. 阅读', desc: _windows ? '置顶悬浮在屏幕一角，支持中英切换、代码高亮、Mermaid 与公式。' : '从章节目录打开文档，支持中英切换、代码高亮和公式。'),
        _IntroStep(icon: FluentIcons.chat, color: accent, title: '3. 提问', desc: '离线全文搜索、向量语义检索和可点击引用的文档问答。'),
      ],
    );
  }

  Widget _stepLibraries(FluentThemeData theme) {
    final s = ref.watch(settingsProvider);
    final ctl = ref.read(settingsProvider.notifier);
    final roots = s.libraryRoots;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Flstudy 会自动扫描并监听以下根目录中的文档库（默认 ${AppPaths.defaultLibraryRoot}）：',
          style: TextStyle(fontSize: 13, color: theme.resources.textFillColorSecondary),
        ),
        const SizedBox(height: 12),
        for (final r in roots)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Card(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  const Icon(FluentIcons.folder, size: 15),
                  const SizedBox(width: 10),
                  Expanded(child: Text(r, style: const TextStyle(fontSize: 13))),
                  if (roots.length > 1)
                    IconButton(
                      icon: const Icon(FluentIcons.delete, size: 13),
                      onPressed: () => ctl.set('libraryRoots', List<String>.of(roots)..remove(r)),
                    ),
                ],
              ),
            ),
          ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: Button(
            onPressed: () async {
              if (_android) {
                await importAndroidLibrary(ref, context);
                return;
              }
              final dir = await FilePicker.getDirectoryPath(dialogTitle: '添加文档库根目录');
              if (dir != null && dir.trim().isNotEmpty) {
                final norm = dir.replaceAll('\\', '/');
                if (!roots.contains(norm)) ctl.set('libraryRoots', [...roots, norm]);
              }
            },
            child: Text(_android ? '导入文件夹' : '添加更多根目录'),
          ),
        ),
      ],
    );
  }

  Widget _stepAppearance(FluentThemeData theme) {
    final s = ref.watch(settingsProvider);
    final ctl = ref.read(settingsProvider.notifier);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const Text('颜色主题：', style: TextStyle(fontSize: 13)),
            const SizedBox(width: 10),
            ComboBox<String>(
              value: s.theme,
              items: const [
                ComboBoxItem(value: 'system', child: Text('跟随系统')),
                ComboBoxItem(value: 'light', child: Text('亮色')),
                ComboBoxItem(value: 'dark', child: Text('暗色')),
              ],
              onChanged: (v) {
                if (v != null) ctl.set('appearance.theme', v);
              },
            ),
          ],
        ),
        const SizedBox(height: 14),
        const Text('强调色：', style: TextStyle(fontSize: 13)),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final e in accentPresets.entries)
              Tooltip(
                message: e.value,
                child: HoverButton(
                  onPressed: () => ctl.set('appearance.accentColor', e.key),
                  cursor: SystemMouseCursors.click,
                  builder: (context, states) {
                    final selected = s.accentColor.toUpperCase() == e.key;
                    return FocusBorder(
                      focused: states.isFocused,
                      child: Container(
                        width: 28,
                        height: 28,
                        padding: const EdgeInsets.all(2),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: selected
                                ? theme.resources.textFillColorPrimary
                                : states.isHovered
                                    ? theme.resources.controlStrokeColorSecondary
                                    : Colors.transparent,
                            width: 2,
                          ),
                        ),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: parseHexColor(e.key),
                            shape: BoxShape.circle,
                          ),
                          child: selected
                              ? const Center(child: Icon(FluentIcons.check_mark, size: 11, color: Colors.white))
                              : null,
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
        const SizedBox(height: 14),
        Text('基础字号：${s.fontSize.round()} px', style: const TextStyle(fontSize: 13)),
        SmoothSlider(
          key: const ValueKey('oobe-font-size-slider'),
          min: 11,
          max: 24,
          value: s.fontSize.clamp(11, 24),
          snap: (v) => v.roundToDouble(),
          labelBuilder: (v) => '${v.round()} px',
          onChanged: (v) => ctl.set('appearance.fontSize', v.round(), deferSave: true),
        ),
        const SizedBox(height: 10),
        const Card(
          child: Text(
            '字号预览：Flstudy 让深度学习与代码查阅更专注、更高效。',
            style: TextStyle(fontSize: 15, height: 1.6),
          ),
        ),
      ],
    );
  }

  Widget _stepDone(Color accent, FluentThemeData theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(FluentIcons.completed_solid, size: 40, color: accent),
        const SizedBox(height: 12),
        const Text('一切就绪！', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        const SizedBox(height: 10),
        Text(
          '• 按 Ctrl+Shift+P 随时打开命令面板，执行全局搜索、符号查找、AI 问答与全部设置。\n'
          '• 点击「导入资料包」可以打开其他设备导出的文档库。\n'
          '• 随时可通过命令「首选项: 重新运行初始设置向导」回到这里。',
          style: TextStyle(fontSize: 13, height: 1.7, color: theme.resources.textFillColorSecondary),
        ),
      ],
    );
  }
}

class _IntroStep extends StatelessWidget {
  const _IntroStep({required this.icon, required this.color, required this.title, required this.desc});
  final IconData icon;
  final Color color;
  final String title;
  final String desc;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 32,
            height: 32,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: color.withValues(alpha: 0.15), borderRadius: BorderRadius.circular(6)),
            child: Icon(icon, size: 16, color: color),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                const SizedBox(height: 2),
                Text(desc, style: TextStyle(fontSize: 12.5, color: FluentTheme.of(context).resources.textFillColorSecondary)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
