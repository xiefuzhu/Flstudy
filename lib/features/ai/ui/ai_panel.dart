import 'dart:async';
import 'dart:collection';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/linkified_text.dart';
import '../../../app/platform_text_menu.dart';
import '../../../app/providers.dart';
import '../../../app/resizable_divider.dart';
import '../../../app/tablet_system_font.dart';
import '../../../app/theme.dart';
import '../../learning/widgets/route_revision_dialog.dart';
import '../../library/models.dart';
import '../../reader/markdown/md_model.dart';
import '../../reader/markdown/md_parser.dart';
import '../../reader/mermaid/mermaid_block.dart';
import '../../reader/mermaid/mermaid_renderer.dart';
import '../../reader/navigation/navigation_controller.dart';
import '../../reader/render/block_renderer.dart';
import '../../search/models.dart';
import '../../settings/settings_controller.dart';
import '../../settings/settings_model.dart';
import '../agent_tools.dart';
import '../ai_controller.dart';
import '../client/openai_client.dart';
import '../history/chat_history.dart';
import 'ai_config_guard.dart';

/// Right-hand collapsible, resizable Learning Agent & RAG AI chat panel.
class AiPanel extends ConsumerStatefulWidget {
  const AiPanel({
    super.key,
    required this.onOpenHistory,
    this.embedded = false,
    this.onNavigateToDocument,
    this.expanded = false,
    this.onToggleExpand,
  });

  final VoidCallback onOpenHistory;
  final bool embedded;
  final VoidCallback? onNavigateToDocument;
  final bool expanded;
  final VoidCallback? onToggleExpand;

  @override
  ConsumerState<AiPanel> createState() => _AiPanelState();
}

class _AiPanelState extends ConsumerState<AiPanel> {
  final _inputCtrl = TextEditingController();
  final _inputFocus = FocusNode();
  final _scrollCtrl = ScrollController();
  late final ValueNotifier<double> _widthNotifier;
  bool _inputFocused = false;
  bool _refreshingModels = false;
  int _lastHandledDraftNonce = 0;
  bool _autoScrollToBottom = true;
  bool _showScrollToBottomBtn = false;
  bool _programmaticScrolling = false;
  String? _lastSessionId;

  @override
  void initState() {
    super.initState();
    _widthNotifier = ValueNotifier<double>(
      ref.read(uiStateProvider).aiPanelWidth.clamp(260.0, 720.0),
    );
    _inputFocus.addListener(_onFocusChange);
    _scrollCtrl.addListener(_onScroll);
    final initState = ref.read(aiControllerProvider);
    _lastSessionId = initState.session?.id;
    if (initState.draftNonce > 0 && initState.draftInput != null) {
      _lastHandledDraftNonce = initState.draftNonce;
      _applyDraft(initState.draftInput!);
    }
  }

