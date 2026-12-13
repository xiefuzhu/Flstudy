import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../../app/learning_navigation.dart';
import '../../../app/providers.dart';
import '../../../core/log.dart';
import '../../library/library_activity.dart';
import '../../library/library_controller.dart';
import '../../library/models.dart';
import '../../settings/settings_controller.dart';
import '../markdown/md_model.dart';
import '../markdown/md_parser.dart';

enum AppView { home, reader, settings }

class PageData {
  PageData({
    required this.lib,
    required this.version,
    required this.page,
    required this.doc,
    required this.filePath,
    required this.lang,
    required this.originalMissing,
    this.meta,
  });

  final Library lib;
  final LibraryVersion version;
  final String page;
  final MdDocument doc;
  final String filePath;

  /// 'zh' or 'original'.
  final String lang;

  /// Original requested but not available; showing Chinese.
  final bool originalMissing;
  final PageMeta? meta;

  String get title =>
      (doc.frontMatter['title']?.toString()) ?? meta?.title ?? version.titleOf(page) ?? p.basenameWithoutExtension(page);

  String? get sourceUrl => doc.frontMatter['source_url']?.toString() ?? meta?.sourceUrl;
  String? get fetchedAt => doc.frontMatter['fetched_at']?.toString() ?? meta?.fetchedAt;
}

/// Where the reader should scroll after a page is shown.
class ScrollRequest {
  ScrollRequest({this.anchor, this.line, this.ratio, this.blockIndex, this.highlight});

  final String? anchor;
  final int? line;
  final double? ratio;
  final int? blockIndex;
  final String? highlight;
  final int token = _next++;
  static int _next = 0;
}

class NavState {
  const NavState({
    this.view = AppView.home,
    this.location,
    this.page,
    this.loading = false,
    this.error,
    this.scroll,
    this.canBack = false,
    this.canForward = false,
    this.settingsSection,
  });

  final AppView view;
  final DocLocation? location;
  final PageData? page;
  final bool loading;
  final String? error;
  final ScrollRequest? scroll;
  final bool canBack;
  final bool canForward;
  final String? settingsSection;

  NavState copyWith({
    AppView? view,
    DocLocation? location,
    PageData? page,
    bool? loading,
    String? error,
    ScrollRequest? scroll,
    bool? canBack,
    bool? canForward,
    String? settingsSection,
    bool clearError = false,
  }) =>
      NavState(
        view: view ?? this.view,
        location: location ?? this.location,
        page: page ?? this.page,
        loading: loading ?? this.loading,
        error: clearError ? null : (error ?? this.error),
        scroll: scroll ?? this.scroll,
        canBack: canBack ?? this.canBack,
        canForward: canForward ?? this.canForward,
        settingsSection: settingsSection ?? this.settingsSection,
      );
}

class _Entry {
  _Entry(this.view, [this.loc]);
  final AppView view;
  final DocLocation? loc;
  ({String? anchor, double ratio})? position;
}

final navigationProvider = NotifierProvider<NavigationController, NavState>(NavigationController.new);

/// Current location, history stacks and reading-position persistence.
class NavigationController extends Notifier<NavState> {
  final List<_Entry> _back = [];
  final List<_Entry> _forward = [];
  _Entry _current = _Entry(AppView.home);

  /// Latest reading position reported by the reader.
  String? _posAnchor;
  double _posRatio = 0;
  int? _posBlock;
  Timer? _saveTimer;
  int? _pendingPositionAt;
  int _loadGeneration = 0;

  @override
  NavState build() {
    ref.listen(settingsProvider.select((s) => s.language), (a, b) {
      if (a != b) reloadCurrent(keepPosition: true);
    });
    ref.listen(libraryProvider.select((s) => s.generation), (a, b) => _onLibrariesChanged());
    ref.onDispose(() => _saveTimer?.cancel());
    return const NavState();
  }

  // ---------------------------------------------------------------- views

  void goHome({bool push = true}) => _goView(AppView.home, push: push);

  void openSettings({String? section}) => ref.read(learningNavProvider.notifier).openSettings(section: section);

