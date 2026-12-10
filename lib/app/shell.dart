import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:window_manager/window_manager.dart';

import '../features/ai/ai_controller.dart';
import '../features/ai/ui/ai_panel.dart';
import '../features/flashcards/flashcards_page.dart';
import '../features/flashcards/review_page.dart';
import '../features/home/home_view.dart';
import '../features/learning/growth_page.dart';
import '../features/learning/route_page.dart';
import '../features/learning/today_page.dart';
import '../features/library/android_library_import.dart';
import '../features/library/library_controller.dart';
import '../features/library/library_transfer.dart';
import '../features/library/models.dart';
import '../features/library/validator/library_validator.dart';
import '../features/palette/command_registry.dart';
import '../features/palette/palette_overlay.dart';
import '../features/reader/navigation/navigation_controller.dart';
import '../features/reader/ui/reader_view.dart';
import '../features/settings/oobe/oobe_dialog.dart';
import '../features/settings/settings_controller.dart';
import '../features/settings/ui/settings_page.dart';
import '../features/sidebar/sidebar.dart';
import '../features/update/update_controller.dart';
import '../features/update/update_dialog.dart';
import 'android_shell.dart';
import 'learning_navigation.dart';
import 'platform_shells.dart';
import 'providers.dart';

/// Main application shell: frameless title bar + three-pane layout + overlays (doc 01 §1).
class AppShell extends ConsumerStatefulWidget {
  const AppShell({super.key, this.platform = TargetPlatform.windows});

