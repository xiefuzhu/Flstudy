import 'dart:async';
import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/fluent_nav_indicator.dart';
import '../../../app/platform_text_menu.dart';
import '../../../app/providers.dart';
import '../../../app/theme.dart';
import '../../../core/app_info.dart';
import '../../../core/paths.dart';
import '../../../core/platform_shell.dart';
import '../../ai/index/embed_indexer.dart';
import '../../learning/learning_controller.dart';
import '../../learning/postpone_rules.dart';
import '../../library/library_root_picker.dart';
import '../../library/library_controller.dart';
import '../../library/library_transfer.dart';
import '../../sync/account_scope.dart';
import '../../reader/mermaid/mermaid_renderer.dart';
import '../../reader/navigation/navigation_controller.dart';
import '../../search/rg/rg_service.dart';
import '../../update/update_controller.dart';
import '../../update/update_dialog.dart';
import '../settings_controller.dart';
import '../settings_model.dart';
import 'ai_model_form.dart';
import 'learning_sync_section.dart';
import 'smooth_slider.dart';

/// Settings page with sections bound directly to [settingsProvider] and learning sync.
class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key, required this.onRerunOobe, this.platform = TargetPlatform.windows});

  final VoidCallback onRerunOobe;
  final TargetPlatform platform;

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  static const _chatMaxTokenChoices = <int>[0, 4096, 8192, 16384, 32768, 65536];

  static const _sections = <(String id, String label, IconData icon)>[
    ('sync', '学习同步', FluentIcons.sync),
    ('ai', 'AI 模型', FluentIcons.chat),
    ('appearance', '外观与阅读', FluentIcons.color),
    ('libraries', '文档库与搜索', FluentIcons.library),
    ('general', '常规与窗口', FluentIcons.settings),
    ('about', '关于', FluentIcons.info),
  ];

  String _section = 'sync';
  String? _lastHandledNavSec;
  String? _rgVersion;
  String? _mermaidEngineStatus;
  bool _checkedAbout = false;
  late final TextEditingController _rgPathCtrl;
  final FocusNode _rgPathFocus = FocusNode();
  bool get _mobile => widget.platform == TargetPlatform.android;
  bool get _windows => widget.platform == TargetPlatform.windows;
  bool get _mac => widget.platform == TargetPlatform.macOS;

  /// 兼容历史深链与命令面板传入的旧 section ID（如 reading / search / window）。
  String? _normalizeSection(String? raw) => switch (raw) {
        'sync' => 'sync',
        'ai' => 'ai',
        'appearance' || 'reading' => 'appearance',
        'libraries' || 'search' => 'libraries',
        'general' || 'window' => 'general',
        'about' => 'about',
        _ => null,
      };

  @override
  void initState() {
    super.initState();
    _rgPathCtrl = TextEditingController(text: ref.read(settingsProvider).rgPath);
    final target = ref.read(navigationProvider).settingsSection;
    _lastHandledNavSec = target;
    final mapped = _normalizeSection(target);
    if (mapped != null) {
      _section = mapped;
    }
  }

  @override
  void dispose() {
    _rgPathCtrl.dispose();
    _rgPathFocus.dispose();
    super.dispose();
  }

  void _ensureAboutLoaded() {
    if (_checkedAbout) return;
    _checkedAbout = true;
    final rgPath = ref.read(settingsProvider).rgPath;
    getSearchEngineLabel(rgPath).then((v) {
      if (mounted) setState(() => _rgVersion = v);
    });
    MermaidRenderer.checkEngineStatus().then((v) {
      if (mounted) setState(() => _mermaidEngineStatus = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    final navSec = ref.watch(navigationProvider.select((s) => s.settingsSection));
    if (navSec == null) {
      _lastHandledNavSec = null;
    } else if (navSec != _lastHandledNavSec) {
      final mapped = _normalizeSection(navSec);
      if (mapped != null) {
        // Honor explicit programmatic jump to a section once.
        _lastHandledNavSec = navSec;
        if (mapped != _section) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) setState(() => _section = mapped);
          });
        }
      }
    }

    final settings = ref.watch(settingsProvider);
    if (!_rgPathFocus.hasFocus && _rgPathCtrl.text != settings.rgPath) {
      _rgPathCtrl.text = settings.rgPath;
    }
    final ctl = ref.read(settingsProvider.notifier);
    final updateState = ref.watch(updateControllerProvider);
    final theme = FluentTheme.of(context);

    if (_section == 'about') _ensureAboutLoaded();

    final sectionBody = switch (_section) {
      'sync' => LearningSyncSection(platform: widget.platform),
      'ai' => _buildAi(settings, ctl),
      'appearance' => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildAppearance(settings, ctl),
            const SizedBox(height: 18),
            _buildReading(settings, ctl),
          ],
        ),
      'libraries' => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildLibraries(settings, ctl),
            const SizedBox(height: 18),
            _buildSearch(settings, ctl),
          ],
        ),
      'general' => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildLearningSchedule(),
            const SizedBox(height: 18),
            _buildGeneral(settings, ctl),
            if (!_mobile) ...[
              const SizedBox(height: 18),
              _buildWindow(settings, ctl),
            ],
          ],
        ),
      'about' => _buildAbout(theme, settings, ctl, updateState),
      _ => const SizedBox.shrink(),
    };

    final content = PlatformSelectionArea(
      child: SingleChildScrollView(
        key: ValueKey('settings-scroll-$_section'),
        padding: _mobile ? const EdgeInsets.fromLTRB(16, 14, 16, 28) : const EdgeInsets.fromLTRB(28, 22, 28, 40),
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 740),
            child: sectionBody,
          ),
        ),
      ),
    );

    final borderColor = theme.resources.surfaceStrokeColorDefault;

    return ColoredBox(
      color: theme.scaffoldBackgroundColor,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            key: const ValueKey('settings-top-bar'),
            constraints: const BoxConstraints(minHeight: 46),
            padding: const EdgeInsets.symmetric(vertical: 4),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: borderColor)),
            ),
            child: Row(
              children: [
                if (!_mobile)
                  Padding(
                    padding: const EdgeInsets.only(left: 18, right: 12),
                    child: Text('设置', style: theme.typography.subtitle),
                  ),
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    padding: EdgeInsets.symmetric(horizontal: _mobile ? 8 : 4),
                    child: FluentNavTrack<String>(
                      selectedKey: _section,
                      axis: Axis.horizontal,
                      indicatorLength: 22,
                      edgeInset: 3,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          for (final sec in _sections)
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
                              child: _SettingsTopTab(
                                navKey: sec.$1,
                                icon: sec.$3,
                                label: sec.$1 == 'general' && _mobile ? '常规' : sec.$2,
                                selected: _section == sec.$1,
                                showBadge: sec.$1 == 'about' && updateState.hasUpdate,
                                onTap: () {
                                  if (_section != sec.$1) {
                                    setState(() => _section = sec.$1);
                                  }
                                },
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: RepaintBoundary(child: content),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmAdvanceNextDay(LearningState original, int nextDay) async {
    final nextTask = original.plan?.dayAt(nextDay);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => ContentDialog(
        title: Text('手动开启 Day $nextDay？'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (nextTask != null) ...[
              Text(
                'Day $nextDay · ${nextTask.title}',
                style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
            ],
            const Text(
              '确认后将立即解锁下一天任务，整条路线的计划进度与预计结束日同步提前 1 天。验收后仍不会自动开启再下一天，如需继续提前需再次在此手动开启。',
              style: TextStyle(fontSize: 13),
            ),
          ],
        ),
        actions: [
          Button(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(
            key: const ValueKey('settings-advance-next-day-confirm-btn'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('确认开启 Day $nextDay'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final ctl = ref.read(learningControllerProvider.notifier);
    ctl.refresh();
    if (!ctl.stillCurrent(original)) {
      ref.read(noticeProvider.notifier).show('当前路线或学习进度已变化，请重新确认', isError: true);
      return;
    }
    ctl.advanceNextDay();
  }

  Widget _buildLearningSchedule() {
    final st = ref.watch(learningControllerProvider);
    final progress = st.progress;
    final check = progress?.checkAdvanceNextDay();
    final nextDay = check?.nextDay;
    final nextTask = nextDay == null ? null : st.plan?.dayAt(nextDay);
    final advanceNote = (progress != null && progress.advanceDays > 0) ? '（累计已提前 ${progress.advanceDays} 天）' : '';
    final subtitle = switch (check) {
      null => '当前未选择学习路线；在完成当天任务验收后，可在此手动开启下一天。',
      AdvanceNextDayCheck(allowed: true) =>
        '今日任务（Day ${progress!.plannedDay}）已完整验收，可手动开启 Day $nextDay${nextTask != null ? '（${nextTask.title}）' : ''}。$advanceNote',
      AdvanceNextDayCheck(allowed: false, reason: final reason) =>
        '${reason ?? '暂不可开启下一天'}。验收完成后不会自动开启下一天，需在此手动开启。$advanceNote',
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionTitle('学习进度'),
        _SettingTile(
          title: '手动开启下一天（提前学习）',
          subtitle: subtitle,
          trailing: check?.allowed == true
              ? FilledButton(
                  key: const ValueKey('settings-advance-next-day-btn'),
                  onPressed: () => _confirmAdvanceNextDay(st, nextDay!),
                  child: Text('开启 Day $nextDay'),
                )
              : const Button(
                  key: ValueKey('settings-advance-next-day-btn'),
                  onPressed: null,
                  child: Text('开启下一天'),
                ),
        ),
      ],
    );
  }

  Widget _buildGeneral(AppSettings s, SettingsController ctl) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionTitle('常规'),
        if (_windows) _SettingTile(
          title: '侧边栏收起形态',
          subtitle: '按 Ctrl+B 收起侧边栏时的展示方式',
          trailing: ComboBox<String>(
            value: s.sidebarCollapsedMode,
            items: const [
              ComboBoxItem(value: 'hidden', child: Text('完全隐藏')),
              ComboBoxItem(value: 'iconBar', child: Text('图标栏')),
            ],
            onChanged: (v) {
              if (v != null) ctl.set('sidebar.collapsedMode', v);
            },
          ),
        ),
        _SettingTile(
          title: '初始设置向导 (OOBE)',
          subtitle: '重新配置库根目录、AI 模型与外观',
          trailing: Button(onPressed: widget.onRerunOobe, child: const Text('重新运行向导')),
        ),
        _SettingTile(
          title: '日志目录',
          subtitle: '保留最近 7 天日志，已对密钥脱敏',
          trailing: Button(
            onPressed: () => _openInShell(AppPaths.instance.logsDir),
            child: const Text('打开日志目录'),
          ),
        ),
      ],
    );
  }

  Widget _buildAppearance(AppSettings s, SettingsController ctl) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionTitle('外观'),
        _SettingTile(
          title: '颜色主题',
          subtitle: '亮色、暗色或跟随 Windows 系统设置',
          trailing: ComboBox<String>(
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
        ),
        _SettingTile(
          title: '强调色',
          subtitle: '当前：${s.accentColor}',
          bottom: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final e in accentPresets.entries)
                _AccentColorSwatch(
                  label: e.value,
                  color: parseHexColor(e.key),
                  selected: s.accentColor.toUpperCase() == e.key,
                  onTap: () => ctl.set('appearance.accentColor', e.key),
                ),
            ],
          ),
        ),
        _SettingTile(
          title: '正文字体',
          subtitle: '留空使用系统默认字体',
          trailing: SizedBox(
            width: 200,
            child: ComboBox<String>(
              isExpanded: true,
              value: _bodyFonts.contains(s.bodyFont) ? s.bodyFont : null,
              placeholder: Text(s.bodyFont.isEmpty ? '默认' : s.bodyFont),
              items: [for (final f in _bodyFonts) ComboBoxItem(value: f, child: Text(f))],
              onChanged: (v) {
                if (v != null) ctl.set('appearance.bodyFont', v);
              },
            ),
          ),
        ),
        _SettingTile(
          title: '代码字体',
          trailing: SizedBox(
            width: 200,
            child: ComboBox<String>(
              isExpanded: true,
              value: _codeFonts.contains(s.codeFont) ? s.codeFont : null,
              placeholder: Text(s.codeFont.isEmpty ? 'Consolas' : s.codeFont),
              items: [for (final f in _codeFonts) ComboBoxItem(value: f, child: Text(f))],
              onChanged: (v) {
                if (v != null) ctl.set('appearance.codeFont', v);
              },
            ),
          ),
        ),
        _SettingTile(
          title: '基础字号（${s.fontSize.round()} px）',
          subtitle: '范围 11–28（实时缩放全局界面与阅读正文）',
          trailing: SizedBox(
            width: 200,
            child: SmoothSlider(
              key: const ValueKey('settings-font-size-slider'),
              min: 11,
              max: 28,
              value: s.fontSize.clamp(11, 28),
              snap: (v) => v.roundToDouble(),
              labelBuilder: (v) => '${v.round()} px',
              onChanged: (v) => ctl.set('appearance.fontSize', v.round(), deferSave: true),
            ),
          ),
        ),
        _SettingTile(
          title: '正文最大行宽（${s.contentMaxWidth <= 0 ? '不限' : '${s.contentMaxWidth} px'}）',
          subtitle: '拖到最左侧（<480）表示不限制宽度',
          trailing: SizedBox(
            width: 200,
            child: SmoothSlider(
              key: const ValueKey('settings-max-width-slider'),
              min: 0,
              max: 1600,
              value: s.contentMaxWidth.toDouble().clamp(0, 1600),
              snap: (v) => v < 480 ? 0.0 : ((v / 50).round() * 50).toDouble(),
              labelBuilder: (v) => v <= 0 ? '不限' : '${v.round()} px',
              onChanged: (v) => ctl.set('appearance.contentMaxWidth', v.round(), deferSave: true),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildReading(AppSettings s, SettingsController ctl) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionTitle('阅读'),
        _SettingTile(
          title: '阅读语言',
          subtitle: '切换中文译文与英文原文（无原文时自动回退中文）',
          trailing: ComboBox<String>(
            value: s.language,
            items: const [
              ComboBoxItem(value: 'zh', child: Text('中文')),
              ComboBoxItem(value: 'original', child: Text('原文')),
            ],
            onChanged: (v) {
              if (v != null) ctl.set('reading.language', v);
            },
          ),
        ),
        _SettingTile(
          title: '字号缩放（${(s.fontScale * 100).round()}%）',
          subtitle: '快捷键 Ctrl+= / Ctrl+- / Ctrl+0（全局生效）',
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 150,
                child: SmoothSlider(
                  key: const ValueKey('settings-font-scale-slider'),
                  min: 0.6,
                  max: 2.0,
                  value: s.fontScale.clamp(0.6, 2.0),
                  snap: (v) => double.parse(v.toStringAsFixed(2)),
                  labelBuilder: (v) => '${(v * 100).round()}%',
                  onChanged: (v) => ctl.set('reading.fontScale', v, deferSave: true),
                ),
              ),
              const SizedBox(width: 8),
              Button(onPressed: () => ctl.set('reading.fontScale', 1.0), child: const Text('重置')),
            ],
          ),
        ),
        _SettingTile(
          title: '记住阅读位置',
          subtitle: '每页按标题锚点与相对偏移自动恢复滚动位置',
          trailing: ToggleSwitch(
            checked: s.rememberPosition,
            onChanged: (v) => ctl.set('reading.rememberPosition', v, deferSave: true),
          ),
        ),
      ],
    );
  }

  Widget _buildSearch(AppSettings s, SettingsController ctl) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionTitle('搜索'),
        _SettingTile(
          title: '全局搜索默认范围',
          trailing: ComboBox<String>(
            value: s.defaultScope,
            items: const [
              ComboBoxItem(value: 'currentLibrary', child: Text('当前库')),
              ComboBoxItem(value: 'allLibraries', child: Text('全部库')),
            ],
            onChanged: (v) {
              if (v != null) ctl.set('search.defaultScope', v);
            },
          ),
        ),
        _SettingTile(
          title: '默认大小写匹配',
          trailing: ComboBox<String>(
            value: s.caseMode,
            items: const [
              ComboBoxItem(value: 'smart', child: Text('智能（含大写时区分）')),
              ComboBoxItem(value: 'sensitive', child: Text('区分大小写')),
              ComboBoxItem(value: 'ignore', child: Text('忽略大小写')),
            ],
            onChanged: (v) {
              if (v != null) ctl.set('search.caseMode', v);
            },
          ),
        ),
        _SettingTile(
          title: '最大结果数（${s.maxResults}）',
          trailing: SizedBox(
            width: 180,
            child: SmoothSlider(
              key: const ValueKey('settings-max-results-slider'),
              min: 50,
              max: 1000,
              value: s.maxResults.toDouble().clamp(50, 1000),
              snap: (v) => ((v / 50).round() * 50).toDouble(),
              labelBuilder: (v) => '${v.round()}',
              onChanged: (v) => ctl.set('search.maxResults', v.round(), deferSave: true),
            ),
          ),
        ),
        if (!_mobile) _SettingTile(
          title: 'ripgrep 可执行文件路径',
          subtitle: _mac ? '留空使用随应用打包的 rg' : '留空使用随软件打包的内置 rg.exe',
          bottom: TextBox(
            controller: _rgPathCtrl,
            focusNode: _rgPathFocus,
            selectionControls: platformTextSelectionControls(),
            magnifierConfiguration: platformTextMagnifierConfiguration(),
            contextMenuBuilder: platformTextContextMenuBuilder,
            placeholder: _mac ? '留空使用内置 rg' : '留空使用内置 rg.exe',
            onSubmitted: (v) => ctl.set('search.rgPath', v.trim()),
          ),
        ),
      ],
    );
  }

  Widget _buildAi(AppSettings s, SettingsController ctl) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionTitle('对话模型（OpenAI 兼容）'),
        const Card(child: AiModelForm(key: ValueKey('ai-form-chat'), isEmbedding: false)),
        const SizedBox(height: 12),
        _SettingTile(
          title: '单次最大输出长度',
          subtitle: '设为「自动」时不显式限制 max_tokens，避免推理思考或长教学回答被中途截断',
          trailing: ComboBox<int>(
            key: const ValueKey('settings-chat-max-tokens-combo'),
            value: _chatMaxTokenChoices.contains(s.chatMaxTokens) ? s.chatMaxTokens : null,
            placeholder: Text(s.chatMaxTokens <= 0 ? '自动（不限制）' : '${s.chatMaxTokens}'),
            items: const [
              ComboBoxItem(value: 0, child: Text('自动（不限制）')),
              ComboBoxItem(value: 4096, child: Text('4,096')),
              ComboBoxItem(value: 8192, child: Text('8,192')),
              ComboBoxItem(value: 16384, child: Text('16,384')),
              ComboBoxItem(value: 32768, child: Text('32,768')),
              ComboBoxItem(value: 65536, child: Text('65,536')),
            ],
            onChanged: (v) {
              if (v != null) ctl.set('ai.chat.maxTokens', v);
            },
          ),
        ),
        _SettingTile(
          title: '检索关键词改写',
          subtitle: '搜索前用对话模型将查询改写为中英同义词与符号名',
          trailing: ToggleSwitch(
            checked: s.rewriteQuery,
            onChanged: (v) => ctl.set('ai.chat.rewriteQuery', v, deferSave: true),
          ),
        ),
        const SizedBox(height: 18),
        const _SectionTitle('联网搜索模型（DeepSeek 等内置联网 API）'),
        _SettingTile(
          title: '启用 AI 联网能力',
          subtitle: '主模型需要搜集闪卡素材或查阅最新网络资料时，自动委托给此联网接口完成',
          trailing: ToggleSwitch(
            checked: s.webSearchEnabled,
            onChanged: (v) => ctl.set('ai.webSearch.enabled', v, deferSave: true),
          ),
        ),
        const SizedBox(height: 8),
        const Card(
          child: AiModelForm(
            key: ValueKey('ai-form-web-search'),
            kind: AiModelFormKind.webSearch,
          ),
        ),
        const SizedBox(height: 8),
        _SettingTile(
          title: '请求附带 enable_search 参数',
          subtitle: '若所用 DeepSeek 接口本身默认联网请保持关闭；如使用百炼/中转网关需显式传参开启联网时打开',
          trailing: ToggleSwitch(
            checked: s.webSearchEnableParam,
            onChanged: (v) => ctl.set('ai.webSearch.enableSearchParam', v, deferSave: true),
          ),
        ),
        const SizedBox(height: 18),
        const _SectionTitle('嵌入模型（向量语义检索）'),
        const Card(child: AiModelForm(key: ValueKey('ai-form-embed'), isEmbedding: true)),
        const SizedBox(height: 12),
        _SettingTile(
          title: '自动增量构建向量索引',
          subtitle: '文档库加载或变更后在后台按内容 hash 增量嵌入',
          trailing: ToggleSwitch(
            checked: s.autoIndex,
            onChanged: (v) => ctl.set('ai.embedding.autoIndex', v, deferSave: true),
          ),
        ),
        _SettingTile(
          title: '重建全部向量索引',
          subtitle: '清空旧向量并按当前嵌入模型重新构建',
          trailing: Button(
            onPressed: () {
              final libs = ref.read(libraryProvider).libraries;
              ref.read(embedIndexerProvider.notifier).indexAll(libs, forceRebuild: true);
              ref.read(noticeProvider.notifier).show('已开始重建全部向量索引');
            },
            child: const Text('立即重建'),
          ),
        ),
        const SizedBox(height: 18),
        const _SectionTitle('RAG 问答与搜索建议'),
        _SettingTile(
          title: '召回片段数 TopK（${s.ragTopK}）',
          trailing: SizedBox(
            width: 180,
            child: SmoothSlider(
              key: const ValueKey('settings-rag-topk-slider'),
              min: 3,
              max: 16,
              value: s.ragTopK.toDouble().clamp(3, 16),
              snap: (v) => v.roundToDouble(),
              labelBuilder: (v) => '${v.round()}',
              onChanged: (v) => ctl.set('ai.rag.topK', v.round(), deferSave: true),
            ),
          ),
        ),
        _SettingTile(
          title: '保存 AI 会话历史',
          subtitle: '关闭后会话仅保存在内存中',
          trailing: ToggleSwitch(
            checked: s.saveHistory,
            onChanged: (v) => ctl.set('ai.rag.saveHistory', v, deferSave: true),
          ),
        ),
        _SettingTile(
          title: '全局搜索无结果时提示 AI 智能搜索',
          trailing: ToggleSwitch(
            checked: s.suggestOnNoResult,
            onChanged: (v) => ctl.set('ai.suggestOnNoResult', v, deferSave: true),
          ),
        ),
      ],
    );
  }

  Widget _buildWindow(AppSettings s, SettingsController ctl) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionTitle('窗口'),
        _SettingTile(
          title: '窗口置顶',
          subtitle: '也可点击标题栏图钉按钮切换',
          trailing: ToggleSwitch(
            checked: s.alwaysOnTop,
            onChanged: (v) => ctl.set('window.alwaysOnTop', v, deferSave: true),
          ),
        ),
        _SettingTile(
          title: '窗口透明度（${(s.opacity * 100).round()}%）',
          subtitle: '范围 30%–100%',
          trailing: SizedBox(
            width: 200,
            child: SmoothSlider(
              key: const ValueKey('settings-opacity-slider'),
              min: 30,
              max: 100,
              value: (s.opacity * 100).clamp(30, 100),
              snap: (v) => v.roundToDouble(),
              labelBuilder: (v) => '${v.round()}%',
              onChanged: (v) => ctl.set('window.opacity', double.parse((v / 100).toStringAsFixed(2)), deferSave: true),
            ),
          ),
        ),
        if (_windows)
          _SettingTile(
            title: '关闭按钮最小化到托盘',
            subtitle: '托盘右键菜单可真正退出 Flstudy',
            trailing: ToggleSwitch(
              checked: s.closeToTray,
              onChanged: (v) => ctl.set('window.closeToTray', v, deferSave: true),
            ),
          ),
        if (_windows)
          _SettingTile(
            title: '开机自启',
            subtitle: '写入当前用户启动项',
            trailing: ToggleSwitch(
              checked: s.launchAtStartup,
              onChanged: (v) => ctl.set('window.launchAtStartup', v, deferSave: true),
            ),
          ),
        _SettingTile(
          title: '重置窗口位置与大小',
          subtitle: '恢复到主显示器居中默认尺寸',
          trailing: Button(
            onPressed: () {
              ref.read(windowServiceProvider)?.resetBounds();
              ref.read(noticeProvider.notifier).show('已重置窗口位置与大小');
            },
            child: const Text('重置'),
          ),
        ),
      ],
    );
  }

  Widget _buildLibraries(AppSettings s, SettingsController ctl) {
    final roots = s.libraryRoots;
    final isBound = ref.read(accountSpaceProvider)?.isBound == true;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionTitle('文档库根目录'),
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Text(
            '可直接指定任意本机文件夹（支持空文件夹或单个文档库目录），放入 Markdown 或由 AI 写入教程后会自动加载。已绑定账号时会自动双向同步，移除目录将解绑并保留原件。',
            style: TextStyle(fontSize: 12.5, color: FluentTheme.of(context).resources.textFillColorSecondary),
          ),
        ),
        for (final r in roots)
          _SettingTile(
            title: r,
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!_mobile) IconButton(
                  icon: const Icon(FluentIcons.folder_open, size: 14),
                  onPressed: () => _openInShell(r),
                ),
                IconButton(
                  icon: const Icon(FluentIcons.delete, size: 14),
                  onPressed: () {
                    final next = List<String>.of(roots)..remove(r);
                    ctl.set('libraryRoots', next);
                  },
                ),
              ],
            ),
          ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton(
              key: const ValueKey('settings-add-library-root-btn'),
              onPressed: () async {
                await chooseLibraryRoot(context, ref);
              },
              child: Text(_mobile ? '导入文件夹' : '指定文档库文件夹'),
            ),
            if (!_mobile && isBound)
              Button(
                onPressed: () => ref.read(libraryTransferProvider).adoptFolders(context),
                child: const Text('导入成型资料到云空间'),
              ),
            if (isBound && ctl.localImportRoots.isNotEmpty)
              Button(
                onPressed: () => ref.read(libraryTransferProvider).adoptFolders(context, sources: ctl.localImportRoots),
                child: const Text('从本机离线库选取资料'),
              ),
            Button(
              onPressed: () {
                ref.read(libraryProvider.notifier).reload();
                ref.read(noticeProvider.notifier).show('正在重新扫描文档库…');
              },
              child: const Text('重新加载全部文档库'),
            ),
          ],
        ),
      ],
    );
  }

  String _formatCheckedAt(DateTime? dt) {
    if (dt == null) return '尚未检查';
    final local = dt.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
  }

  String _updateStatusSummary(UpdateState u) {
    final last = _formatCheckedAt(u.lastCheckedAt);
    return switch (u.status) {
      UpdateStatus.checking => '正在从 GitHub Releases 检查更新…',
      UpdateStatus.upToDate => '当前已是最新版本 · 上次检查：$last',
      UpdateStatus.available =>
        '发现新版本 v${u.release?.version ?? ''}（${u.release?.platformAsset?.formattedSize ?? '点击查看'}）· 上次检查：$last',
      UpdateStatus.downloading =>
        '正在下载更新包（${((u.downloadProgress ?? 0) * 100).toStringAsFixed(0)}%）…',
      UpdateStatus.readyToInstall => '更新包已下载并校验完成，可立即安装',
      UpdateStatus.error => u.error ?? '检查更新失败，请稍后重试',
      UpdateStatus.idle => '上次检查：$last',
    };
  }

  Widget _buildAbout(
    FluentThemeData theme,
    AppSettings s,
    SettingsController ctl,
    UpdateState update,
  ) {
    final updateCtl = ref.read(updateControllerProvider.notifier);
    final checking = update.status == UpdateStatus.checking;
    final downloading = update.status == UpdateStatus.downloading;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SectionTitle('关于 Flstudy'),
        _SettingTile(
          title: 'Flstudy · v${AppInfo.version}',
          subtitle: _updateStatusSummary(update),
          trailing: Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              if (update.hasUpdate)
                FilledButton(
                  key: const ValueKey('about-open-update-dialog-btn'),
                  onPressed: () => showUpdateDialog(context, platform: widget.platform),
                  child: Text(
                    update.status == UpdateStatus.readyToInstall
                        ? '安装更新'
                        : '查看更新 v${update.release?.version ?? ''}',
                  ),
                ),
              Button(
                key: const ValueKey('about-check-update-btn'),
                onPressed: (checking || downloading)
                    ? null
                    : () => updateCtl.checkForUpdates(platform: widget.platform, manual: true),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (checking) ...[
                      const SizedBox(width: 12, height: 12, child: ProgressRing(strokeWidth: 2)),
                      const SizedBox(width: 6),
                    ],
                    Text(checking ? '检查中…' : '检查更新'),
                  ],
                ),
              ),
            ],
          ),
        ),
        _SettingTile(
          title: '启动时自动检查更新',
          subtitle: '每 24 小时在后台静默检查一次 GitHub Releases',
          trailing: ToggleSwitch(
            key: const ValueKey('settings-auto-update-switch'),
            checked: s.autoCheckUpdate,
            onChanged: (v) => ctl.set('update.autoCheck', v, deferSave: true),
          ),
        ),
        _SettingTile(
          title: '包含预发布测试版（latest-main）',
          subtitle: '开启后可接收主分支自动构建的滚动预发布版本',
          trailing: ToggleSwitch(
            key: const ValueKey('settings-prerelease-update-switch'),
            checked: s.includePrereleaseUpdate,
            onChanged: (v) => ctl.set('update.includePrerelease', v, deferSave: true),
          ),
        ),
        _SettingTile(
          title: '发布记录与安装包',
          subtitle: AppInfo.releasesPageUrl,
          trailing: Button(
            onPressed: () => updateCtl.openReleasePage(),
            child: const Text('打开发布页'),
          ),
        ),
        _SettingTile(
          title: '全文搜索引擎',
          subtitle: _rgVersion ?? '检测中…',
        ),
        _SettingTile(
          title: 'Mermaid 图表渲染引擎',
          subtitle: _mermaidEngineStatus ?? '检测中…',
        ),
        _SettingTile(
          title: '应用数据目录',
          subtitle: AppPaths.instance.supportDir,
          trailing: _mobile ? null : Button(
            onPressed: () => _openInShell(AppPaths.instance.supportDir),
            child: const Text('打开目录'),
          ),
        ),
      ],
    );
  }

  void _openInShell(String path) {
    unawaited(openInFileManager(path));
  }

  static const _bodyFonts = [
    'Microsoft YaHei UI',
    'Segoe UI',
    'Microsoft YaHei',
    'Sarasa UI SC',
    'PingFang SC',
    'SimSun',
  ];

  static const _codeFonts = [
    'Cascadia Code',
    'Cascadia Mono',
    'Consolas',
    'JetBrains Mono',
    'Fira Code',
    'Courier New',
  ];
}

