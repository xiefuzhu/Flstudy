import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../features/flashcards/review_controller.dart';
import '../features/learning/plan_import.dart';
import '../features/reader/find/find_controller.dart';
import '../features/library/library_sync_store.dart';
import '../features/sync/account_scope.dart';

import '../features/library/library_controller.dart';
import '../features/library/models.dart';
import '../features/reader/navigation/navigation_controller.dart';
import 'providers.dart';

/// 学习工作台五栏一级导航。
enum LearningTab {
  today('今日', FluentIcons.home),
  flashcards('闪卡', FluentIcons.stacked_line_chart),
  knowledge('知识库', FluentIcons.reading_mode),
  route('路线', FluentIcons.timeline_progress),
  growth('成长', FluentIcons.bar_chart_vertical);

  const LearningTab(this.label, this.icon);
  final String label;
  final IconData icon;
}

class LearningNavState {
  const LearningNavState({
    this.tab = LearningTab.today,
    this.settingsOpen = false,
    this.reviewActive = false,
    this.reviewDeckId,
    this.reviewIncludeDeckNew = false,
  });

  final LearningTab tab;
  bool get knowledgeVisible => tab == LearningTab.knowledge && !settingsOpen && !reviewActive;
  bool get canBack => settingsOpen || reviewActive || tab != LearningTab.today;

  /// 是否正在查看工作台级设置页。
  final bool settingsOpen;

  /// 是否处于闪卡全屏复习页。
  final bool reviewActive;
  final String? reviewDeckId;
  final bool reviewIncludeDeckNew;

  LearningNavState copyWith({
    LearningTab? tab,
    bool? settingsOpen,
    bool? reviewActive,
    String? reviewDeckId,
    bool clearReviewDeckId = false,
    bool? reviewIncludeDeckNew,
  }) =>
      LearningNavState(
        tab: tab ?? this.tab,
        settingsOpen: settingsOpen ?? this.settingsOpen,
        reviewActive: reviewActive ?? this.reviewActive,
        reviewDeckId: clearReviewDeckId ? null : (reviewDeckId ?? this.reviewDeckId),
        reviewIncludeDeckNew: reviewIncludeDeckNew ?? this.reviewIncludeDeckNew,
      );
}

final learningNavProvider = NotifierProvider<LearningNavNotifier, LearningNavState>(LearningNavNotifier.new);

class LearningNavNotifier extends Notifier<LearningNavState> {
  @override
  LearningNavState build() => const LearningNavState();

  LearningTab _reviewSource = LearningTab.flashcards;

  void _closeFind() {
    final find = ref.read(findProvider);
    if (find.open || find.active) ref.read(findProvider.notifier).close();
  }

  void selectTab(LearningTab tab) {
    if (state.settingsOpen) closeSettings();
    if (state.reviewActive) closeReview();
    if (tab != LearningTab.knowledge) _closeFind();
    if (state.tab != tab) state = LearningNavState(tab: tab);
  }

  void openSettings({String? section}) {
    if (state.reviewActive) closeReview();
    _closeFind();
    ref.read(navigationProvider.notifier).showSettings(section: section);
    state = state.copyWith(settingsOpen: true);
  }

  void closeSettings() {
    if (!state.settingsOpen) return;
    state = state.copyWith(settingsOpen: false);
    ref.read(navigationProvider.notifier).dismissSettings();
  }

  void openReview({String? deckId, bool includeDeckNew = false}) {
    if (state.reviewActive) return;
    if (state.settingsOpen) closeSettings();
    _closeFind();
    _reviewSource = state.tab;
    state = LearningNavState(
      tab: LearningTab.flashcards,
      reviewActive: true,
      reviewDeckId: deckId,
      reviewIncludeDeckNew: includeDeckNew,
    );
  }

  void closeReview() {
    if (!state.reviewActive) return;
    ref.read(reviewControllerProvider.notifier).endSession();
    state = LearningNavState(tab: _reviewSource);
  }

