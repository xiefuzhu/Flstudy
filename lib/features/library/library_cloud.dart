import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../settings/settings_controller.dart';
import '../sync/account_scope.dart';
import '../sync/sync_client.dart';
import 'library_activity_sync.dart';
import 'library_sync_coordinator.dart';
import 'library_sync_store.dart';
import 'scanner.dart';

typedef LibraryConflict = ({
  String libraryId,
  String name,
  String? localRoot,
  String? cloudRoot,
  String code,
});

class LibraryCloudState {
  const LibraryCloudState({
    this.roots = const [],
    this.hiddenDirectories = const [],
    this.conflicts = const [],
    this.items = const [],
    this.syncing = false,
    this.error,
    this.lastSuccess,
    this.progress = const {},
    this.paused = false,
    this.uploadSpeed = 0,
    this.downloadSpeed = 0,
    this.hasShareInvites = false,
  });

  final List<String> roots;
  final List<String> hiddenDirectories;
  final List<LibraryConflict> conflicts;
  final List<LibrarySyncItem> items;
  final bool syncing;
  final String? error;
  final DateTime? lastSuccess;
  final Map<String, LibraryTransferProgress> progress;
  final bool paused;
  final double uploadSpeed, downloadSpeed;
  final bool hasShareInvites;

  String get layoutKey => [...roots, '', ...hiddenDirectories].join('\u0000');
}

final libraryCloudProvider = NotifierProvider<LibraryCloud, LibraryCloudState>(
  LibraryCloud.new,
);

