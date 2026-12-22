import 'dart:io';
import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app/app.dart';
import 'app/providers.dart';
import 'core/database.dart';
import 'core/learning_database.dart';
import 'core/log.dart';
import 'core/paths.dart';
import 'features/library/library_activity.dart';
import 'features/library/library_activity_sync.dart';
import 'features/settings/credential_store.dart';
import 'features/settings/settings_controller.dart';
import 'features/sync/account_scope.dart';
import 'features/sync/account_spaces.dart';
import 'features/window/ui_state.dart';
import 'features/window/window_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final paths = await AppPaths.init();
  Log.init(paths.logsDir);
  Log.info('flDoc starting (supportDir=${paths.supportDir})');

  FlutterError.onError = (details) {
    Log.error('FlutterError: ${details.exceptionAsString()}', null, details.stack);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    Log.error('Uncaught platform error', error, stack);
    return true;
  };

  final uiState = UiState.load();
  final credStore = _createPlatformCredentialStore();
  await credStore.warmUp();
  final spaces = AccountSpaces.open(paths, credStore);

  WindowService? windowService;
  if (Platform.isWindows) {
    WindowService.setupLaunchAtStartup();
    windowService = WindowService(uiState)..init();
  } else if (Platform.isMacOS) {
    windowService = WindowService(uiState, useNativeChannel: true)..init();
  }

  runApp(_AccountApp(spaces, uiState, credStore, windowService));
}

class _AccountApp extends StatefulWidget {
  const _AccountApp(this.spaces, this.uiState, this.credentials, this.windowService);

  final AccountSpaces spaces;
  final UiState uiState;
  final CredentialStore credentials;
  final WindowService? windowService;

  @override
  State<_AccountApp> createState() => _AccountAppState();
}

class _AccountAppState extends State<_AccountApp> {
  late AccountSpace _space;
  late ProviderContainer _container;

  @override
  void initState() {
    super.initState();
    _space = widget.spaces.active;
    _container = _open(_space);
    widget.spaces.onDeactivate = () => _container.read(syncControllerProvider).deactivate();
    widget.spaces.addListener(_onSpacesChanged);
  }

  ProviderContainer _open(AccountSpace space) => ProviderContainer(overrides: [
    accountSpacesProvider.overrideWithValue(widget.spaces),
    accountSpaceProvider.overrideWithValue(space),
    libraryDocumentResolverProvider.overrideWith(resolveManagedDocuments),
    databaseProvider.overrideWith((ref) {
      final db = AppDatabase.open(space.dbFile);
      ref.onDispose(db.close);
      return db;
    }),
    learningDatabaseProvider.overrideWith((ref) {
      final db = LearningDatabase.open(space.learningDbFile);
      ref.onDispose(db.close);
      return db;
    }),
    uiStateProvider.overrideWithValue(widget.uiState),
    readingUiStateProvider.overrideWith((ref) {
      final ui = UiState.load(space.uiStateFile);
      ref.onDispose(() {
        ui.saveSync();
        ui.dispose();
      });
      return ui;
    }),
    windowServiceProvider.overrideWithValue(widget.windowService),
    credentialStoreProvider.overrideWithValue(widget.credentials),
  ]);

  void _onSpacesChanged() {
    final next = widget.spaces.active;
    if (identical(next, _space)) return;
    final old = _container;
    setState(() {
      _space = next;
      _container = _open(next);
    });
    // 旧 Widget 先退出，旧 Provider 和它们持有的数据库随后关闭。
    WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
  }

  @override
  void dispose() {
    widget.spaces.onDeactivate = null;
    widget.spaces.removeListener(_onSpacesChanged);
    _container.dispose();
    widget.spaces.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => UncontrolledProviderScope(
    key: ObjectKey(_container),
    container: _container,
    child: const FlDocApp(),
  );
}

CredentialStore _createPlatformCredentialStore() {
  if (!Platform.isAndroid) {
    return CredentialStore.platform();
  }
  const channel = MethodChannel('dev.flstudy/credentials');
  return AndroidCredentialStore(
    nativeLoadAll: () async {
      final res = await channel.invokeMapMethod<String, String>('readAll');
      return res ?? const {};
    },
    nativeWrite: (target, secret) async {
      await channel.invokeMethod<void>('write', {'target': target, 'secret': secret});
    },
    nativeDelete: (target) async {
      await channel.invokeMethod<void>('delete', {'target': target});
    },
  );
}
