import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../features/ai/ai_controller.dart';
import '../features/ai/ui/ai_panel.dart';
import '../features/library/library_controller.dart';
import '../features/library/library_transfer.dart';
import '../features/palette/command_registry.dart';
import '../features/reader/find/find_controller.dart';
import '../features/reader/navigation/navigation_controller.dart';
import '../features/settings/settings_controller.dart';
import '../features/sync/sync_controller.dart';
import 'fluent_nav_indicator.dart';
import 'learning_navigation.dart';
import 'platform_shells.dart';
import 'platform_text_menu.dart';
import 'providers.dart';

const androidWideLayoutWidth = 720.0;
const _threePaneWidth = 960.0;
const _sidebarWidth = 228.0;
const _chatWidth = 320.0;
const _touchButtonStyle = ButtonStyle(
  padding: WidgetStatePropertyAll(
    EdgeInsets.symmetric(horizontal: 12, vertical: 12),
  ),
);

class AndroidShell extends ConsumerStatefulWidget {
  const AndroidShell({
    super.key,
    required this.content,
    required this.wide,
    required this.onOpenChatHistory,
    required this.onImportFolder,
    required this.onImportHelp,
  });

  final Widget content;
  final bool wide;
  final VoidCallback onOpenChatHistory;
  final VoidCallback onImportFolder;
  final VoidCallback onImportHelp;

  @override
  ConsumerState<AndroidShell> createState() => _AndroidShellState();
}