  // 设置是工作台覆盖层，保留阅读历史和当前位置，切栏时不把它写进前进栈。
  void showSettings({String? section}) {
    if (state.view != AppView.settings) _captureCurrentPosition();
    _loadGeneration++;
    state = NavState(view: AppView.settings, settingsSection: section, canBack: true);
  }

  void dismissSettings() {
    if (state.view == AppView.settings) unawaited(_restoreEntry(_current));
  }

  void _goView(AppView view, {required bool push}) {
    if (_current.view == view && view != AppView.reader) return;
    _captureCurrentPosition();
    _loadGeneration++;
    if (push) {
      _back.add(_current);
      _forward.clear();
    }
    _current = _Entry(view);
    state = NavState(
      view: view,
      location: state.location,
      page: state.page,
      canBack: _back.isNotEmpty,
      canForward: _forward.isNotEmpty,
    );
  }

  // ---------------------------------------------------------------- pages

  Future<void> open(DocLocation loc, {bool push = true}) async {
    ref.read(learningNavProvider.notifier).selectTab(LearningTab.knowledge);
    final same = !_isLoading && state.view == AppView.reader &&
        state.location?.samePage(loc) == true;
    if (same && loc.anchor == null && loc.line == null) return;
    _captureCurrentPosition();
    if (push) {
      _back.add(_current);
      _forward.clear();
    }
    _current = _Entry(AppView.reader, loc);
    if (same && state.page != null) {
      // In-page navigation: just scroll.
      state = state.copyWith(
        view: AppView.reader,
        location: loc,
        scroll: ScrollRequest(anchor: loc.anchor, line: loc.line, highlight: loc.highlight),
        canBack: _back.isNotEmpty,
        canForward: _forward.isNotEmpty,
      );
      return;
    }
    await _load(loc);
  }

  /// Opens the first page of a library (default version unless given).
  Future<void> openLibrary(Library lib, {String? versionId}) async {
    final v = (versionId != null ? lib.version(versionId) : null) ?? lib.defaultVersion;
    final first = v.firstPage;
    if (first == null) return;
    ref.read(readingUiStateProvider).lastLibraryId = lib.key;
    await open(DocLocation(libKey: lib.key, versionId: v.id, page: first));
  }

  /// Switches version keeping the same page path if it exists (FR-LIB-03).
  Future<void> switchVersion(String versionId) async {
    final loc = state.location;
    if (loc == null) return;
    final lib = ref.read(libraryProvider).byKey(loc.libKey);
    final v = lib?.version(versionId);
    if (lib == null || v == null) return;
    final samePath = File(v.absPath(loc.page)).existsSync() && p.isWithin(v.absDir, v.absPath(loc.page));
    final page = samePath ? loc.page : v.firstPage;
    if (page == null) return;
    await open(DocLocation(libKey: loc.libKey, versionId: versionId, page: page));
  }

  Future<void> back() async {
    if (state.view == AppView.settings) {
      ref.read(learningNavProvider.notifier).closeSettings();
      return;
    }
    if (_back.isEmpty) return;
    _captureCurrentPosition();
    _forward.add(_current);
    _current = _back.removeLast();
    await _restoreEntry(_current);
  }

  Future<void> forward() async {
    if (state.view == AppView.settings || _forward.isEmpty) return;
    _captureCurrentPosition();
    _back.add(_current);
    _current = _forward.removeLast();
    await _restoreEntry(_current);
  }

  bool get _isLoading => state.loading || state.error != null;

  Future<void> _restoreEntry(_Entry e) async {
    if (e.view != AppView.reader || e.loc == null) {
      _loadGeneration++;
      state = NavState(
        view: e.view,
        location: state.location,
        page: state.page,
        canBack: _back.isNotEmpty,
        canForward: _forward.isNotEmpty,
      );
      return;
    }
    final loc = e.loc!;
    final saved = e.position;
    final page = state.page;
    if (!_isLoading && state.view == AppView.reader && page != null && state.location?.samePage(loc) == true) {
      final scroll = saved == null
          ? ScrollRequest(anchor: loc.anchor, line: loc.line)
          : _sectionScroll(page.doc, saved.anchor, saved.ratio);
      state = state.copyWith(
        view: AppView.reader,
        location: loc,
        scroll: scroll,
        canBack: _back.isNotEmpty,
        canForward: _forward.isNotEmpty,
      );
      return;
    }
    if (!ref.read(settingsProvider).rememberPosition && saved != null) {
      await _load(
        DocLocation(libKey: loc.libKey, versionId: loc.versionId, page: loc.page, anchor: saved.anchor),
        keepRatio: saved.ratio,
      );
      return;
    }
    final target = saved == null ? loc : loc.copyWith(clearExtras: true);
    await _load(target);
  }