class LibraryCloud extends Notifier<LibraryCloudState> {
  static const _autoRetryDelays = [
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 30),
  ];

  LibrarySyncStore? _store;
  final _pending = <String, Future<void> Function()>{};
  final _busy = <String>{};
  final _errors = <String, String>{};
  final _dirs = <String>{};
  Timer? _retryTimer;
  int _retryAttempt = 0;
  bool _full = false;
  bool _paused = false;
  int _epoch = 0;
  Map<String, LibraryTransferProgress> _progress = {};
  double _uploadSpeed = 0, _downloadSpeed = 0;
  bool _invites = false;

  @override
  LibraryCloudState build() {
    _cancelAutoRetry();
    final space = ref.watch(accountSpaceProvider);
    _store = space == null || !space.isBound
        ? null
        : LibrarySyncStore(
            directory: space.directory,
            accountId: space.accountId,
          );
    ref.onDispose(() {
      _cancelAutoRetry();
      _epoch++;
      _pending.clear();
      _store?.cancelTransfers();
    });
    ref.listen(settingsProvider.select((s) => s.libraryRoots), (before, after) {
      if (before == null || !before.any((dir) => !after.contains(dir))) return;
      _cancelAutoRetry();
      _epoch++;
      _store?.cancelTransfers();
      _pending.clear();
      _dirs.clear();
      unawaited(_removeRoots(before.where((dir) => !after.contains(dir)).toList(), after));
    });
    try {
      return _snapshot(_store);
    } catch (e) {
      return const LibraryCloudState(error: '无法读取本机知识库同步清单');
    }
  }

  void _cancelAutoRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
    _retryAttempt = 0;
  }

  void _scheduleAutoRetry(int epoch, bool Function() isCurrent) {
    if (!ref.mounted || _paused || epoch != _epoch || !isCurrent() || _retryAttempt >= _autoRetryDelays.length) {
      return;
    }
    _retryTimer?.cancel();
    final delay = _autoRetryDelays[_retryAttempt];
    _retryAttempt++;
    _retryTimer = Timer(delay, () {
      if (ref.mounted && !_paused && epoch == _epoch && isCurrent()) {
        ref.read(syncControllerProvider).onLibraryChanged(kind: 'retry');
      }
    });
  }

  LibraryCloudState _snapshot(
    LibrarySyncStore? store, {
    bool syncing = false,
    String? error,
    DateTime? lastSuccess,
    bool hasShareInvites = false,
  }) => LibraryCloudState(
    progress: _progress,
    paused: _paused,
    uploadSpeed: _uploadSpeed,
    downloadSpeed: _downloadSpeed,
    roots: store?.roots ?? const [],
    hiddenDirectories: store?.hiddenRoots ?? const [],
    conflicts: store?.conflicts ?? const [],
    items: store?.items ?? const [],
    syncing: syncing,
    error: error,
    lastSuccess: lastSuccess,
    hasShareInvites: hasShareInvites,
  );

  Future<void> _removeRoots(List<String> removed, List<String> roots) async {
    final epoch = _epoch;
    bool current() => ref.mounted && epoch == _epoch;
    try {
      for (final dir in removed) {
        if (!current()) return;
        await _store?.detachLocalDirectory(dir, isCurrent: current);
      }
      await _store?.reconcileRoots(roots, current);
      if (current()) ref.read(syncControllerProvider).onLibraryChanged();
    } catch (e) {
      if (current()) _errors['library'] = '移除目录失败：$e';
    } finally {
      if (current()) _refresh();
    }
  }

  void pause() {
    _cancelAutoRetry();
    _paused = true;
    _epoch++;
    _pending.clear();
    _store?.cancelTransfers();
    _refresh();
  }

  void resume() {
    _cancelAutoRetry();
    _paused = false;
    _refresh();
    ref.read(syncControllerProvider).onLibraryChanged();
  }

  void retryFailed() {
    if (_paused) return;
    _cancelAutoRetry();
    ref.read(syncControllerProvider).onLibraryChanged(kind: 'retry');
  }

  void _refresh({bool success = false, bool light = false}) {
    if (!ref.mounted) return;
    final previous = state;
    final error = _errors.isEmpty ? null : _errors.values.join('\n');
    final syncing = !_paused && _busy.isNotEmpty;
    final last = success && !syncing && error == null ? DateTime.now() : previous.lastSuccess;
    if (!light) {
      state = _snapshot(_store, syncing: syncing, error: error, lastSuccess: last, hasShareInvites: _invites);
      return;
    }
    state = LibraryCloudState(roots: previous.roots, hiddenDirectories: previous.hiddenDirectories,
        conflicts: previous.conflicts, items: previous.items, syncing: syncing, error: error,
        lastSuccess: last, hasShareInvites: _invites, paused: _paused, progress: _progress,
        uploadSpeed: _uploadSpeed, downloadSpeed: _downloadSpeed);
  }

  void _enqueue(String lane, Future<void> Function() action, {bool Function()? isCurrent}) {
    _pending[lane] = action;
    if (!_busy.add(lane)) return;
    scheduleMicrotask(() async {
      final startEpoch = _epoch;
      var failedTransient = false;
      try {
        while (ref.mounted && _pending.containsKey(lane)) {
          final next = _pending.remove(lane)!;
          final epoch = _epoch;
          _errors.remove(lane);
          _refresh(light: true);
          try {
            await next();
            failedTransient = false;
          } catch (e) {
            if (ref.mounted && epoch == _epoch) {
              _errors[lane] = '同步未完成：$e';
              failedTransient = e is! SyncApiException || !e.isUnauthorized;
            }
          }
        }
      } finally {
        _busy.remove(lane);
        if (ref.mounted) {
          try {
            _refresh(success: !_paused, light: lane != 'library');
          } catch (_) {
            _errors[lane] = '无法读取知识库同步清单';
            _refresh(light: true);
          }
          if (_busy.isEmpty && !_paused && startEpoch == _epoch) {
            if (_errors.isEmpty) {
              _cancelAutoRetry();
            } else if (failedTransient && isCurrent != null) {
              _scheduleAutoRetry(startEpoch, isCurrent);
            }
          }
        }
      }
    });
  }

  void request(String url, String token, bool Function() isCurrent, {String kind = 'all', Set<String>? changedDirs}) {
    final store = _store;
    if (store == null || !isCurrent() || _paused) return;
    if (kind != 'retry') _cancelAutoRetry();
    final epoch = _epoch;
    bool current() => ref.mounted && epoch == _epoch && !_paused && isCurrent();
    final all = kind == 'all' || kind == 'retry';
    if (all || kind == 'activity') {
      _enqueue('activity', () => syncLibraryActivity(ref, url, token, current), isCurrent: isCurrent);
    }
    if (all || kind == 'shares') {
      _enqueue('shares', () async {
        if (!current()) return;
        try {
          final response = await ref.read(syncClientProvider).jsonRequest(
              url, 'GET', '/v1/shares/inbox?pending=1&limit=1', token: token);
          if (current()) _invites = (response['invites'] as List).isNotEmpty;
        } on SyncApiException catch (e) {
          if (e.statusCode != 404) rethrow;
        }
      }, isCurrent: isCurrent);
    }
    if (!all && kind != 'library' && kind != 'shares') return;
    if (kind == 'all') _full = true;
    if (changedDirs != null) _dirs.addAll(changedDirs);
    _enqueue('library', () async {
      if (!current()) return;
      final full = _full;
      _full = false;
      final dirs = Set<String>.of(_dirs);
      _dirs.clear();
      final retries = {for (final e in _progress.entries) if (e.value.error != null) e.key};
      final roots = ref.read(settingsProvider).libraryRoots;
      await store.reconcileRoots(roots, current);
      if (!current()) return;
      final rejected = <String>[];
      if ((full || dirs.isNotEmpty || kind == 'retry') && roots.isNotEmpty) {
        final scanned = await LibraryScanner.scanAsync(roots, excludedDirs: store.hiddenRoots.toSet(), eagerPageMetas: false);
        for (final lib in scanned.libraries) {
          if (!current()) return;
          try {
            await store.bindLibraryById(libraryId: lib.id, libraryDir: lib.dir, name: lib.name, isCurrent: current);
          } catch (e) {
            rejected.add('${lib.name}：$e');
          }
        }
      }
      if (!current()) return;
      final views = PlatformDispatcher.instance.views;
      final view = views.isEmpty ? null : views.first;
      final tablet = view != null && view.physicalSize.shortestSide / view.devicePixelRatio >= 600;
      final timer = Stopwatch()..start();
      _progress = {};
      _uploadSpeed = _downloadSpeed = 0;
      var last = 0;
      var sent = 0, received = 0;
      await store.sync(
        serverUrl: url, token: token, isCurrent: current, tablet: tablet,
        onlyIds: !full && dirs.isEmpty && kind == 'retry' && retries.isNotEmpty ? retries : null,
        changedDirs: full || dirs.isEmpty ? null : dirs,
        pullOnly: !full && dirs.isEmpty && kind != 'retry',
        onProgress: (rows) {
          if (!current()) return;
          for (final entry in rows.entries) {
            final prev = _progress[entry.key];
            final row = entry.value;
            final delta = row.bytes - (prev?.phase == row.phase ? prev!.bytes : 0);
            if (row.phase == '上传中') sent += delta;
            if (row.phase == '下载中') received += delta;
          }
          _progress = rows;
          final ms = timer.elapsedMilliseconds;
          if (ms - last < 120) return;
          last = ms;
          _uploadSpeed = sent * 1000 / ms;
          _downloadSpeed = received * 1000 / ms;
          _refresh(light: true);
        },
      );
      if (rejected.isNotEmpty) throw StateError(rejected.join('\n'));
    }, isCurrent: isCurrent);
  }

  Future<void> changeLibrary(
    LibrarySyncItem item, {
    required bool restore,
    required String url,
    required String token,
    required bool Function() current,
  }) async {
    final store = _store;
    if (store == null) return;
    try {
      await store.changeAccountLibrary(
        libraryId: item.libraryId,
        restore: restore,
        serverUrl: url,
        token: token,
        isCurrent: current,
        expectedVersion: item.version,
      );
    } finally {
      if (ref.mounted && current()) {
        state = _snapshot(store, lastSuccess: state.lastSuccess, hasShareInvites: state.hasShareInvites);
      }
    }
  }

  Future<void> resolveLibrary(
    LibrarySyncItem item, {
    required bool useCloud,
    required String url,
    required String token,
    required bool Function() current,
  }) async {
    final store = _store;
    if (store == null) return;
    try {
      await store.resolveConflict(
        libraryId: item.libraryId,
        useCloud: useCloud,
        serverUrl: url,
        token: token,
        isCurrent: current,
        expectedVersion: item.version,
      );
    } finally {
      if (ref.mounted && current()) {
        state = _snapshot(store, lastSuccess: state.lastSuccess, hasShareInvites: state.hasShareInvites);
      }
    }
    if (!useCloud && current()) request(url, token, current);
  }

  Future<void> registerImportedRoot(String root) async {
    final store = _store;
    if (store == null) return;
    final spaces = ref.read(accountSpacesProvider);
    final origin = ref.read(accountSpaceProvider);
    bool current() =>
        ref.mounted &&
        (spaces == null || (origin != null && spaces.isCurrent(origin)));
    final scan = await LibraryScanner.scanAsync([root], eagerPageMetas: false);
    for (final lib in scan.libraries) {
      if (!current()) return;
      await store.bindLibraryById(
        libraryId: lib.id,
        libraryDir: lib.dir,
        name: lib.name,
        isCurrent: current,
      );
    }
  }

  Future<void> detachLocalDirectory(
    String libraryDir, {
    required bool Function() current,
  }) async {
    final store = _store;
    if (store == null) return;
    try {
      await store.detachLocalDirectory(libraryDir, isCurrent: current);
    } finally {
      if (ref.mounted && current()) {
        state = _snapshot(
          store,
          lastSuccess: state.lastSuccess,
          hasShareInvites: state.hasShareInvites,
        );
      }
    }
  }
}