  void back() {
    if (ref.read(findProvider).open) {
      _closeFind();
    } else if (state.settingsOpen) {
      closeSettings();
    } else if (state.reviewActive) {
      closeReview();
    } else if (state.knowledgeVisible && ref.read(navigationProvider).view == AppView.reader) {
      final reader = ref.read(navigationProvider.notifier);
      if (ref.read(navigationProvider).canBack) {
        reader.back();
      } else {
        reader.goHome(push: false);
      }
    } else {
      selectTab(LearningTab.today);
    }
  }

  void forward() {
    if (state.knowledgeVisible) ref.read(navigationProvider.notifier).forward();
  }
}

/// 跳转到今日任务关联的知识库文档（格式：`库/版本/页面#章节` 或 `库/页面`）。
/// 若本地缺少对应文档库或页面，切回知识库页并提示导入资料包。
Future<bool> openLearningReference(WidgetRef ref, String reference, {PlanVersion? plan}) async {
  final shared = plan?.sharedReferences[reference];
  if (shared != null) {
    final libId = shared.libraryId;
    final fileId = shared.fileId;
    if (libId == null || fileId == null) {
      ref.read(noticeProvider.notifier).show('未随路线共享');
      return false;
    }
    final space = ref.read(accountSpaceProvider);
    final store = space == null ? null : LibrarySyncStore(directory: space.directory, accountId: space.accountId);
    final path = store?.documentPath(libId, fileId);
    if (path != null) {
      final target = p.normalize(path);
      for (final library in ref.read(libraryProvider).libraries) {
        for (final version in library.versions) {
          final root = p.normalize(version.absDir);
          if (!p.isWithin(root, target)) continue;
          final page = p.split(p.relative(target, from: root)).join('/');
          ref.read(learningNavProvider.notifier).selectTab(LearningTab.knowledge);
          await ref.read(navigationProvider.notifier).open(DocLocation(libKey: library.key, versionId: version.id, page: page, anchor: shared.anchor));
          return true;
        }
      }
    }
    ref.read(syncControllerProvider).onLibraryChanged();
    ref.read(noticeProvider.notifier).show('共享资料尚未下载，请同步后再打开');
    return false;
  }
  final raw = reference.trim();
  if (raw.isEmpty) {
    ref.read(learningNavProvider.notifier).selectTab(LearningTab.knowledge);
    return true;
  }

  String pathPart = raw;
  String? anchor;
  final hashIdx = raw.indexOf('#');
  if (hashIdx >= 0) {
    pathPart = raw.substring(0, hashIdx);
    anchor = raw.substring(hashIdx + 1).trim();
    if (anchor.isEmpty) anchor = null;
  }
  final segments = pathPart.split('/').where((s) => s.isNotEmpty).toList();
  final libs = ref.read(libraryProvider);

  ref.read(learningNavProvider.notifier).selectTab(LearningTab.knowledge);
  if (segments.isEmpty) return true;

  final libKey = segments.first;
  final lib = libs.byKey(libKey) ??
      libs.libraries.where((l) => l.name.toLowerCase() == libKey.toLowerCase()).firstOrNull;
  if (lib == null) {
    ref.read(navigationProvider.notifier).goHome();
    ref.read(noticeProvider.notifier).show(
          '本机尚未导入文档库「$libKey」，可在知识库导入 .fldoc.zip 资料包',
          title: '缺少关联资料',
        );
    return true;
  }

  LibraryVersion? ver;
  String? page;
  if (segments.length >= 3) {
    ver = lib.version(segments[1]);
    if (ver != null) {
      page = segments.sublist(2).join('/');
    }
  }
  ver ??= lib.defaultVersion;
  page ??= segments.length >= 2 ? segments.sublist(1).join('/') : null;

  if (page == null || page.isEmpty) {
    await ref.read(navigationProvider.notifier).openLibrary(lib);
    return true;
  }

  await ref.read(navigationProvider.notifier).open(
        DocLocation(libKey: lib.key, versionId: ver.id, page: page, anchor: anchor),
      );
  return true;
}