class _AndroidShellState extends ConsumerState<AndroidShell>
    with SingleTickerProviderStateMixin {
  late final AnimationController _drawerCtrl;
  bool _draggingDrawer = false;
  bool _drawerVisible = false;
  double _currentDrawerWidth = 260.0;
  bool _hasActiveTextSelection = activeTextSelectionNotifier.value;

  @override
  void initState() {
    super.initState();
    _drawerCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
      reverseDuration: const Duration(milliseconds: 190),
    )..addListener(_onDrawerTick);
    activeTextSelectionNotifier.addListener(_onSelectionActiveChanged);
  }

  void _onSelectionActiveChanged() {
    final active = activeTextSelectionNotifier.value;
    if (active != _hasActiveTextSelection && mounted) {
      setState(() => _hasActiveTextSelection = active);
    }
  }

  void _onDrawerTick() {
    final visible = _drawerCtrl.value > 0.001;
    if (visible != _drawerVisible && mounted) {
      setState(() => _drawerVisible = visible);
    }
  }

  @override
  void didUpdateWidget(covariant AndroidShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.wide && !oldWidget.wide && _drawerCtrl.value > 0) {
      _drawerCtrl.value = 0;
    }
  }

  @override
  void dispose() {
    activeTextSelectionNotifier.removeListener(_onSelectionActiveChanged);
    _drawerCtrl
      ..removeListener(_onDrawerTick)
      ..dispose();
    super.dispose();
  }

  void _openDrawer() {
    _drawerCtrl.animateTo(1.0, curve: Curves.easeOutCubic);
  }

  void _closeDrawer() {
    _drawerCtrl.animateTo(0.0, curve: Curves.easeOutCubic);
  }

  void _onDragStart(DragStartDetails details) {
    _draggingDrawer = true;
  }

  void _onDragUpdate(DragUpdateDetails details, double drawerWidth) {
    if (!_draggingDrawer || drawerWidth <= 0) return;
    final dx = details.delta.dx;
    if (_drawerCtrl.value == 0 && dx <= 0) return;
    _drawerCtrl.value = (_drawerCtrl.value + dx / drawerWidth).clamp(0.0, 1.0);
  }

  void _onScopedDragUpdate(DragUpdateDetails details) =>
      _onDragUpdate(details, _currentDrawerWidth);

  void _onDragEnd(DragEndDetails details) {
    if (!_draggingDrawer) return;
    _draggingDrawer = false;
    final vx = details.velocity.pixelsPerSecond.dx;
    if (vx > 320) {
      _openDrawer();
    } else if (vx < -320) {
      _closeDrawer();
    } else if (_drawerCtrl.value >= 0.35) {
      _openDrawer();
    } else {
      _closeDrawer();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final nav = ref.watch(navigationProvider);
    final lnav = ref.watch(learningNavProvider);
    final lnavCtl = ref.read(learningNavProvider.notifier);
    final ai = ref.watch(aiControllerProvider.select((s) => s.visible));
    final palette = ref.watch(paletteProvider.select((s) => s.open));
    final findOpen = ref.watch(findProvider.select((s) => s.open));
    final sidebar = ref.watch(settingsProvider.select((s) => s.sidebarVisible));
    final syncStatus = ref.watch(syncStatusProvider);
    final navigation = ref.read(navigationProvider.notifier);
    final chat = ref.read(aiControllerProvider.notifier);
    final commands = ref.read(paletteProvider.notifier);

    final wide = widget.wide;
    final inKnowledge = !lnav.settingsOpen && !lnav.reviewActive && lnav.tab == LearningTab.knowledge;
    final reading = inKnowledge && nav.view == AppView.reader;
    final knowledgeHome = inKnowledge && nav.view == AppView.home;
    final fullScreenChat = ai && !wide;
    final chrome = theme.resources.solidBackgroundFillColorBase;
    final border = BorderSide(color: theme.resources.surfaceStrokeColorDefault);

    // 手机端：仅在知识库、设置或全屏文档问答时显示顶部栏；今日/闪卡/路线/成长全屏无冗余栏
    final showTopBar = wide || inKnowledge || lnav.settingsOpen || fullScreenChat;
    final allowDrawerGesture =
        !wide && !fullScreenChat && !palette && !findOpen && !lnav.reviewActive && !_hasActiveTextSelection;
    final activeNavKey = lnav.settingsOpen ? 'settings' : 'tab:${lnav.tab.name}';

    if (!wide) {
      ref.listen(navigationProvider.select((s) => (s.view, s.location)), (
        _,
        next,
      ) {
        if (next.$1 != AppView.home && ref.read(aiControllerProvider).visible) {
          chat.setVisible(false);
        }
      });
    }

    void back() {
      if (lnav.settingsOpen) {
        lnavCtl.closeSettings();
        return;
      }
      if (lnav.reviewActive) {
        lnavCtl.closeReview();
        return;
      }
      if (inKnowledge) {
        if (nav.canBack) {
          navigation.back();
        } else {
          navigation.goHome(push: false);
        }
        return;
      }
      if (lnav.tab != LearningTab.today) {
        lnavCtl.selectTab(LearningTab.today);
      }
    }

    void selectTab(LearningTab tab) {
      if (!wide) {
        chat.setVisible(false);
        _closeDrawer();
      }
      lnavCtl.selectTab(tab);
      if (tab == LearningTab.knowledge && nav.view == AppView.settings) {
        navigation.goHome(push: false);
      }
    }

    void openSettings() {
      if (!wide) {
        chat.setVisible(false);
        _closeDrawer();
      }
      lnavCtl.openSettings();
    }

    final isRootHome = !lnav.settingsOpen && !lnav.reviewActive && lnav.tab == LearningTab.today;
    final dark = theme.brightness == Brightness.dark;
    final overlayStyle = SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: dark ? Brightness.light : Brightness.dark,
      statusBarBrightness: dark ? Brightness.dark : Brightness.light,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarIconBrightness: dark ? Brightness.light : Brightness.dark,
    );

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlayStyle,
      child: PopScope(
        canPop: !_drawerVisible && !palette && !ai && !findOpen && isRootHome,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) return;
          if (_drawerVisible) {
            _closeDrawer();
          } else if (palette) {
            commands.close();
          } else if (ai) {
            chat.setVisible(false);
          } else if (findOpen) {
            ref.read(findProvider.notifier).close();
          } else {
            back();
          }
        },
        child: Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final fitsThreePanes = constraints.maxWidth >= _threePaneWidth;
              final showSidebar = wide && sidebar && (!ai || fitsThreePanes);
              final drawerWidth = (constraints.maxWidth * 0.76).clamp(236.0, 276.0);
              _currentDrawerWidth = drawerWidth;

              final mainColumn = RepaintBoundary(
                child: SafeArea(
                  child: Column(
                    children: [
                  if (showTopBar)
                    Container(
                      constraints: const BoxConstraints(minHeight: 54),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: chrome,
                        border: Border(bottom: border),
                      ),
                      child: Row(
                        children: [
                          if (wide)
                            _TouchAction(
                              FluentIcons.open_pane,
                              showSidebar ? '收起侧栏' : '展开侧栏',
                              () {
                                if (ai && !fitsThreePanes) chat.setVisible(false);
                                ref
                                    .read(settingsProvider.notifier)
                                    .set('sidebar.visible', !showSidebar);
                              },
                            )
                          else if (!fullScreenChat && !lnav.settingsOpen && !reading)
                            _TouchAction(
                              FluentIcons.global_nav_button,
                              '打开导航菜单',
                              _openDrawer,
                            ),
                          if (wide || lnav.settingsOpen || (reading && !fullScreenChat))
                            _TouchAction(
                              FluentIcons.back,
                              '返回',
                              (lnav.settingsOpen || reading || nav.canBack) ? back : null,
                            ),
                          if (wide && inKnowledge)
                            _TouchAction(
                              FluentIcons.forward,
                              '前进',
                              nav.canForward ? navigation.forward : null,
                            ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              fullScreenChat
                                  ? '文档问答'
                                  : lnav.settingsOpen
                                      ? '设置'
                                      : lnav.reviewActive
                                          ? '闪卡抽背'
                                          : switch (lnav.tab) {
                                              LearningTab.knowledge =>
                                                reading ? (nav.page?.lib.name ?? '阅读') : '知识库',
                                              _ => lnav.tab.label,
                                            },
                              style: theme.typography.subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (reading && !fullScreenChat && !showSidebar)
                            _TouchAction(
                              FluentIcons.bulleted_list,
                              '章节目录',
                              () => _showOutline(context),
                            ),
                          if (inKnowledge && !fullScreenChat) ...[
                            Button(
                              style: _touchButtonStyle,
                              onPressed: () => openPlatformSearch(ref),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(FluentIcons.search, size: 15),
                                  const SizedBox(width: 6),
                                  Text(wide ? '搜索文档' : '搜索'),
                                ],
                              ),
                            ),
                            _TouchAction(
                              FluentIcons.chat,
                              ai ? '关闭问答' : '打开问答',
                              chat.togglePanel,
                              selected: ai,
                            ),
                          ],
                          if (inKnowledge || wide)
                            _TouchMenu(
                              label: '更多操作',
                              items: [
                                if (reading && !fullScreenChat)
                                  MenuFlyoutItem(
                                    text: const Text('页内查找'),
                                    onPressed: () =>
                                        ref.read(findProvider.notifier).open(),
                                  ),
                                MenuFlyoutItem(
                                  text: const Text('全文搜索'),
                                  onPressed: () => openPlatformSearch(ref),
                                ),
                                MenuFlyoutItem(
                                  text: const Text('命令面板'),
                                  onPressed: commands.openRoot,
                                ),
                                if (!lnav.settingsOpen && wide)
                                  MenuFlyoutItem(
                                    text: const Text('设置'),
                                    onPressed: openSettings,
                                  ),
                              ],
                            ),
                        ],
                      ),
                    ),
                  Expanded(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        Padding(
                          padding: EdgeInsets.only(
                            right: wide && ai ? _chatWidth : 0,
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (showSidebar)
                                Container(
                                  width: _sidebarWidth,
                                  decoration: BoxDecoration(
                                    color: chrome,
                                    border: Border(right: border),
                                  ),
                                  child: _AndroidNavPane(
                                    activeNavKey: activeNavKey,
                                    currentTab: lnav.tab,
                                    settingsOpen: lnav.settingsOpen,
                                    showOutline: inKnowledge,
                                    syncStatus: syncStatus,
                                    settingsBtnKey: const ValueKey('tablet-sidebar-settings-btn'),
                                    onSelectTab: selectTab,
                                    onOpenSettings: openSettings,
                                  ),
                                ),
                              Expanded(
                                key: const ValueKey('android-content'),
                                child: Visibility(
                                  visible: !fullScreenChat,
                                  maintainState: true,
                                  child: ColoredBox(
                                    color: theme
                                        .resources
                                        .solidBackgroundFillColorQuarternary,
                                    child: knowledgeHome
                                        ? _AndroidLibrary(
                                            wide: wide,
                                            onImportFolder: widget.onImportFolder,
                                            onImportHelp: widget.onImportHelp,
                                          )
                                        : widget.content,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (ai)
                          Positioned(
                            top: 0,
                            bottom: 0,
                            right: 0,
                            width: wide ? _chatWidth : constraints.maxWidth,
                            child: AiPanel(
                              onOpenHistory: widget.onOpenChatHistory,
                              embedded: true,
                              onNavigateToDocument: wide ? null : () => chat.setVisible(false),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
                ),
                ),
              );

              final Widget? drawerPanel = (!wide && _drawerVisible)
                  ? RepaintBoundary(
                      child: GestureDetector(
                        behavior: HitTestBehavior.translucent,
                        onHorizontalDragStart: _onDragStart,
                        onHorizontalDragUpdate: (d) => _onDragUpdate(d, drawerWidth),
                        onHorizontalDragEnd: _onDragEnd,
                        child: Container(
                          key: const ValueKey('android-nav-drawer'),
                          decoration: BoxDecoration(
                            color: chrome,
                            borderRadius: const BorderRadius.horizontal(
                              right: Radius.circular(8),
                            ),
                            border: Border(right: border),
                            boxShadow: const [
                              BoxShadow(
                                color: Color(0x47000000),
                                blurRadius: 20,
                                offset: Offset(4, 0),
                              ),
                            ],
                          ),
                          child: SafeArea(
                            right: false,
                            child: _AndroidNavPane(
                              activeNavKey: activeNavKey,
                              currentTab: lnav.tab,
                              settingsOpen: lnav.settingsOpen,
                              showOutline: false,
                              showHeader: true,
                              syncStatus: syncStatus,
                              settingsBtnKey: const ValueKey('android-drawer-settings-btn'),
                              onCloseHeader: _closeDrawer,
                              onSelectTab: selectTab,
                              onOpenSettings: openSettings,
                            ),
                          ),
                        ),
                      ),
                    )
                  : null;

              // 保持宽窄屏共享同一棵 RawGestureDetector -> Stack -> AndroidDrawerDragScope 父树结构，
              // 确保横竖屏/分屏切换或选区激活时 ReaderView 等页面状态不重建；
              // 抽屉未展开时仅接受右滑（配合 PlatformSelectionArea 内的同类识别器实现屏幕任意位置右滑唤出），
              // 文本选中期间 allowDrawerGesture 自动关闭，避免干扰 48x48 不透明水滴把手拖拽。
              return RawGestureDetector(
                behavior: HitTestBehavior.translucent,
                gestures: allowDrawerGesture
                    ? <Type, GestureRecognizerFactory>{
                        AndroidDrawerDragRecognizer:
                            GestureRecognizerFactoryWithHandlers<
                                AndroidDrawerDragRecognizer>(
                          () => AndroidDrawerDragRecognizer(debugOwner: this),
                          (AndroidDrawerDragRecognizer instance) {
                            instance
                              ..allowLeft = _drawerVisible
                              ..onStart = _onDragStart
                              ..onUpdate = _onScopedDragUpdate
                              ..onEnd = _onDragEnd;
                          },
                        ),
                      }
                    : const <Type, GestureRecognizerFactory>{},
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    AndroidDrawerDragScope(
                      enabled: allowDrawerGesture,
                      onDragStart: _onDragStart,
                      onDragUpdate: _onScopedDragUpdate,
                      onDragEnd: _onDragEnd,
                      child: mainColumn,
                    ),
                    // 极克制的左侧边缘滑动把手提示（不占空间、不遮挡标题或正文）
                    if (allowDrawerGesture && !_drawerVisible)
                      Positioned(
                        left: 0,
                        top: (constraints.maxHeight * 0.42).clamp(96.0, constraints.maxHeight - 80.0),
                        child: Semantics(
                          button: true,
                          label: '打开导航菜单',
                          child: GestureDetector(
                            key: const ValueKey('android-drawer-edge-handle'),
                            behavior: HitTestBehavior.opaque,
                            onTap: _openDrawer,
                            onHorizontalDragStart: _onDragStart,
                            onHorizontalDragUpdate: (d) => _onDragUpdate(d, drawerWidth),
                            onHorizontalDragEnd: _onDragEnd,
                            child: SizedBox(
                              width: 18,
                              height: 56,
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: Container(
                                  margin: const EdgeInsets.only(left: 2),
                                  width: 3.5,
                                  height: 40,
                                  decoration: BoxDecoration(
                                    color: theme.resources.textFillColorTertiary.withValues(alpha: 0.55),
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    // 手机端滑出式电脑风格左侧导航抽屉：纯 GPU FadeTransition + Transform.translate（0 重排、0 子树重建）
                    if (drawerPanel != null) ...[
                      Positioned.fill(
                        child: GestureDetector(
                          key: const ValueKey('android-drawer-scrim'),
                          behavior: HitTestBehavior.opaque,
                          onTap: _closeDrawer,
                          onHorizontalDragStart: _onDragStart,
                          onHorizontalDragUpdate: (d) => _onDragUpdate(d, drawerWidth),
                          onHorizontalDragEnd: _onDragEnd,
                          child: FadeTransition(
                            opacity: _drawerCtrl,
                            child: const ColoredBox(color: Color(0x6B000000)),
                          ),
                        ),
                      ),
                      Positioned(
                        top: 0,
                        bottom: 0,
                        left: 0,
                        width: drawerWidth,
                        child: AnimatedBuilder(
                          animation: _drawerCtrl,
                          builder: (context, child) => Transform.translate(
                            offset: Offset(-drawerWidth * (1.0 - _drawerCtrl.value), 0),
                            child: child,
                          ),
                          child: drawerPanel,
                        ),
                      ),
                    ],
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  void _showOutline(BuildContext context) {
    showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (context) {
        final theme = FluentTheme.of(context);
        return Align(
          alignment: Alignment.bottomCenter,
          child: FractionallySizedBox(
            widthFactor: 1,
            heightFactor: .67,
            child: ClipRRect(
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(12),
              ),
              child: ColoredBox(
                color: theme.menuColor,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(
                        left: 18,
                        right: 8,
                        top: 4,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '章节目录',
                              style: theme.typography.subtitle,
                            ),
                          ),
                          _TouchAction(
                            FluentIcons.chrome_close,
                            '关闭目录',
                            () => Navigator.pop(context),
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: DocumentOutline(
                        compact: false,
                        touch: true,
                        onOpenPage: () => Navigator.pop(context),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 手机抽屉与平板侧栏共用的 WinUI 3 导航面板（复用桌面同款蓝条滑动动效）。
class _AndroidNavPane extends StatelessWidget {
  const _AndroidNavPane({
    required this.activeNavKey,
    required this.currentTab,
    required this.settingsOpen,
    required this.showOutline,
    required this.syncStatus,
    required this.settingsBtnKey,
    required this.onSelectTab,
    required this.onOpenSettings,
    this.showHeader = false,
    this.onCloseHeader,
  });

  final String activeNavKey;
  final LearningTab currentTab;
  final bool settingsOpen;
  final bool showOutline;
  final SyncStatus syncStatus;
  final Key settingsBtnKey;
  final ValueChanged<LearningTab> onSelectTab;
  final VoidCallback onOpenSettings;
  final bool showHeader;
  final VoidCallback? onCloseHeader;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final res = theme.resources;

    return FluentNavTrack<String>(
      selectedKey: activeNavKey,
      axis: Axis.vertical,
      indicatorLength: 16,
      edgeInset: 0,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (showHeader)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 10, 12, 8),
              child: Row(
                children: [
                  Tooltip(
                    message: '收起导航菜单',
                    child: IconButton(
                      icon: const Icon(FluentIcons.global_nav_button, size: 16),
                      style: const ButtonStyle(
                        padding: WidgetStatePropertyAll(EdgeInsets.all(10)),
                      ),
                      onPressed: onCloseHeader,
                    ),
                  ),
                  const SizedBox(width: 6),
                  const Expanded(
                    child: Text(
                      'Flstudy',
                      style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            )
          else
            const SizedBox(height: 8),

          for (final t in LearningTab.values)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              child: _AndroidNavRow(
                navKey: 'tab:${t.name}',
                icon: t.icon,
                label: t.label,
                selected: !settingsOpen && currentTab == t,
                onTap: () => onSelectTab(t),
              ),
            ),

          if (showOutline) ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(10, 8, 10, 4),
              child: Divider(style: DividerThemeData(horizontalMargin: EdgeInsets.zero)),
            ),
            const Expanded(
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: 6),
                child: DocumentOutline(compact: true, touch: true),
              ),
            ),
          ] else
            const Spacer(),

          const Divider(style: DividerThemeData(horizontalMargin: EdgeInsets.zero)),

          if (syncStatus.isBound)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 12, 0),
              child: Row(
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: switch (syncStatus.connection) {
                        SyncConnectionState.connected => const Color(0xFF16A34A),
                        SyncConnectionState.syncing || SyncConnectionState.connecting => const Color(0xFF2563EB),
                        SyncConnectionState.revoked || SyncConnectionState.error => const Color(0xFFDC2626),
                        _ => const Color(0xFF9CA3AF),
                      },
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      syncStatus.conflictCount > 0
                          ? '冲突 ${syncStatus.conflictCount}'
                          : (syncStatus.accountName ?? syncStatus.connection.label),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: res.textFillColorSecondary),
                    ),
                  ),
                ],
              ),
            ),

          Padding(
            padding: const EdgeInsets.all(8),
            child: _AndroidNavRow(
              key: settingsBtnKey,
              navKey: 'settings',
              icon: FluentIcons.settings,
              label: '设置',
              selected: settingsOpen,
              onTap: onOpenSettings,
            ),
          ),
        ],
      ),
    );
  }
}

class _AndroidNavRow extends StatelessWidget {
  const _AndroidNavRow({
    super.key,
    required this.navKey,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String navKey;
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final res = theme.resources;
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    return FluentNavItemSurface<String>(
      navKey: navKey,
      selected: selected,
      onTap: onTap,
      builder: (context, states, _) => ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 42),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              Icon(
                icon,
                size: 17,
                color: selected ? accent : res.textFillColorPrimary,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                    color: res.textFillColorPrimary,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _TouchAction extends StatelessWidget {
  const _TouchAction(
    this.icon,
    this.label,
    this.onPressed, {
    this.selected = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    return Tooltip(
      message: label,
      child: IconButton(
        icon: Icon(icon, size: 18, color: selected ? accent : null),
        onPressed: onPressed,
        style: const ButtonStyle(
          padding: WidgetStatePropertyAll(EdgeInsets.all(15)),
        ),
      ),
    );
  }
}

class _TouchMenu extends StatelessWidget {
  const _TouchMenu({required this.label, required this.items});

  final String label;
  final List<MenuFlyoutItemBase> items;

  @override
  Widget build(BuildContext context) {
    return DropDownButton(
      placement: FlyoutPlacementMode.bottomRight,
      buttonBuilder: (context, onOpen) =>
          _TouchAction(FluentIcons.more, label, onOpen),
      items: items,
    );
  }
}

class _AndroidLibrary extends ConsumerWidget {
  const _AndroidLibrary({
    required this.wide,
    required this.onImportFolder,
    required this.onImportHelp,
  });

  final bool wide;
  final VoidCallback onImportFolder;
  final VoidCallback onImportHelp;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(libraryProvider);
    final theme = FluentTheme.of(context);
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    final transfer = ref.read(libraryTransferProvider);
    final inset = wide ? 28.0 : 16.0;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 980),
        child: PlatformSelectionArea(
          child: ListView(
          padding: EdgeInsets.fromLTRB(inset, wide ? 24 : 16, inset, 24),
          children: [
            Text('文档库', style: theme.typography.title),
            const SizedBox(height: 4),
            Text(
              state.loading && !state.loadedOnce
                  ? '正在读取文档库…'
                  : state.libraries.isEmpty
                  ? '导入其他设备导出的资料包，或选择本地 Markdown 文件夹。'
                  : '${state.libraries.length} 个本地文档库',
              style: theme.typography.body?.copyWith(
                color: theme.resources.textFillColorSecondary,
              ),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton(
                  style: _touchButtonStyle,
                  onPressed: transfer.importPackage,
                  child: const Text('导入资料包'),
                ),
                Button(
                  style: _touchButtonStyle,
                  onPressed: onImportFolder,
                  child: const Text('导入文件夹'),
                ),
                HyperlinkButton(
                  onPressed: onImportHelp,
                  child: const Text('从网站制作文档库'),
                ),
              ],
            ),
            const SizedBox(height: 20),
            if (state.loading && !state.loadedOnce)
              const Center(child: ProgressRing())
            else
              LayoutBuilder(
                builder: (context, constraints) {
                  final width = constraints.maxWidth;
                  final cardWidth = width >= 600 ? (width - 10) / 2 : width;
                  return Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    children: [
                      for (final lib in state.libraries)
                        SizedBox(
                          width: cardWidth,
                          child: Card(
                            padding: EdgeInsets.zero,
                            child: ListTile(
                              margin: EdgeInsets.zero,
                              leading: Icon(
                                FluentIcons.reading_mode,
                                size: 20,
                                color: accent,
                              ),
                              title: Text(
                                lib.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                '${lib.defaultVersion.label} · ${lib.pageCount} 页',
                              ),
                              onPressed: () => ref
                                  .read(navigationProvider.notifier)
                                  .openLibrary(lib),
                              trailing: _TouchMenu(
                                label: '文档库操作',
                                items: [
                                  MenuFlyoutItem(
                                    text: const Text('导出资料包'),
                                    onPressed: () =>
                                        transfer.exportPackage(lib),
                                  ),
                                  MenuFlyoutItem(
                                    text: const Text('分享资料包'),
                                    onPressed: () =>
                                        transfer.sharePackage(lib, null),
                                  ),
                                  const MenuFlyoutSeparator(),
                                  MenuFlyoutItem(
                                    leading: Icon(
                                      FluentIcons.delete,
                                      size: 14,
                                      color: theme
                                          .resources
                                          .systemFillColorCritical,
                                    ),
                                    text: Text(
                                      '删除文档库',
                                      style: TextStyle(
                                        color: theme
                                            .resources
                                            .systemFillColorCritical,
                                      ),
                                    ),
                                    onPressed: () =>
                                        transfer.deleteLibrary(context, lib),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
          ],
          ),
        ),
      ),
    );
  }
}