  final TargetPlatform platform;

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell> {
  Timer? _noticeTimer;
  Timer? _startupUpdateTimer;
  final Set<LearningTab> _mountedTabs = <LearningTab>{LearningTab.today};

  @override
  void initState() {
    super.initState();
    _startupUpdateTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted) return;
      ref.read(updateControllerProvider.notifier).checkOnStartup(platform: widget.platform);
    });
  }

  @override
  void dispose() {
    _noticeTimer?.cancel();
    _startupUpdateTimer?.cancel();
    super.dispose();
  }

  void _openImportForm() {
    ref.read(paletteProvider.notifier).openSubmode(const FormSubmode(
          title: '从网站制作文档库',
          kind: FormModeKind.importLibrary,
        ));
  }

  void _openValidationFor(Library lib) {
    final libs = ref.read(libraryProvider).libraries;
    final res = ref.read(validationResultsProvider.notifier).runFor(lib, libs);
    ref.read(paletteProvider.notifier).openSubmode(DynamicSubmode(
          title: '校验结果 · ${lib.name}（${res.errorCount} 错误 / ${res.warningCount} 警告）',
          placeholder: '过滤问题编号或描述…',
          kind: DynamicModeKind.validationResults,
          validationSummaries: [res],
        ));
  }

  void _openChatHistory() {
    ref.read(paletteProvider.notifier).openSubmode(const DynamicSubmode(
          title: '历史对话',
          placeholder: '按标题或内容过滤历史对话…',
          kind: DynamicModeKind.chatHistory,
        ));
  }

  @override
  Widget build(BuildContext context) {
    final nav = ref.watch(navigationProvider);
    final lnav = ref.watch(learningNavProvider);
    final notice = ref.watch(noticeProvider);
    final settingsErr = ref.watch(settingsErrorProvider);
    final pal = ref.watch(paletteProvider);
    final theme = FluentTheme.of(context);
    final android = widget.platform == TargetPlatform.android;
    final mac = widget.platform == TargetPlatform.macOS;
    final viewPadding = MediaQuery.paddingOf(context);
    final androidWide = android &&
        MediaQuery.sizeOf(context).width - viewPadding.horizontal >= androidWideLayoutWidth;

    // 文档阅读或设置跳转时，自动同步到工作台一级导航（保证快捷键/命令面板直接打开文档）
    ref.listen(navigationProvider, (prev, next) {
      if (next.view == AppView.reader && (prev?.view != AppView.reader || prev?.location != next.location)) {
        final cur = ref.read(learningNavProvider);
        if (cur.tab != LearningTab.knowledge || cur.settingsOpen || cur.reviewActive) {
          ref.read(learningNavProvider.notifier).selectTab(LearningTab.knowledge);
        }
      } else if (next.view == AppView.settings && prev?.view != AppView.settings) {
        if (!ref.read(learningNavProvider).settingsOpen) {
          ref.read(learningNavProvider.notifier).openSettings(section: next.settingsSection);
        }
      }
    });

    // 同步控制器的状态提示（如推迟被服务端拒绝、并发答题排程覆盖、冲突、设备撤销）冒泡展示
    ref.listen(syncStatusProvider.select((s) => s.lastNotice), (_, next) {
      if (next != null && next.isNotEmpty) {
        ref.read(noticeProvider.notifier).show(next, title: '同步状态');
        ref.read(syncControllerProvider).clearNotice();
      }
    });

    // Auto-clear toast notice after 3.5 seconds.
    ref.listen(noticeProvider, (_, next) {
      _noticeTimer?.cancel();
      if (next != null) {
        _noticeTimer = Timer(const Duration(milliseconds: 3500), () {
          if (mounted) ref.read(noticeProvider.notifier).clear();
        });
      }
    });

    if (!lnav.settingsOpen && !lnav.reviewActive) {
      _mountedTabs.add(lnav.tab);
    }

    final knowledgeCenter = switch (nav.view) {
      AppView.reader => ReaderView(compact: android && !androidWide),
      AppView.home || AppView.settings => HomeView(
          mac: mac,
          onImportLibrary: _openImportForm,
          onValidateLibrary: _openValidationFor,
        ),
    };

    Widget buildTabPage(LearningTab tab) {
      if (!_mountedTabs.contains(tab)) return const SizedBox.shrink();
      final isCurrent = !lnav.settingsOpen && !lnav.reviewActive && lnav.tab == tab;
      final page = switch (tab) {
        LearningTab.today => TodayPage(wide: !android || androidWide),
        LearningTab.flashcards => const FlashcardsPage(),
        LearningTab.knowledge => knowledgeCenter,
        LearningTab.route => const RoutePage(),
        LearningTab.growth => GrowthPage(showSettingsAction: android && !androidWide),
      };
      return RepaintBoundary(
        child: TickerMode(
          enabled: isCurrent,
          child: page,
        ),
      );
    }

    final hasOverlayPage = lnav.settingsOpen || lnav.reviewActive;
    final Widget tabsStack = Offstage(
      offstage: hasOverlayPage,
      child: IndexedStack(
        index: lnav.tab.index,
        children: [for (final tab in LearningTab.values) buildTabPage(tab)],
      ),
    );

    final Widget center = Stack(
      fit: StackFit.expand,
      children: [
        tabsStack,
        if (lnav.settingsOpen)
          RepaintBoundary(
            child: SettingsPage(
              platform: widget.platform,
              onRerunOobe: () => ref.read(paletteProvider.notifier).openOobe(),
            ),
          )
        else if (lnav.reviewActive)
          RepaintBoundary(
            child: ReviewPage(
              deckId: lnav.reviewDeckId,
              includeDeckNew: lnav.reviewIncludeDeckNew,
            ),
          ),
      ],
    );

    final Widget body;
    if (android) {
      body = AndroidShell(
        content: center,
        wide: androidWide,
        onOpenChatHistory: _openChatHistory,
        onImportFolder: () => importAndroidLibrary(ref, context),
        onImportHelp: _openImportForm,
      );
    } else if (mac) {
      body = MacShell(content: center, onOpenChatHistory: _openChatHistory);
    } else {
      body = Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const RepaintBoundary(child: AppSidebar()),
          Expanded(
            child: RepaintBoundary(
              child: ColoredBox(
                color: theme.scaffoldBackgroundColor,
                child: center,
              ),
            ),
          ),
          RepaintBoundary(child: AiPanel(onOpenHistory: _openChatHistory)),
        ],
      );
    }

    return Container(
      color: theme.scaffoldBackgroundColor,
      child: Stack(
        children: [
          Column(
            children: [
              if (!android && !mac) const RepaintBoundary(child: _TitleBar()),
              if (settingsErr != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
                  child: InfoBar(
                    title: const Text('settings.json 加载失败（已保留旧设置）'),
                    content: Text(settingsErr),
                    severity: InfoBarSeverity.warning,
                    onClose: () => ref.read(settingsErrorProvider.notifier).set(null),
                  ),
                ),
              UpdateAvailableBanner(platform: widget.platform),
              Expanded(child: ExcludeFocus(excluding: android && pal.open, child: body)),
            ],
          ),

          // Hover link status pill (FR-LK-04) — isolated Consumer so hovering links never rebuilds AppShell/ReaderView.
          if (!android) const _HoverStatusPill(),

          // Toast notification（手机窄屏放在底部安全区上方，避免遮挡右上角日历和成长页设置按钮）
          if (notice != null)
            Positioned(
              top: android && !androidWide ? null : (android ? viewPadding.top + 54 : mac ? 64 : 46),
              bottom: android && !androidWide ? viewPadding.bottom + 20 : null,
              left: android && !androidWide ? viewPadding.left + 16 : null,
              right: android ? viewPadding.right + 16 : 16,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 400),
                child: InfoBar(
                  title: Text(notice.title ?? (notice.isError ? '错误' : '提示')),
                  content: Text(notice.message),
                  severity: notice.isError ? InfoBarSeverity.error : InfoBarSeverity.info,
                  onClose: () => ref.read(noticeProvider.notifier).clear(),
                ),
              ),
            ),

          // Floating Command Palette overlay (Ctrl+Shift+P)
          if (android)
            Positioned.fill(
              child: SafeArea(
                child: Padding(
                  padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
                  child: CommandPaletteOverlay(mobile: true, wide: androidWide),
                ),
              ),
            )
          else
            const CommandPaletteOverlay(),

          // First-Run OOBE Wizard (doc 06 §9)
          if (pal.showOobe)
            OobeDialog(
              platform: widget.platform,
              onComplete: () => ref.read(paletteProvider.notifier).closeOobe(),
              onCompleteAndImport: () {
                ref.read(paletteProvider.notifier).closeOobe();
                ref.read(libraryTransferProvider).importPackage();
              },
            ),
        ],
      ),
    );
  }
}

