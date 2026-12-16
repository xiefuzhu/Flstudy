import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/fluent_nav_indicator.dart';
import '../../app/learning_navigation.dart';
import '../../app/providers.dart';
import '../../app/resizable_divider.dart';
import '../library/library_controller.dart';
import '../library/models.dart';
import '../reader/navigation/navigation_controller.dart';
import '../settings/settings_controller.dart';
import '../sync/sync_controller.dart';
import '../update/update_controller.dart';

/// Fluent UI 统一主导航侧栏：一级包含「今日 / 闪卡 / 知识库 / 路线 / 成长」，
/// 切入「知识库」时自动展开子级文档库选择、资料库总览与章节目录树，切到其他一级模块时自动折叠。
class AppSidebar extends ConsumerStatefulWidget {
  const AppSidebar({super.key});

  @override
  ConsumerState<AppSidebar> createState() => _AppSidebarState();
}

class _AppSidebarState extends ConsumerState<AppSidebar> {
  final Set<String> _expanded = {};
  late final ValueNotifier<double> _widthNotifier;
  String? _lastAutoExpandedPage;
  bool _knowledgeDrawerExpanded = true;
  bool _wasInKnowledge = false;

  @override
  void initState() {
    super.initState();
    _widthNotifier = ValueNotifier<double>(
      ref.read(uiStateProvider).sidebarWidth.clamp(160.0, 420.0),
    );
  }

  @override
  void dispose() {
    _widthNotifier.dispose();
    super.dispose();
  }

  Library? _activeLibrary(List<Library> libs, NavState nav) {
    if (libs.isEmpty) return null;
    if (nav.location != null) {
      final hit = libs.where((l) => l.key == nav.location!.libKey).firstOrNull;
      if (hit != null) return hit;
    }
    final lastKey = ref.read(readingUiStateProvider).lastLibraryId;
    if (lastKey != null) {
      final hit = libs.where((l) => l.key == lastKey).firstOrNull;
      if (hit != null) return hit;
    }
    return libs.first;
  }

  void _autoExpandToPage(List<TocNode> toc, String page, String prefix) {
    bool walk(List<TocNode> nodes, String pfx) {
      for (var i = 0; i < nodes.length; i++) {
        final n = nodes[i];
        final key = '$pfx/$i:${n.title}';
        if (n.page == page) return true;
        if (n.children.isNotEmpty && walk(n.children, key)) {
          _expanded.add(key);
          return true;
        }
      }
      return false;
    }

    walk(toc, prefix);
  }

  void _selectTab(LearningTab tab) {
    final lnav = ref.read(learningNavProvider);
    final alreadyInKnowledge = !lnav.settingsOpen && !lnav.reviewActive && lnav.tab == LearningTab.knowledge;
    if (tab == LearningTab.knowledge && !alreadyInKnowledge) {
      setState(() => _knowledgeDrawerExpanded = true);
    }
    ref.read(learningNavProvider.notifier).selectTab(tab);
  }