class _AccentColorSwatch extends StatelessWidget {
  const _AccentColorSwatch({
    required this.label,
    required this.color,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final Color color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final res = FluentTheme.of(context).resources;
    return Tooltip(
      message: label,
      child: HoverButton(
        onPressed: onTap,
        cursor: SystemMouseCursors.click,
        builder: (context, states) => FocusBorder(
          focused: states.isFocused,
          child: Container(
            width: 30,
            height: 30,
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: selected
                    ? res.textFillColorPrimary
                    : states.isHovered
                        ? res.controlStrokeColorSecondary
                        : Colors.transparent,
                width: 2,
              ),
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
              child: selected
                  ? const Center(child: Icon(FluentIcons.check_mark, size: 12, color: Colors.white))
                  : null,
            ),
          ),
        ),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Text(text, style: FluentTheme.of(context).typography.subtitle),
    );
  }
}

class _SettingTile extends StatelessWidget {
  const _SettingTile({required this.title, this.subtitle, this.trailing, this.bottom});

  final String title;
  final String? subtitle;
  final Widget? trailing;
  final Widget? bottom;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final label = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500)),
        if (subtitle != null) ...[
          const SizedBox(height: 2),
          Text(subtitle!, style: TextStyle(fontSize: 12, color: theme.resources.textFillColorSecondary)),
        ],
      ],
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Card(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (trailing == null)
              label
            else
              LayoutBuilder(builder: (context, constraints) {
                if (!Platform.isWindows && constraints.maxWidth < 345) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [label, const SizedBox(height: 9), trailing!],
                  );
                }
                return Row(children: [Expanded(child: label), const SizedBox(width: 12), trailing!]);
              }),
            if (bottom != null) ...[const SizedBox(height: 10), bottom!],
          ],
        ),
      ),
    );
  }
}

class _SettingsTopTab extends StatelessWidget {
  const _SettingsTopTab({
    required this.navKey,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.showBadge = false,
  });

  final String navKey;
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final bool showBadge;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final res = theme.resources;
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);

    return FluentNavItemSurface<String>(
      navKey: navKey,
      selected: selected,
      showSelectedBackground: false,
      onTap: onTap,
      builder: (context, states, _) {
        final hovered = states.isHovered;
        final textColor = selected || hovered
            ? res.textFillColorPrimary
            : res.textFillColorSecondary;
        final iconColor = selected
            ? accent
            : hovered
                ? res.textFillColorPrimary
                : res.textFillColorSecondary;
        return Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 9),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: iconColor),
              const SizedBox(width: 7),
              Text(
                label,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                  color: textColor,
                ),
              ),
              if (showBadge) ...[
                const SizedBox(width: 5),
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: accent,
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}