  void _applyDraft(String text) {
    _inputCtrl.text = text;
    _inputCtrl.selection = TextSelection.collapsed(offset: text.length);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _inputFocus.requestFocus();
    });
  }

  void _onFocusChange() {
    if (mounted && _inputFocused != _inputFocus.hasFocus) {
      setState(() => _inputFocused = _inputFocus.hasFocus);
    }
  }

  @override
  void dispose() {
    _inputFocus.removeListener(_onFocusChange);
    _scrollCtrl.removeListener(_onScroll);
    _inputCtrl.dispose();
    _inputFocus.dispose();
    _scrollCtrl.dispose();
    _widthNotifier.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (_programmaticScrolling || !_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    final distToBottom = pos.maxScrollExtent - pos.pixels;
    if (distToBottom <= 40.0) {
      _autoScrollToBottom = true;
      if (_showScrollToBottomBtn && mounted) {
        setState(() => _showScrollToBottomBtn = false);
      }
    } else if (distToBottom > 64.0) {
      _autoScrollToBottom = false;
      if (!_showScrollToBottomBtn && mounted) {
        setState(() => _showScrollToBottomBtn = true);
      }
    }
  }

  bool _handleScrollNotification(ScrollNotification notification) {
    if (_programmaticScrolling) return false;
    final scrolledUp = (notification is UserScrollNotification && notification.direction == ScrollDirection.forward) ||
        (notification is ScrollUpdateNotification &&
            notification.dragDetails != null &&
            (notification.scrollDelta ?? 0) < 0);
    if (scrolledUp) {
      _autoScrollToBottom = false;
      if (!_showScrollToBottomBtn && mounted && _scrollCtrl.hasClients) {
        final dist = _scrollCtrl.position.maxScrollExtent - _scrollCtrl.position.pixels;
        if (dist > 24.0) {
          setState(() => _showScrollToBottomBtn = true);
        }
      }
    }
    return false;
  }

  void _scrollToBottom({bool force = false, bool animate = false}) {
    if (!force && !_autoScrollToBottom) return;
    if (force) {
      _autoScrollToBottom = true;
      if (_showScrollToBottomBtn && mounted) {
        setState(() => _showScrollToBottomBtn = false);
      }
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollCtrl.hasClients) return;
      if (!force && !_autoScrollToBottom) return;
      final target = _scrollCtrl.position.maxScrollExtent;
      if (animate) {
        _programmaticScrolling = true;
        _scrollCtrl
            .animateTo(
              target,
              duration: const Duration(milliseconds: 160),
              curve: Curves.easeOut,
            )
            .whenComplete(() => _programmaticScrolling = false);
      } else {
        _programmaticScrolling = true;
        _scrollCtrl.jumpTo(target);
        _programmaticScrolling = false;
      }
    });
  }

  Future<void> _send() async {
    final text = _inputCtrl.text.trim();
    if (text.isEmpty) return;
    final ok = await ensureAiReady(context, ref, requireChat: true);
    if (!ok) return;
    _inputCtrl.clear();
    _scrollToBottom(force: true);
    await ref.read(aiControllerProvider.notifier).ask(text);
    _scrollToBottom();
  }

  Future<void> _refreshModels() async {
    if (_refreshingModels) return;
    setState(() => _refreshingModels = true);
    try {
      final models = await ref.read(aiControllerProvider.notifier).refreshChatModels();
      if (!mounted) return;
      ref.read(noticeProvider.notifier).show('已刷新 ${models.length} 个模型');
    } catch (e) {
      if (!mounted) return;
      ref.read(noticeProvider.notifier).show('刷新模型列表失败：$e', isError: true);
    } finally {
      if (mounted) setState(() => _refreshingModels = false);
    }
  }

  void _jumpCitation(ChatCitation citation) {
    unawaited(_openCitation(citation));
  }

  Future<void> _openCitation(ChatCitation citation) async {
    final opened = await ref.read(aiControllerProvider.notifier).openCitation(citation);
    if (opened && mounted) {
      widget.onNavigateToDocument?.call();
    }
  }

  void _handleLink(String href) {
    unawaited(_openLink(href));
  }

  Future<void> _openLink(String href) async {
    final navigated = await openAppLink(ref, href);
    if (navigated && mounted) {
      widget.onNavigateToDocument?.call();
    }
  }

  void _handleHover(String? href) {
    ref.read(statusTextProvider.notifier).set(href);
  }

  void _openAiSettings() {
    ref.read(navigationProvider.notifier).openSettings(section: 'ai');
  }

  Future<void> _confirmDeleteCurrentChat(AiPanelState ai) async {
    final targetSessionId = ai.session?.id;
    final title = ai.session?.title ?? '当前对话';
    final msg = ai.streaming
        ? '会话「$title」正在生成中，删除后将中止生成并仅在本机隐藏该会话，其他设备仍可查看。'
        : '仅在本机隐藏会话「$title」？其他设备仍可查看该会话。';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => ContentDialog(
        title: const Text('删除当前对话'),
        content: Text(msg),
        actions: [
          Button(
            onPressed: () => Navigator.of(dialogCtx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('ai-delete-chat-confirm'),
            onPressed: () => Navigator.of(dialogCtx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final ctl = ref.read(aiControllerProvider.notifier);
    if (targetSessionId != null) {
      ctl.deleteSessionById(targetSessionId);
    } else {
      ctl.deleteCurrentSession();
    }
    ref.read(noticeProvider.notifier).show('已删除对话');
  }

  @override
  Widget build(BuildContext context) {
    final ai = ref.watch(aiControllerProvider);
    if (!ai.visible) return const SizedBox.shrink();

    if (ai.session?.id != _lastSessionId) {
      _lastSessionId = ai.session?.id;
      _autoScrollToBottom = true;
      _showScrollToBottomBtn = false;
      _scrollToBottom(force: true);
    }

    if (ai.draftNonce != _lastHandledDraftNonce && ai.draftInput != null) {
      _lastHandledDraftNonce = ai.draftNonce;
      _applyDraft(ai.draftInput!);
    }

    final ctl = ref.read(aiControllerProvider.notifier);
    final settings = ref.watch(settingsProvider);
    final settingsCtl = ref.read(settingsProvider.notifier);
    final theme = FluentTheme.of(context);
    final res = theme.resources;
    final dark = theme.brightness == Brightness.dark;
    final borderColor = res.surfaceStrokeColorDefault;
    final bgColor = res.solidBackgroundFillColorBase;
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);

    ref.listen(
      aiControllerProvider.select((s) => s.streamingContent.length + s.streamingReasoning.length + s.messages.length + s.pendingActions.length),
      (_, _) => _scrollToBottom(),
    );

    // 字号与缩放已由全局 MediaQuery.textScaler 统一生效，此处使用聊天区基准字号 13.8px 避免双重缩放
    final style = ReaderStyle(
      theme: theme,
      fontSize: 13.8,
      bodyFont: settings.bodyFont,
      codeFont: settings.codeFont,
      maxWidth: null,
      tabletSystemFont: TabletSystemFontScope.maybeOf(context),
    );

    final sessionActions = [
      for (final a in ai.pendingActions)
        if (ai.session != null && a.sessionId == ai.session!.id) a,
    ];

    final maxPanelWidth = (MediaQuery.sizeOf(context).width * 0.55).clamp(320.0, 720.0);
    final totalItemCount = ai.messages.length + (ai.streaming ? 1 : 0) + sessionActions.length;

    final panel = Container(
      key: widget.embedded ? const ValueKey('ai-panel-body') : null,
      width: widget.embedded ? double.infinity : null,
      decoration: BoxDecoration(
        color: bgColor,
        border: widget.embedded ? Border(left: BorderSide(color: borderColor)) : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Header
          Container(
            padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
            decoration: BoxDecoration(border: Border(bottom: BorderSide(color: borderColor))),
            child: Row(
              children: [
                Icon(FluentIcons.chat, size: 15, color: accent),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    ai.session?.title ?? '聊天',
                    style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                // Scope toggle button
                Tooltip(
                  message: '切换检索范围',
                  child: ToggleButton(
                    checked: ai.scope == SearchScope.currentLibrary,
                    onChanged: (_) => ctl.setScope(
                      ai.scope == SearchScope.currentLibrary ? SearchScope.allLibraries : SearchScope.currentLibrary,
                    ),
                    style: const ToggleButtonThemeData(
                      checkedButtonStyle: ButtonStyle(
                        padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8, vertical: 3)),
                      ),
                      uncheckedButtonStyle: ButtonStyle(
                        padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 8, vertical: 3)),
                      ),
                    ),
                    child: Text(
                      ai.scope == SearchScope.currentLibrary ? '当前库' : '全部库',
                      style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
                Tooltip(
                  message: '新建对话',
                  child: IconButton(
                    style: const ButtonStyle(
                      padding: WidgetStatePropertyAll(EdgeInsets.all(5)),
                    ),
                    icon: const Icon(FluentIcons.add, size: 13),
                    onPressed: () => ctl.newChat(),
                  ),
                ),
                Tooltip(
                  message: '导出对话（Markdown）',
                  child: IconButton(
                    key: const ValueKey('ai-export-chat-button'),
                    style: const ButtonStyle(
                      padding: WidgetStatePropertyAll(EdgeInsets.all(5)),
                    ),
                    icon: const Icon(FluentIcons.download, size: 13),
                    onPressed: ai.messages.isEmpty && ai.streamingContent.trim().isEmpty
                        ? null
                        : () {
                            final box = context.findRenderObject() as RenderBox?;
                            final origin = box == null ? null : (box.localToGlobal(Offset.zero) & box.size);
                            unawaited(ctl.exportCurrentChat(sharePositionOrigin: origin));
                          },
                  ),
                ),
                Tooltip(
                  message: '删除当前对话',
                  child: IconButton(
                    key: const ValueKey('ai-delete-chat-button'),
                    style: const ButtonStyle(
                      padding: WidgetStatePropertyAll(EdgeInsets.all(5)),
                    ),
                    icon: const Icon(FluentIcons.delete, size: 13),
                    onPressed: (ai.session == null && ai.messages.isEmpty && !ai.streaming)
                        ? null
                        : () => unawaited(_confirmDeleteCurrentChat(ai)),
                  ),
                ),
                Tooltip(
                  message: '历史对话',
                  child: IconButton(
                    key: const ValueKey('ai-history-chat-button'),
                    style: const ButtonStyle(
                      padding: WidgetStatePropertyAll(EdgeInsets.all(5)),
                    ),
                    icon: const Icon(FluentIcons.history, size: 13),
                    onPressed: widget.onOpenHistory,
                  ),
                ),
                if (widget.onToggleExpand != null)
                  Tooltip(
                    message: widget.expanded ? '还原分屏（显示主界面）' : '全宽聊天（收起主界面）',
                    child: IconButton(
                      key: const ValueKey('ai-toggle-expand-button'),
                      style: const ButtonStyle(
                        padding: WidgetStatePropertyAll(EdgeInsets.all(5)),
                      ),
                      icon: Icon(
                        widget.expanded ? FluentIcons.chrome_restore : FluentIcons.full_screen,
                        size: 12,
                      ),
                      onPressed: widget.onToggleExpand,
                    ),
                  ),
                Tooltip(
                  message: '收起聊天',
                  child: IconButton(
                    style: const ButtonStyle(
                      padding: WidgetStatePropertyAll(EdgeInsets.all(5)),
                    ),
                    icon: const Icon(FluentIcons.chrome_close, size: 11),
                    onPressed: () => ctl.setVisible(false),
                  ),
                ),
              ],
            ),
          ),

          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (ai.vectorNotice != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(10, 8, 10, 0),
                    child: InfoBar(
                      title: const Text('向量检索提示'),
                      content: Text(ai.vectorNotice!),
                      severity: InfoBarSeverity.warning,
                      isLong: true,
                      action: HyperlinkButton(
                        onPressed: _openAiSettings,
                        child: const Text('配置嵌入模型', style: TextStyle(fontSize: 11.5)),
                      ),
                    ),
                  ),

                // Message list + Pending confirmation cards (lazy builder + per-item selection/repaint boundary)
                Expanded(
                  child: totalItemCount == 0
                      ? _EmptyChat(
                          focusPage: ai.focusPage,
                          onQuickDraft: _applyDraft,
                        )
                      : Stack(
                          children: [
                            NotificationListener<ScrollNotification>(
                              onNotification: _handleScrollNotification,
                              child: ListView.builder(
                                controller: _scrollCtrl,
                                padding: const EdgeInsets.all(12),
                                itemCount: totalItemCount,
                                itemBuilder: (context, index) {
                                  if (index < ai.messages.length) {
                                    final m = ai.messages[index];
                                    return RepaintBoundary(
                                      child: PlatformSelectionArea(
                                        child: _MessageBubble(
                                          message: m,
                                          toolEvents: m.stableId == null
                                              ? const []
                                              : (ai.messageToolEvents[m.stableId!] ?? const []),
                                          style: style,
                                          onCitationTap: _jumpCitation,
                                          onLinkTap: _handleLink,
                                          onLinkHover: _handleHover,
                                        ),
                                      ),
                                    );
                                  }
                                  var cursor = index - ai.messages.length;
                                  if (ai.streaming) {
                                    if (cursor == 0) {
                                      return RepaintBoundary(
                                        child: _MessageBubble(
                                          message: ChatMessageModel(
                                            sessionId: ai.session?.id ?? '',
                                            role: 'assistant',
                                            content: ai.streamingContent.isEmpty ? '正在思考并处理…' : ai.streamingContent,
                                            reasoning: ai.streamingReasoning,
                                            citations: ai.streamingCitations,
                                            createdAt: 0,
                                          ),
                                          toolEvents: ai.streamingToolEvents,
                                          style: style,
                                          streaming: true,
                                          onCitationTap: _jumpCitation,
                                          onLinkTap: _handleLink,
                                          onLinkHover: _handleHover,
                                        ),
                                      );
                                    }
                                    cursor--;
                                  }
                                  final act = sessionActions[cursor];
                                  return RepaintBoundary(
                                    child: _PendingActionCard(
                                      action: act,
                                      accent: accent,
                                      dark: dark,
                                      borderColor: borderColor,
                                      onConfirm: () async {
                                        final revision = act.revision;
                                        if (revision == null) {
                                          ctl.confirmPendingAction(act.id);
                                          return;
                                        }
                                        final approved = await showRouteRevisionDialog(context, ref, revision);
                                        if (!mounted || approved == null || !identical(ctl, ref.read(aiControllerProvider.notifier))) return;
                                        ctl.confirmPendingAction(act.id, approved: approved);
                                      },
                                      onCancel: () => ctl.cancelPendingAction(act.id),
                                    ),
                                  );
                                },
                              ),
                            ),
                            if (_showScrollToBottomBtn)
                              Positioned(
                                right: 14,
                                bottom: 12,
                                child: Tooltip(
                                  message: '回到底部',
                                  child: Button(
                                    key: const ValueKey('ai-scroll-to-bottom-btn'),
                                    onPressed: () => _scrollToBottom(force: true, animate: true),
                                    style: ButtonStyle(
                                      padding: const WidgetStatePropertyAll(
                                        EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                      ),
                                      shape: WidgetStatePropertyAll(
                                        RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                                      ),
                                    ),
                                    child: const Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(FluentIcons.chevron_down, size: 11),
                                        SizedBox(width: 4),
                                        Text('回到底部', style: TextStyle(fontSize: 11.5)),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                ),

                // Error banner
                if (ai.error != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
                    child: InfoBar(
                      title: const Text('请求失败'),
                      content: Text(ai.error!),
                      severity: InfoBarSeverity.error,
                      action: Wrap(
                        spacing: 6,
                        children: [
                          Button(onPressed: ctl.retryLast, child: const Text('重试')),
                          if (ai.errorKind == AiErrorKind.unauthorized)
                            FilledButton(
                              onPressed: _openAiSettings,
                              child: const Text('打开对话模型配置'),
                            ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),

          // Copilot-style composer card (input + model / reasoning / context controls)
          _buildComposerCard(
            context: context,
            ai: ai,
            ctl: ctl,
            settings: settings,
            settingsCtl: settingsCtl,
            theme: theme,
            dark: dark,
            accent: accent,
            borderColor: borderColor,
          ),
        ],
      ),
    );
    if (widget.embedded) return panel;
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ResizableDivider(
          key: const ValueKey('ai-panel-resize-divider'),
          tooltip: '拖拽调整聊天宽度（双击复原）',
          onDragUpdate: (dx) {
            final cur = _widthNotifier.value.clamp(260.0, maxPanelWidth);
            final next = (cur - dx).clamp(260.0, maxPanelWidth);
            if (next != _widthNotifier.value) {
              _widthNotifier.value = next;
            }
          },
          onDragEnd: () {
            final persisted = _widthNotifier.value.clamp(260.0, maxPanelWidth);
            _widthNotifier.value = persisted;
            ref.read(uiStateProvider).aiPanelWidth = persisted;
          },
          onDoubleTap: () {
            final next = 380.0.clamp(260.0, maxPanelWidth);
            _widthNotifier.value = next;
            ref.read(uiStateProvider).aiPanelWidth = next;
          },
        ),
        ValueListenableBuilder<double>(
          valueListenable: _widthNotifier,
          child: panel,
          builder: (context, width, child) => SizedBox(
            key: const ValueKey('ai-panel-body'),
            width: width.clamp(260.0, maxPanelWidth),
            child: child,
          ),
        ),
      ],
    );
  }

  Widget _buildComposerCard({
    required BuildContext context,
    required AiPanelState ai,
    required AiController ctl,
    required AppSettings settings,
    required SettingsController settingsCtl,
    required FluentThemeData theme,
    required bool dark,
    required Color accent,
    required Color borderColor,
  }) {
    final cardBg = dark ? const Color(0xFF252526) : const Color(0xFFFFFFFF);
    final cardBorder = _inputFocused ? accent.withValues(alpha: 0.75) : borderColor;

    final modelChoices = <String>[];
    final seenModels = <String>{};
    for (final raw in [
      if (settings.chatModel.trim().isNotEmpty) settings.chatModel.trim(),
      ...settings.chatModels,
    ]) {
      final m = raw.trim();
      if (m.isNotEmpty && seenModels.add(m)) modelChoices.add(m);
    }

    final reasoningLabel = switch (settings.chatReasoningEffort) {
      'low' => '思考: 低',
      'medium' => '思考: 中',
      'high' => '思考: 高',
      _ => '思考: 默认',
    };
    final contextLabel = settings.chatContextWindow == 500000 ? '500k' : '274k';

    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 10),
      child: Container(
        decoration: BoxDecoration(
          color: cardBg,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: cardBorder),
        ),
        padding: const EdgeInsets.fromLTRB(10, 6, 8, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Focus(
              onKeyEvent: (node, event) {
                if (event is KeyDownEvent &&
                    (event.logicalKey == LogicalKeyboardKey.enter ||
                        event.logicalKey == LogicalKeyboardKey.numpadEnter) &&
                    !HardwareKeyboard.instance.isShiftPressed) {
                  if (!ai.streaming) _send();
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              child: TextBox(
                controller: _inputCtrl,
                focusNode: _inputFocus,
                selectionControls: platformTextSelectionControls(),
                magnifierConfiguration: platformTextMagnifierConfiguration(),
                contextMenuBuilder: platformTextContextMenuBuilder,
                placeholder: '提问、制闪卡或调整学习路线… (Enter 发送，Shift+Enter 换行)',
                maxLines: 6,
                minLines: 2,
                padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
                decoration: WidgetStateProperty.all(const BoxDecoration()),
                foregroundDecoration: WidgetStateProperty.all(const BoxDecoration()),
                style: const TextStyle(fontSize: 13),
              ),
            ),
            const SizedBox(height: 6),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Wrap(
                    spacing: 4,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      // Model selector
                      DropDownButton(
                        placement: FlyoutPlacementMode.topLeft,
                        buttonBuilder: (ctx, onOpen) => _ComposerPill(
                          tooltip: '切换对话模型',
                          label: settings.chatModel.trim().isNotEmpty ? settings.chatModel.trim() : '选择模型',
                          maxWidth: 132,
                          onPressed: onOpen,
                        ),
                        items: [
                          for (final m in modelChoices)
                            MenuFlyoutItem(
                              leading: m == settings.chatModel
                                  ? Icon(FluentIcons.check_mark, size: 11, color: accent)
                                  : const SizedBox(width: 11),
                              text: Text(m, overflow: TextOverflow.ellipsis),
                              onPressed: () => settingsCtl.set('ai.chat.model', m),
                            ),
                          if (modelChoices.isNotEmpty) const MenuFlyoutSeparator(),
                          MenuFlyoutItem(
                            leading: const Icon(FluentIcons.sync, size: 12),
                            text: Text(_refreshingModels ? '正在刷新…' : '刷新模型列表'),
                            onPressed: _refreshingModels ? null : _refreshModels,
                          ),
                          MenuFlyoutItem(
                            leading: const Icon(FluentIcons.settings, size: 12),
                            text: const Text('配置对话模型…'),
                            onPressed: _openAiSettings,
                          ),
                        ],
                      ),

                      // Reasoning effort selector
                      DropDownButton(
                        placement: FlyoutPlacementMode.topLeft,
                        buttonBuilder: (ctx, onOpen) => _ComposerPill(
                          tooltip: '设置思考强度',
                          label: reasoningLabel,
                          onPressed: onOpen,
                        ),
                        items: [
                          for (final opt in const [
                            ('auto', '默认（自动）'),
                            ('low', '低 (low)'),
                            ('medium', '中 (medium)'),
                            ('high', '高 (high)'),
                          ])
                            MenuFlyoutItem(
                              leading: settings.chatReasoningEffort == opt.$1
                                  ? Icon(FluentIcons.check_mark, size: 11, color: accent)
                                  : const SizedBox(width: 11),
                              text: Text(opt.$2),
                              onPressed: () => settingsCtl.set('ai.chat.reasoningEffort', opt.$1),
                            ),
                        ],
                      ),

                      // Context window selector (default 274k & 500k)
                      DropDownButton(
                        placement: FlyoutPlacementMode.topLeft,
                        buttonBuilder: (ctx, onOpen) => _ComposerPill(
                          tooltip: '设置上下文大小',
                          label: contextLabel,
                          onPressed: onOpen,
                        ),
                        items: [
                          for (final opt in const [
                            (274000, '274k（默认）'),
                            (500000, '500k'),
                          ])
                            MenuFlyoutItem(
                              leading: settings.chatContextWindow == opt.$1
                                  ? Icon(FluentIcons.check_mark, size: 11, color: accent)
                                  : const SizedBox(width: 11),
                              text: Text(opt.$2),
                              onPressed: () => settingsCtl.set('ai.chat.contextWindow', opt.$1),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                if (ai.streaming)
                  FilledButton(
                    onPressed: ctl.stop,
                    style: const ButtonStyle(
                      padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 10, vertical: 5)),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(FluentIcons.stop, size: 11),
                        SizedBox(width: 4),
                        Text('停止', style: TextStyle(fontSize: 12)),
                      ],
                    ),
                  )
                else
                  FilledButton(
                    onPressed: _send,
                    style: const ButtonStyle(
                      padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 10, vertical: 6)),
                    ),
                    child: const Icon(FluentIcons.send, size: 13),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _PendingActionCard extends StatelessWidget {
  const _PendingActionCard({
    required this.action,
    required this.accent,
    required this.dark,
    required this.borderColor,
    required this.onConfirm,
    required this.onCancel,
  });

  final PendingAgentAction action;
  final Color accent;
  final bool dark;
  final Color borderColor;
  final VoidCallback onConfirm;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final isPending = action.status == PendingActionStatus.pending;
    final statusColor = switch (action.status) {
      PendingActionStatus.pending => accent,
      PendingActionStatus.executed => const Color(0xFF16A34A),
      PendingActionStatus.cancelled => theme.resources.textFillColorSecondary,
      PendingActionStatus.failed => const Color(0xFFDC2626),
    };
    final statusIcon = switch (action.status) {
      PendingActionStatus.pending => FluentIcons.shield_alert,
      PendingActionStatus.executed => FluentIcons.completed_solid,
      PendingActionStatus.cancelled => FluentIcons.cancel,
      PendingActionStatus.failed => FluentIcons.error_badge,
    };

    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: dark ? const Color(0xFF23262E) : const Color(0xFFF3F7FF),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: isPending ? accent.withValues(alpha: 0.6) : borderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(statusIcon, size: 15, color: statusColor),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  action.title,
                  style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            action.description,
            style: TextStyle(fontSize: 12, height: 1.45, color: theme.resources.textFillColorSecondary),
          ),
          if (action.previewMarkdown != null && action.previewMarkdown!.isNotEmpty) ...[
            const SizedBox(height: 8),
            Expander(
              header: Text(action.previewLabel, style: const TextStyle(fontSize: 12)),
              content: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 200),
                child: SingleChildScrollView(
                  child: Text(
                    action.previewMarkdown!,
                    style: const TextStyle(fontSize: 11.5, fontFamily: 'Consolas', height: 1.4),
                  ),
                ),
              ),
            ),
          ],
          const SizedBox(height: 10),
          if (isPending)
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                Button(onPressed: onCancel, child: const Text('取消', style: TextStyle(fontSize: 12))),
                const SizedBox(width: 8),
                FilledButton(onPressed: onConfirm, child: const Text('确认执行', style: TextStyle(fontSize: 12))),
              ],
            )
          else
            Text(
              action.resultMessage ?? '',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: statusColor),
            ),
        ],
      ),
    );
  }
}

class _ComposerPill extends StatelessWidget {
  const _ComposerPill({
    required this.tooltip,
    required this.label,
    required this.onPressed,
    this.maxWidth,
  });

  final String tooltip;
  final String label;
  final VoidCallback? onPressed;
  final double? maxWidth;

  @override
  Widget build(BuildContext context) {
    final fg = FluentTheme.of(context).resources.textFillColorSecondary;

    Widget labelWidget = Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(fontSize: 11.5, color: fg),
    );
    if (maxWidth != null) {
      labelWidget = ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth!),
        child: labelWidget,
      );
    }

    return Tooltip(
      message: tooltip,
      child: Button(
        onPressed: onPressed,
        style: const ButtonStyle(
          padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 7, vertical: 4)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            labelWidget,
            const SizedBox(width: 4),
            Icon(FluentIcons.chevron_down, size: 9, color: fg),
          ],
        ),
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  const _MessageBubble({
    required this.message,
    required this.style,
    required this.onCitationTap,
    required this.onLinkTap,
    required this.onLinkHover,
    this.toolEvents = const [],
    this.streaming = false,
  });

  final ChatMessageModel message;
  final List<AgentToolEvent> toolEvents;
  final ReaderStyle style;
  final void Function(ChatCitation) onCitationTap;
  final void Function(String href) onLinkTap;
  final void Function(String? href) onLinkHover;
  final bool streaming;

  static final LinkedHashMap<String, MdDocument> _mdCache = LinkedHashMap();

  MdDocument _parseCached(String content) {
    if (streaming) return MdParser.parse(content);
    final hit = _mdCache.remove(content);
    if (hit != null) {
      _mdCache[content] = hit;
      return hit;
    }
    final parsed = MdParser.parse(content);
    _mdCache[content] = parsed;
    if (_mdCache.length > 200) {
      _mdCache.remove(_mdCache.keys.first);
    }
    return parsed;
  }

  @override
  Widget build(BuildContext context) {
    final isUser = message.role == 'user';
    final s = style;

    if (isUser) {
      return Align(
        alignment: Alignment.centerRight,
        child: Container(
          margin: const EdgeInsets.only(bottom: 12, left: 28),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: s.accent.withValues(alpha: s.dark ? 0.28 : 0.14),
            borderRadius: BorderRadius.circular(8),
          ),
          child: LinkifiedText(
            message.content,
            style: s.body.copyWith(fontSize: 13.5),
            onLinkTap: onLinkTap,
          ),
        ),
      );
    }

    final doc = _parseCached(message.content);
    final citMap = {for (final c in message.citations) '[${c.index}]': c};

    final renderCtx = RenderContext(
      style: s,
      onLink: onLinkTap,
      onHover: onLinkHover,
      pageFile: '',
      libDir: '',
      mermaidBuilder: MermaidRenderer.isPlatformSupported
          ? (src) => MermaidBlock(
                key: ValueKey('ai-mmd-${src.trim().hashCode}-${s.dark}'),
                source: src,
                style: s,
                maxPreviewHeight: 320,
              )
          : null,
      citationBuilder: (token, textStyle) {
        final cit = citMap[token];
        if (cit == null) return null;
        return WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Tooltip(
              message: '${cit.libName} / ${cit.title} / ${cit.breadcrumb}\n${cit.snippet}',
              triggerMode: isMobileSelectionPlatform() ? TooltipTriggerMode.manual : null,
              child: GestureDetector(
                onTap: () => onCitationTap(cit),
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                    decoration: BoxDecoration(
                      color: s.accent.withValues(alpha: 0.18),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      token,
                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: s.accent),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );

    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: s.surface.withValues(alpha: s.dark ? 0.7 : 0.9),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: s.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (toolEvents.isNotEmpty) ...[
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final ev in toolEvents)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: ev.isError
                          ? const Color(0xFFDC2626).withValues(alpha: 0.12)
                          : (ev.isWrite
                              ? const Color(0xFF16A34A).withValues(alpha: 0.14)
                              : s.inlineCodeBg),
                      borderRadius: BorderRadius.circular(5),
                      border: Border.all(
                        color: ev.isError
                            ? const Color(0xFFDC2626).withValues(alpha: 0.4)
                            : (ev.isWrite ? const Color(0xFF16A34A).withValues(alpha: 0.4) : s.border),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          ev.isError
                              ? FluentIcons.warning
                              : (ev.isWrite ? FluentIcons.check_mark : FluentIcons.processing),
                          size: 11,
                          color: ev.isError
                              ? const Color(0xFFDC2626)
                              : (ev.isWrite ? const Color(0xFF16A34A) : s.muted),
                        ),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            ev.summary,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: ev.isError
                                  ? const Color(0xFFDC2626)
                                  : (ev.isWrite ? (s.dark ? const Color(0xFF86EFAC) : const Color(0xFF166534)) : s.muted),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
          ],
          if (message.reasoning.isNotEmpty) ...[
            Expander(
              header: Row(
                children: [
                  Icon(FluentIcons.lightbulb, size: 13, color: s.muted),
                  const SizedBox(width: 6),
                  Text('思考过程', style: TextStyle(fontSize: 12, color: s.muted)),
                ],
              ),
              content: Text(
                message.reasoning,
                style: TextStyle(fontSize: 12, color: s.muted, height: 1.5),
              ),
            ),
            const SizedBox(height: 8),
          ],
          ClipRect(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final block in doc.blocks) BlockView(block: block, ctx: renderCtx),
              ],
            ),
          ),
          if (streaming)
            const Padding(
              padding: EdgeInsets.only(top: 6),
              child: Align(
                alignment: Alignment.centerLeft,
                child: SizedBox(width: 14, height: 14, child: ProgressRing(strokeWidth: 2)),
              ),
            ),
          if (message.citations.isNotEmpty) ...[
            const SizedBox(height: 8),
            const Divider(style: DividerThemeData(horizontalMargin: EdgeInsets.zero)),
            const SizedBox(height: 8),
            Text('引用来源', style: TextStyle(fontSize: 11.5, color: s.muted, fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final c in message.citations)
                  Tooltip(
                    message: c.snippet,
                    triggerMode: isMobileSelectionPlatform() ? TooltipTriggerMode.manual : null,
                    child: GestureDetector(
                      onTap: () => onCitationTap(c),
                      child: MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                          decoration: BoxDecoration(
                            color: s.inlineCodeBg,
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(color: s.border),
                          ),
                          child: Text(
                            '[${c.index}] ${c.title}${c.breadcrumb.isNotEmpty && c.breadcrumb != c.title ? ' · ${c.breadcrumb}' : ''}',
                            style: TextStyle(fontSize: 11.5, color: s.link),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _EmptyChat extends StatelessWidget {
  const _EmptyChat({this.focusPage, this.onQuickDraft});
  final DocLocation? focusPage;
  final void Function(String)? onQuickDraft;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Zen ask what ?',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w500,
                letterSpacing: 0.4,
                color: theme.resources.textFillColorPrimary.withValues(alpha: 0.85),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '支持知识库问答、自动制闪卡、生成或调整学习路线',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: theme.resources.textFillColorSecondary),
            ),
            if (focusPage != null) ...[
              const SizedBox(height: 6),
              Text(
                '当前页：${focusPage!.page}',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: theme.resources.textFillColorSecondary),
              ),
            ],
            if (onQuickDraft != null) ...[
              const SizedBox(height: 14),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                alignment: WrapAlignment.center,
                children: [
                  for (final item in const [
                    ('生成学习路线', '请帮我生成并导入一条学习路线：'),
                    ('按今日内容制闪卡', '请根据我今天的学习任务帮我制作 3 张自测闪卡并加入卡组'),
                    ('查看进度与建议', '请查看我当前的学习进度、推迟状态与今日待办，并给出下一步建议'),
                  ])
                    Button(
                      style: const ButtonStyle(
                        padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 9, vertical: 5)),
                      ),
                      onPressed: () => onQuickDraft!(item.$2),
                      child: Text(item.$1, style: const TextStyle(fontSize: 11.5)),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