/// Isolated link hover status pill so updating [statusTextProvider] never rebuilds [AppShell] or [ReaderView].
class _HoverStatusPill extends ConsumerWidget {
  const _HoverStatusPill();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final statusText = ref.watch(statusTextProvider);
    if (statusText == null || statusText.isEmpty) {
      return const SizedBox.shrink();
    }
    final theme = FluentTheme.of(context);
    return Positioned(
      left: 12,
      bottom: 10,
      child: IgnorePointer(
        child: Container(
          constraints: const BoxConstraints(maxWidth: 520),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: theme.menuColor.withValues(alpha: 0.95),
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: theme.resources.surfaceStrokeColorDefault),
          ),
          child: Text(
            statusText,
            style: TextStyle(fontSize: 11.5, color: theme.resources.textFillColorSecondary),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );
  }
}

/// Minimal frameless Win11 title bar (FR-WIN-01, FR-WIN-02).
class _TitleBar extends ConsumerWidget {
  const _TitleBar();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final nav = ref.watch(navigationProvider);
    final lnav = ref.watch(learningNavProvider);
    final aiVisible = ref.watch(aiControllerProvider.select((s) => s.visible));
    final ws = ref.watch(windowServiceProvider);
    final theme = FluentTheme.of(context);
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    final borderColor = theme.resources.surfaceStrokeColorDefault;

    final titleText = !lnav.settingsOpen && lnav.tab == LearningTab.knowledge && nav.view == AppView.reader
        ? nav.page?.title ?? ''
        : '';