  Future<void> reloadCurrent({bool keepPosition = true}) async {
    final loc = state.location;
    if (loc == null || state.page == null || state.view != AppView.reader || _isLoading) return;
    _flushPosition();
    final scroll = state.scroll;
    final anchor = _posBlock == null ? scroll?.anchor : _posAnchor;
    final ratio = _posBlock == null ? scroll?.ratio ?? 0.0 : _posRatio;
    final anchored = keepPosition
        ? DocLocation(libKey: loc.libKey, versionId: loc.versionId, page: loc.page, anchor: anchor)
        : loc;
    await _load(anchored, keepRatio: keepPosition ? ratio : null);
  }

  void _onLibrariesChanged() {
    final libs = ref.read(libraryProvider);
    final page = state.page;
    if (page == null) return;
    final changed = libs.lastChangedDirs;
    if (changed.isEmpty || changed.any((d) => p.isWithin(d, page.filePath) || p.equals(d, page.lib.dir))) {
      reloadCurrent(keepPosition: true);
    }
  }

  static Future<MdDocument> _parseMarkdownInIsolate(String text) => Isolate.run(() => MdParser.parse(text));

  Future<void> _load(DocLocation loc, {double? keepRatio}) async {
    final generation = ++_loadGeneration;
    state = NavState(
      view: AppView.reader,
      location: loc,
      loading: true,
      canBack: _back.isNotEmpty,
      canForward: _forward.isNotEmpty,
    );
    final libs = ref.read(libraryProvider);
    final lib = libs.byKey(loc.libKey);
    final version = lib?.version(loc.versionId);
    if (lib == null || version == null) {
      state = state.copyWith(view: AppView.reader, location: loc, loading: false, error: '找不到文档库或版本：${loc.libKey}/${loc.versionId}');
      return;
    }
    final settings = ref.read(settingsProvider);
    final zhPath = version.absPath(loc.page);
    if (!p.isWithin(version.absDir, zhPath)) {
      state = state.copyWith(loading: false, error: '页面路径越出文档库目录');
      return;
    }
    var filePath = zhPath;
    var lang = 'zh';
    var originalMissing = false;
    final meta = version.pages[loc.page];
    if (settings.language == 'original') {
      final origName = meta?.original ??
          (loc.page.toLowerCase().endsWith('.md') ? '${p.basenameWithoutExtension(loc.page)}.en.md' : null);
      final orig = origName == null ? null : p.normalize(p.join(p.dirname(zhPath), origName));
      if (orig != null && p.isWithin(version.absDir, orig) && File(orig).existsSync()) {
        filePath = orig;
        lang = 'original';
      } else {
        originalMissing = true;
      }
    }
    try {
      final file = File(filePath);
      if (!file.existsSync()) {
        state = state.copyWith(loading: false, error: '页面文件不存在：${loc.page}');
        return;
      }
      final text = await file.readAsString();
      final doc = text.length > 60000 ? await _parseMarkdownInIsolate(text) : MdParser.parse(text);
      if (!ref.mounted || generation != _loadGeneration) return;
      final data = PageData(
        lib: lib,
        version: version,
        page: loc.page,
        doc: doc,
        filePath: filePath,
        lang: lang,
        originalMissing: originalMissing,
        meta: meta,
      );
      ScrollRequest scroll;
      if (loc.anchor != null || loc.line != null) {
        scroll = ScrollRequest(anchor: loc.anchor, line: loc.line, highlight: loc.highlight, ratio: keepRatio);
      } else if (keepRatio != null) {
        scroll = _sectionScroll(doc, null, keepRatio);
      } else if (settings.rememberPosition) {
        final db = ref.read(databaseProvider);
        final document = ref.read(libraryDocumentResolverProvider)?.identify(loc);
        final stable = document == null ? null : LibraryActivity(db).readingPosition(document);
        final local = stable == null ? db.readingPosition(lib.key, version.id, loc.page) : null;
        scroll = _sectionScroll(doc, stable?.anchor ?? local?.anchor, stable?.ratio ?? local?.ratio ?? 0);
      } else {
        scroll = ScrollRequest(blockIndex: 0);
      }
      _posAnchor = null;
      _posRatio = 0;
      _posBlock = null;
      _pendingPositionAt = null;
      _resumeBlock = loc.line != null
          ? doc.blockForLine(loc.line!)
          : scroll.blockIndex ?? _sectionBlock(doc, scroll.anchor, scroll.ratio ?? 0);
      ref.read(readingUiStateProvider).lastLocation = loc.toJson();
      state = NavState(
        view: AppView.reader,
        location: loc,
        page: data,
        scroll: scroll,
        canBack: _back.isNotEmpty,
        canForward: _forward.isNotEmpty,
      );
    } catch (e, st) {
      Log.error('open page failed', e, st);
      if (ref.mounted && generation == _loadGeneration) {
        state = state.copyWith(loading: false, error: '打开页面失败：$e');
      }
    }
  }