  void _toggleKnowledgeDrawer(bool inKnowledge) {
    if (!inKnowledge) {
      setState(() => _knowledgeDrawerExpanded = true);
      _selectTab(LearningTab.knowledge);
      return;
    }
    setState(() => _knowledgeDrawerExpanded = !_knowledgeDrawerExpanded);
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final libState = ref.watch(libraryProvider);
    final nav = ref.watch(navigationProvider);
    final lnav = ref.watch(learningNavProvider);
    final syncStatus = ref.watch(syncStatusProvider);
    final hasUpdate = ref.watch(updateControllerProvider.select((s) => s.hasUpdate));
    final theme = FluentTheme.of(context);
    final res = theme.resources;
    final borderColor = res.surfaceStrokeColorDefault;
    final bgColor = res.solidBackgroundFillColorBase;

    final inKnowledge = !lnav.settingsOpen && !lnav.reviewActive && lnav.tab == LearningTab.knowledge;
    if (inKnowledge && !_wasInKnowledge) {
      // 通过快捷键、命令面板或外部链接切入知识库时自动展开目录面板
      _knowledgeDrawerExpanded = true;
    }
    _wasInKnowledge = inKnowledge;

    final activeNavKey = lnav.settingsOpen ? 'settings' : 'tab:${lnav.tab.name}';

    if (!settings.sidebarVisible) {
      if (settings.sidebarCollapsedMode == 'iconBar') {
        return _buildIconRail(theme, borderColor, bgColor, lnav, activeNavKey, hasUpdate);
      }
      return const SizedBox.shrink(key: ValueKey('desktop-nav-rail'));
    }

    final activeLib = _activeLibrary(libState.libraries, nav);
    final activeVer = activeLib == null
        ? null
        : (nav.location != null && nav.location!.libKey == activeLib.key
            ? (activeLib.version(nav.location!.versionId) ?? activeLib.defaultVersion)
            : activeLib.defaultVersion);

    final activePage = nav.view == AppView.reader ? nav.location?.page : null;
    if (activeLib != null && activeVer != null && activePage != null) {
      final expandKey = '${activeLib.key}|${activeVer.id}|$activePage';
      if (_lastAutoExpandedPage != expandKey) {
        _lastAutoExpandedPage = expandKey;
        _autoExpandToPage(activeVer.toc, activePage, '${activeLib.key}|${activeVer.id}');
      }
    }

    final showKnowledgeDrawer = inKnowledge && _knowledgeDrawerExpanded;
    final available = MediaQuery.sizeOf(context).width;
    final maxSidebarWidth = (available * (available < 800 ? 0.28 : 0.36)).clamp(180.0, 420.0);

    final railBody = ColoredBox(
      color: bgColor,
      child: FluentNavTrack<String>(
        selectedKey: activeNavKey,
        axis: Axis.vertical,
        indicatorLength: 16,
        edgeInset: 0,
        child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Top bar: hamburger + unified app label
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 8, 10, 6),
                  child: Row(
                    children: [
                      Tooltip(
                        message: '收起侧边栏 (Ctrl+B)',
                        child: IconButton(
                          icon: const Icon(FluentIcons.global_nav_button, size: 15),
                          onPressed: () => ref.read(settingsProvider.notifier).toggle('sidebar.visible'),
                        ),
                      ),
                      const SizedBox(width: 6),
                      const Expanded(
                        child: Text(
                          'Flstudy',
                          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),

                // 固定且连续的五栏一级导航（永不被目录区遮挡或挤压跳动）
                for (final tab in LearningTab.values)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                    child: _NavRow(
                      navKey: 'tab:${tab.name}',
                      icon: tab.icon,
                      label: tab.label,
                      selected: !lnav.settingsOpen && lnav.tab == tab,
                      trailing: tab == LearningTab.knowledge
                          ? Tooltip(
                              message: showKnowledgeDrawer ? '收起文档目录' : '展开文档目录',
                              child: IconButton(
                                style: const ButtonStyle(
                                  padding: WidgetStatePropertyAll(EdgeInsets.all(4)),
                                ),
                                icon: Icon(
                                  showKnowledgeDrawer ? FluentIcons.chevron_down : FluentIcons.chevron_right,
                                  size: 10,
                                  color: theme.resources.textFillColorSecondary,
                                ),
                                onPressed: () => _toggleKnowledgeDrawer(inKnowledge),
                              ),
                            )
                          : null,
                      onTap: () => _selectTab(tab),
                    ),
                  ),

                // 独立可折叠的知识库目录区：位于全部一级导航下方，展开时独占剩余高度、内部滚动
                if (showKnowledgeDrawer) ...[
                  const Padding(
                    padding: EdgeInsets.fromLTRB(10, 6, 10, 4),
                    child: Divider(style: DividerThemeData(horizontalMargin: EdgeInsets.zero)),
                  ),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(8, 0, 6, 4),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          // 文档库与版本选择器
                          Padding(
                            padding: const EdgeInsets.fromLTRB(2, 2, 2, 4),
                            child: Row(
                              children: [
                                Expanded(
                                  child: libState.libraries.isEmpty
                                      ? Padding(
                                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                                          child: Text(
                                            '无文档库',
                                            style: TextStyle(fontSize: 12.5, color: theme.resources.textFillColorSecondary),
                                          ),
                                        )
                                      : ComboBox<String>(
                                          isExpanded: true,
                                          value: activeLib?.key,
                                          items: [
                                            for (final l in libState.libraries)
                                              ComboBoxItem<String>(
                                                value: l.key,
                                                child: Text(l.name, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12.5)),
                                              ),
                                          ],
                                          onChanged: (key) {
                                            if (key == null) return;
                                            final lib = libState.byKey(key);
                                            if (lib != null) ref.read(navigationProvider.notifier).openLibrary(lib);
                                          },
                                        ),
                                ),
                                if (activeLib != null && activeLib.versions.length > 1 && activeVer != null) ...[
                                  const SizedBox(width: 4),
                                  SizedBox(
                                    width: 74,
                                    child: ComboBox<String>(
                                      isExpanded: true,
                                      value: activeVer.id,
                                      items: [
                                        for (final v in activeLib.versions)
                                          ComboBoxItem<String>(
                                            value: v.id,
                                            child: Text(v.label, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11.5)),
                                          ),
                                      ],
                                      onChanged: (vid) {
                                        if (vid == null) return;
                                        if (nav.location != null && nav.location!.libKey == activeLib.key) {
                                          ref.read(navigationProvider.notifier).switchVersion(vid);
                                        } else {
                                          ref.read(navigationProvider.notifier).openLibrary(activeLib, versionId: vid);
                                        }
                                      },
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          _SubNavRow(
                            icon: FluentIcons.library,
                            label: '资料库总览',
                            selected: nav.view == AppView.home,
                            onTap: () => ref.read(navigationProvider.notifier).goHome(),
                          ),
                          const Padding(
                            padding: EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                            child: Divider(style: DividerThemeData(horizontalMargin: EdgeInsets.zero)),
                          ),
                          Expanded(
                            child: activeLib == null || activeVer == null
                                ? Center(
                                    child: Text(
                                      '暂无目录',
                                      style: TextStyle(fontSize: 12, color: theme.resources.textFillColorSecondary),
                                    ),
                                  )
                                : ListView(
                                    padding: const EdgeInsets.fromLTRB(0, 0, 2, 8),
                                    children: _buildTocNodes(
                                      activeVer.toc,
                                      activeLib,
                                      activeVer,
                                      activePage,
                                      '${activeLib.key}|${activeVer.id}',
                                      0,
                                    ),
                                  ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ] else
                  const Spacer(),

                const Divider(style: DividerThemeData(horizontalMargin: EdgeInsets.zero)),

                if (syncStatus.isBound)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 6, 12, 0),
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
                            style: TextStyle(fontSize: 11.5, color: theme.resources.textFillColorSecondary),
                          ),
                        ),
                      ],
                    ),
                  ),

                // Fixed bottom Settings item (single unified entry)
                Padding(
                  padding: const EdgeInsets.all(6),
                  child: _NavRow(
                    key: const ValueKey('desktop-rail-settings-btn'),
                    navKey: 'settings',
                    icon: FluentIcons.settings,
                    label: '设置',
                    selected: lnav.settingsOpen,
                    trailing: hasUpdate
                        ? Tooltip(
                            message: '发现新版本，前往「设置 → 关于」查看',
                            child: Container(
                              key: const ValueKey('sidebar-update-dot'),
                              width: 8,
                              height: 8,
                              margin: const EdgeInsets.only(right: 4),
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: theme.accentColor.defaultBrushFor(theme.brightness),
                              ),
                            ),
                          )
                        : null,
                    onTap: () => ref.read(learningNavProvider.notifier).openSettings(),
                  ),
                ),
              ],
            ),
          ),
        );

    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ValueListenableBuilder<double>(
          valueListenable: _widthNotifier,
          child: railBody,
          builder: (context, width, child) => SizedBox(
            key: const ValueKey('desktop-nav-rail'),
            width: width.clamp(160.0, maxSidebarWidth),
            child: child,
          ),
        ),
        // 全高可拖拽分隔条（双击恢复默认宽度）
        ResizableDivider(
          key: const ValueKey('sidebar-resize-divider'),
          tooltip: '拖拽调整侧边栏宽度（双击复原）',
          onDragUpdate: (dx) {
            final cur = _widthNotifier.value.clamp(160.0, maxSidebarWidth);
            final next = (cur + dx).clamp(160.0, maxSidebarWidth);
            if (next != _widthNotifier.value) {
              _widthNotifier.value = next;
            }
          },
          onDragEnd: () {
            final persisted = _widthNotifier.value.clamp(160.0, maxSidebarWidth);
            _widthNotifier.value = persisted;
            ref.read(uiStateProvider).sidebarWidth = persisted;
          },
          onDoubleTap: () {
            final next = 280.0.clamp(160.0, maxSidebarWidth);
            _widthNotifier.value = next;
            ref.read(uiStateProvider).sidebarWidth = next;
          },
        ),
      ],
    );
  }

  Widget _buildIconRail(
    FluentThemeData theme,
    Color borderColor,
    Color bgColor,
    LearningNavState lnav,
    String activeNavKey,
    bool hasUpdate,
  ) {
    return Container(
      key: const ValueKey('desktop-nav-rail'),
      width: 48,
      decoration: BoxDecoration(
        color: bgColor,
        border: Border(right: BorderSide(color: borderColor)),
      ),
      child: FluentNavTrack<String>(
        selectedKey: activeNavKey,
        axis: Axis.vertical,
        indicatorLength: 16,
        edgeInset: 0,
        child: Column(
          children: [
            const SizedBox(height: 8),
            Tooltip(
              message: '展开侧边栏 (Ctrl+B)',
              child: IconButton(
                icon: const Icon(FluentIcons.global_nav_button, size: 16),
                onPressed: () => ref.read(settingsProvider.notifier).set('sidebar.visible', true),
              ),
            ),
            const SizedBox(height: 6),
            for (final tab in LearningTab.values)
              _RailIcon(
                navKey: 'tab:${tab.name}',
                icon: tab.icon,
                tooltip: tab.label,
                selected: !lnav.settingsOpen && lnav.tab == tab,
                onTap: () {
                  if (tab == LearningTab.knowledge && !lnav.settingsOpen && lnav.tab == LearningTab.knowledge) {
                    ref.read(settingsProvider.notifier).set('sidebar.visible', true);
                  } else {
                    _selectTab(tab);
                  }
                },
              ),
            const Spacer(),
            _RailIcon(
              key: const ValueKey('desktop-rail-settings-btn'),
              navKey: 'settings',
              icon: FluentIcons.settings,
              tooltip: hasUpdate ? '设置（有新版本可用）' : '设置',
              selected: lnav.settingsOpen,
              showBadge: hasUpdate,
              onTap: () => ref.read(learningNavProvider.notifier).openSettings(),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildTocNodes(
    List<TocNode> nodes,
    Library lib,
    LibraryVersion ver,
    String? activePage,
    String prefix,
    int depth,
  ) {
    final out = <Widget>[];
    for (var i = 0; i < nodes.length; i++) {
      final n = nodes[i];
      final key = '$prefix/$i:${n.title}';
      final hasKids = n.children.isNotEmpty;
      final isExpanded = _expanded.contains(key);
      final isSelected = n.page != null && n.page == activePage;

      out.add(_TocRow(
        title: n.title,
        depth: depth,
        hasChildren: hasKids,
        expanded: isExpanded,
        selected: isSelected,
        onToggle: hasKids
            ? () => setState(() {
                  if (!_expanded.remove(key)) _expanded.add(key);
                })
            : null,
        onTap: () {
          if (n.page != null) {
            ref.read(navigationProvider.notifier).open(
                  DocLocation(libKey: lib.key, versionId: ver.id, page: n.page!),
                );
            if (hasKids && !isExpanded) {
              setState(() => _expanded.add(key));
            }
          } else if (hasKids) {
            setState(() {
              if (!_expanded.remove(key)) _expanded.add(key);
            });
          }
        },
      ));
      if (hasKids && isExpanded) {
        out.addAll(_buildTocNodes(n.children, lib, ver, activePage, key, depth + 1));
      }
    }
    return out;
  }
}

class _NavRow extends StatelessWidget {
  const _NavRow({
    super.key,
    required this.navKey,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.trailing,
  });

  final String navKey;
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final res = theme.resources;
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    return FluentNavItemSurface<String>(
      navKey: navKey,
      selected: selected,
      onTap: onTap,
      builder: (context, states, _) {
        return ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 34),
          child: Padding(
            padding: const EdgeInsets.only(left: 11, right: 6, top: 6, bottom: 6),
            child: Row(
              children: [
                Icon(
                  icon,
                  size: 15,
                  color: selected ? accent : res.textFillColorPrimary,
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                      color: res.textFillColorPrimary,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (trailing != null) ...[
                  const SizedBox(width: 4),
                  trailing!,
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 知识库二级目录内的轻量导航项（例如「资料库总览」），与一级滑动蓝条区分层级。
class _SubNavRow extends StatelessWidget {
  const _SubNavRow({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final res = theme.resources;
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    return HoverButton(
      onPressed: onTap,
      cursor: SystemMouseCursors.click,
      builder: (context, states) {
        final bg = states.isPressed
            ? res.subtleFillColorTertiary
            : (selected || states.isHovered)
                ? res.subtleFillColorSecondary
                : Colors.transparent;
        return FocusBorder(
          focused: states.isFocused,
          renderOutside: false,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 100),
            constraints: const BoxConstraints(minHeight: 32),
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(4),
            ),
            child: Row(
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  width: 3,
                  height: selected ? 14 : 0,
                  decoration: BoxDecoration(
                    color: selected ? accent : Colors.transparent,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(width: 7),
                Icon(icon, size: 14, color: selected ? accent : res.textFillColorSecondary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                      color: selected ? accent : res.textFillColorPrimary,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _TocRow extends StatelessWidget {
  const _TocRow({
    required this.title,
    required this.depth,
    required this.hasChildren,
    required this.expanded,
    required this.selected,
    this.onToggle,
    required this.onTap,
  });

  final String title;
  final int depth;
  final bool hasChildren;
  final bool expanded;
  final bool selected;
  final VoidCallback? onToggle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final res = theme.resources;
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: HoverButton(
        onPressed: onTap,
        cursor: SystemMouseCursors.click,
        builder: (context, states) {
          final bg = states.isPressed
              ? res.subtleFillColorTertiary
              : (selected || states.isHovered)
                  ? res.subtleFillColorSecondary
                  : Colors.transparent;
          return FocusBorder(
            focused: states.isFocused,
            child: Container(
              constraints: const BoxConstraints(minHeight: 32),
              padding: EdgeInsets.only(left: 6.0 + depth * 14.0, right: 6, top: 4, bottom: 4),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(4),
              ),
              child: Row(
                children: [
                  Container(
                    width: 3,
                    height: 14,
                    decoration: BoxDecoration(
                      color: selected ? accent : Colors.transparent,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  const SizedBox(width: 4),
                  if (hasChildren)
                    IconButton(
                      style: const ButtonStyle(
                        padding: WidgetStatePropertyAll(EdgeInsets.all(4)),
                      ),
                      icon: Icon(
                        expanded ? FluentIcons.chevron_down : FluentIcons.chevron_right,
                        size: 10,
                        color: res.textFillColorSecondary,
                      ),
                      onPressed: onToggle,
                    )
                  else
                    const SizedBox(width: 20),
                  const SizedBox(width: 2),
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: selected
                            ? FontWeight.w600
                            : (hasChildren && depth == 0 ? FontWeight.w600 : FontWeight.normal),
                        color: selected ? accent : null,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class _RailIcon extends StatelessWidget {
  const _RailIcon({
    super.key,
    required this.navKey,
    required this.icon,
    required this.tooltip,
    required this.selected,
    required this.onTap,
    this.showBadge = false,
  });

  final String navKey;
  final IconData icon;
  final String tooltip;
  final bool selected;
  final VoidCallback onTap;
  final bool showBadge;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final res = theme.resources;
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      child: FluentNavItemSurface<String>(
        navKey: navKey,
        selected: selected,
        tooltip: tooltip,
        onTap: onTap,
        builder: (context, states, _) => SizedBox(
          width: 38,
          height: 36,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Icon(
                icon,
                size: 16,
                color: selected ? accent : res.textFillColorPrimary,
              ),
              if (showBadge)
                Positioned(
                  right: 7,
                  top: 7,
                  child: Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: accent,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
