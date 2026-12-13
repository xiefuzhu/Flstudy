import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../core/atomic_file.dart';
import '../../core/paths.dart';
import '../sync/account_scope.dart';
import '../sync/account_spaces.dart';
import 'credential_store.dart';
import 'settings_model.dart';
import 'settings_store.dart';

final settingsStoreProvider = Provider<SettingsStore>((ref) {
  final store = SettingsStore(AppPaths.instance.settingsFile);
  ref.onDispose(store.dispose);
  return store;
});

final credentialStoreProvider = Provider<CredentialStore>((ref) => CredentialStore.platform());

/// Latest settings error message (invalid external edit), or null.
final settingsErrorProvider = NotifierProvider<SettingsErrorNotifier, String?>(SettingsErrorNotifier.new);

class SettingsErrorNotifier extends Notifier<String?> {
  @override
  String? build() => null;

  void set(String? v) => state = v;
}

/// Single source of truth for settings; used by the settings page and by
/// palette commands alike (FR-ST-06).
final settingsProvider = NotifierProvider<SettingsController, AppSettings>(SettingsController.new);

class SettingsController extends Notifier<AppSettings> {
  late SettingsStore _store;
  late AppSettings _deviceSettings;
  AccountSpace? _space;
  List<String>? _accountRoots;

  @override
  AppSettings build() {
    _store = ref.watch(settingsStoreProvider);
    _space = ref.watch(accountSpaceProvider);
    _accountRoots = _space?.isBound == true ? _loadAccountRoots(_space!) : null;
    final r = _store.load();
    _deviceSettings = r.settings ?? AppSettings.defaultSettings();
    if (r.error != null) {
      Future.microtask(() {
        if (ref.mounted) ref.read(settingsErrorProvider.notifier).set(r.error);
      });
    }
    _store.watch((result) {
      if (!ref.mounted) return;
      if (result.settings != null) {
        _deviceSettings = result.settings!;
        state = _visibleSettings();
        ref.read(settingsErrorProvider.notifier).set(null);
      } else {
        ref.read(settingsErrorProvider.notifier).set(result.error);
      }
    });
    return _visibleSettings();
  }

  AppSettings _visibleSettings() {
    if (_space == null) return _deviceSettings;
    return _deviceSettings.copyWith('libraryRoots', _safeRoots(_accountRoots ?? _deviceSettings.libraryRoots));
  }

  String _rootsFile(AccountSpace space) => p.join(space.directory, 'library_roots.json');

  List<String> _loadAccountRoots(AccountSpace space) {
    final fallback = [space.libraryDir.replaceAll('\\', '/')];
    try {
      bool valid(String text) => jsonDecode(text) is List;
      final result = AtomicFile.readWithBackupFallback(_rootsFile(space), isValid: valid);
      if (result != null && valid(result.text)) {
        return (jsonDecode(result.text) as List).whereType<String>().toList();
      }
    } on FormatException {
      // 账号目录配置损坏时仍不使用其他账号或本机离线目录。
    }
    return fallback;
  }

  /// 本机外部资料只能作为显式导入的来源，登录账号不直接扫描这些目录。
  List<String> get localImportRoots => _deviceSettings.libraryRoots.where((root) {
    final space = _space;
    if (space == null || !p.isAbsolute(root)) return false;
    final target = AtomicFile.canonicalizePath(root);
    final all = p.dirname(AtomicFile.canonicalizePath(space.directory));
    final offline = p.join(all, 'offline');
    return p.isWithin(offline, target) ||
        (!p.equals(target, all) && !p.isWithin(all, target) && !p.isWithin(target, all));
  }).toList();

  bool canAddRoot(String root) => _safeRoots([root]).isNotEmpty;

  List<String> _safeRoots(List<String> roots) {
    final space = _space;
    if (space == null) return roots;
    final own = AtomicFile.canonicalizePath(space.directory);
    final all = p.dirname(own);
    return roots.where((root) {
      if (!p.isAbsolute(root)) return false;
      final target = AtomicFile.canonicalizePath(root);
      if (p.isWithin(own, target)) return true;
      // 保留多账号空间隔离（禁止挂载 account_spaces 及其他账号目录），
      // 同时允许当前账号显式指定任意本机文档库文件夹（含空文件夹）。
      return !p.equals(target, all) &&
          !p.equals(target, own) &&
          !p.isWithin(all, target) &&
          !p.isWithin(target, all);
    }).toList();
  }

  void set(String path, Object? value, {bool deferSave = false}) => setMany({path: value}, deferSave: deferSave);

  void setMany(Map<String, Object?> updates, {bool deferSave = false}) {
    final changed = <String, Object?>{
      for (final entry in updates.entries)
        if (state.get(entry.key) != entry.value) entry.key: entry.value,
    };
    if (changed.isEmpty) return;
    if (_accountRoots != null && changed.containsKey('libraryRoots')) {
      _saveAccountRoots((changed.remove('libraryRoots') as List?)?.whereType<String>().toList() ?? []);
    }
    if (changed.isNotEmpty) {
      _deviceSettings = _deviceSettings.copyWithMany(changed);
      if (deferSave) {
        _store.saveDebounced(_deviceSettings);
      } else {
        _store.save(_deviceSettings);
      }
    }
    state = _visibleSettings();
  }

  void _saveAccountRoots(List<String> roots) {
    final safe = _safeRoots(roots);
    AtomicFile.writeStringSync(_rootsFile(_space!), jsonEncode(safe), keepBackup: true);
    _accountRoots = safe;
  }

  void toggle(String path) => set(path, !(state.get(path) as bool? ?? false));

  void replaceAll(AppSettings s) {
    if (_accountRoots != null) {
      _saveAccountRoots(s.libraryRoots);
      s = s.copyWith('libraryRoots', _deviceSettings.libraryRoots);
    }
    _deviceSettings = s;
    _store.save(s);
    state = _visibleSettings();
  }
}