  // ---------------------------------------------------------------- position

  int? _resumeBlock;

  ScrollRequest _sectionScroll(MdDocument doc, String? anchor, double ratio) {
    if (anchor != null && doc.blockForAnchor(anchor) != null) {
      return ScrollRequest(anchor: anchor, ratio: ratio);
    }
    return ScrollRequest(blockIndex: _sectionBlock(doc, null, ratio));
  }

  int _sectionBlock(MdDocument doc, String? anchor, double ratio) {
    final start = anchor == null ? 0 : doc.blockForAnchor(anchor) ?? 0;
    final end = doc.outline.where((heading) => heading.blockIndex > start)
        .firstOrNull?.blockIndex ?? doc.blocks.length;
    return (start + ((end - start) * ratio).round())
        .clamp(0, doc.blocks.isEmpty ? 0 : doc.blocks.length - 1);
  }

  /// Called by the reader as the user scrolls.
  /// [anchor] is the nearest heading above the viewport top, [ratio] the
  /// offset of the top block relative to the section, [blockIndex] the top block.
  void reportPosition({String? anchor, required double ratio, required int blockIndex}) {
    if (state.view != AppView.reader || _isLoading || state.page == null) return;
    _posAnchor = anchor;
    _posRatio = ratio;
    _posBlock = blockIndex;
    _saveTimer?.cancel();
    if (!ref.read(settingsProvider).rememberPosition || blockIndex == _resumeBlock) {
      _pendingPositionAt = null;
      return;
    }
    _pendingPositionAt = DateTime.now().millisecondsSinceEpoch;
    _saveTimer = Timer(const Duration(milliseconds: 600), _flushPosition);
  }

  void _flushPosition() {
    _saveTimer?.cancel();
    final timestamp = _pendingPositionAt;
    _pendingPositionAt = null;
    final location = state.location;
    if (timestamp == null || location == null || !ref.read(settingsProvider).rememberPosition) return;
    try {
      final document = ref.read(libraryDocumentResolverProvider)?.identify(location);
      LibraryActivity(ref.read(databaseProvider)).saveReadingPosition(
        location: location,
        document: document,
        anchor: _posAnchor,
        ratio: _posRatio,
        updatedAt: timestamp,
      );
      if (document != null) ref.read(syncControllerProvider).onLibraryChanged(kind: 'activity');
      _resumeBlock = _posBlock;
    } catch (e) {
      Log.warn('save position failed: $e');
    }
  }

  void _captureCurrentPosition() {
    if (_current.view != AppView.reader || _isLoading || _posBlock == null) return;
    final l = _current.loc;
    if (l == null || state.location?.samePage(l) != true) return;
    _current.position = (anchor: _posAnchor, ratio: _posRatio);
    _flushPosition();
  }

  /// Current reading anchor (for "AI: 就当前页提问" etc.).
  String? get currentAnchor => _posAnchor;
  int? get currentBlock => _posBlock;
}