    return Container(
      constraints: const BoxConstraints(minHeight: 36),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: borderColor)),
      ),
      child: Row(
        children: [
          const SizedBox(width: 6),
          if (!settings.sidebarVisible && settings.sidebarCollapsedMode != 'iconBar')
            Tooltip(
              message: '展开侧边栏 (Ctrl+B)',
              child: IconButton(
                icon: Icon(
                  FluentIcons.global_nav_button,
                  size: 13,
                  color: theme.resources.textFillColorSecondary,
                ),
                onPressed: () => ref.read(settingsProvider.notifier).set('sidebar.visible', true),
              ),
            ),
          // Always-on-top pin button (FR-WIN-02)
          Tooltip(
            message: settings.alwaysOnTop ? '取消置顶' : '窗口置顶',
            child: IconButton(
              icon: Icon(
                settings.alwaysOnTop ? FluentIcons.pinned_solid : FluentIcons.pinned,
                size: 13,
                color: settings.alwaysOnTop ? accent : theme.resources.textFillColorSecondary,
              ),
              onPressed: () => ref.read(settingsProvider.notifier).toggle('window.alwaysOnTop'),
            ),
          ),
          // Back / Forward buttons
          Tooltip(
            message: '后退 (Alt+←)',
            child: IconButton(
              icon: const Icon(FluentIcons.back, size: 11),
              onPressed: nav.canBack ? () => ref.read(navigationProvider.notifier).back() : null,
            ),
          ),
          Tooltip(
            message: '前进 (Alt+→)',
            child: IconButton(
              icon: const Icon(FluentIcons.forward, size: 11),
              onPressed: nav.canForward ? () => ref.read(navigationProvider.notifier).forward() : null,
            ),
          ),
          // Drag area + double-click maximize/restore
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onDoubleTap: () => ws?.toggleMaximize(),
              child: DragToMoveArea(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      titleText,
                      style: TextStyle(fontSize: 12.5, color: theme.resources.textFillColorPrimary),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ),
            ),
          ),
          // Subtle Command Palette trigger & AI Panel toggle
          Tooltip(
            message: '命令面板 (Ctrl+Shift+P)',
            child: IconButton(
              icon: Icon(FluentIcons.search, size: 12.5, color: theme.resources.textFillColorSecondary),
              onPressed: () => ref.read(paletteProvider.notifier).openRoot(),
            ),
          ),
          Tooltip(
            message: aiVisible ? '收起聊天' : '打开聊天',
            child: IconButton(
              icon: Icon(
                aiVisible ? FluentIcons.chat_solid : FluentIcons.chat,
                size: 13.5,
                color: aiVisible ? accent : theme.resources.textFillColorSecondary,
              ),
              onPressed: () => ref.read(aiControllerProvider.notifier).togglePanel(),
            ),
          ),
          // Fullscreen toggle (F11)
          ValueListenableBuilder<bool>(
            valueListenable: ws?.fullScreenNotifier ?? const AlwaysStoppedAnimation<bool>(false),
            builder: (context, isFullScreen, _) => Tooltip(
              message: isFullScreen ? '退出全屏 (F11)' : '全屏 (F11)',
              child: IconButton(
                key: const ValueKey('window-fullscreen-btn'),
                icon: Icon(
                  isFullScreen ? FluentIcons.back_to_window : FluentIcons.full_screen,
                  size: 12.5,
                  color: isFullScreen ? accent : theme.resources.textFillColorSecondary,
                ),
                onPressed: () => ws?.toggleFullScreen(),
              ),
            ),
          ),
          const SizedBox(width: 4),
          // Minimize, Maximize/Restore & Close (FR-WIN-01, FR-WIN-05)
          _WindowCaptionBtn(
            icon: FluentIcons.chrome_minimize,
            tooltip: '最小化',
            onPressed: () => ws?.minimize(),
          ),
          ValueListenableBuilder<bool>(
            valueListenable: ws?.maximizedNotifier ?? const AlwaysStoppedAnimation<bool>(false),
            builder: (context, isMaximized, _) => _WindowCaptionBtn(
              key: const ValueKey('window-maximize-btn'),
              icon: isMaximized ? FluentIcons.chrome_restore : FluentIcons.checkbox,
              tooltip: isMaximized ? '向下还原' : '最大化',
              onPressed: () => ws?.toggleMaximize(),
            ),
          ),
          _WindowCaptionBtn(
            icon: FluentIcons.chrome_close,
            tooltip: settings.closeToTray ? '最小化到托盘' : '关闭',
            isClose: true,
            onPressed: () => ws?.close(),
          ),
        ],
      ),
    );
  }
}

class _WindowCaptionBtn extends StatelessWidget {
  const _WindowCaptionBtn({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.isClose = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  final bool isClose;

  @override
  Widget build(BuildContext context) {
    final res = FluentTheme.of(context).resources;
    return Tooltip(
      message: tooltip,
      child: HoverButton(
        onPressed: onPressed,
        builder: (context, states) {
          final hoveredOrPressed = states.isHovered || states.isPressed;
          final Color bg;
          if (isClose) {
            bg = states.isPressed
                ? const Color(0xFFC42B1C)
                : states.isHovered
                    ? const Color(0xFFE81123)
                    : Colors.transparent;
          } else {
            bg = states.isPressed
                ? res.subtleFillColorTertiary
                : states.isHovered
                    ? res.subtleFillColorSecondary
                    : Colors.transparent;
          }
          final fg = (isClose && hoveredOrPressed) ? Colors.white : res.textFillColorPrimary;
          return FocusBorder(
            focused: states.isFocused,
            child: Container(
              width: 42,
              height: 36,
              color: bg,
              alignment: Alignment.center,
              child: Icon(icon, size: 10, color: fg),
            ),
          );
        },
      ),
    );
  }
}
