import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../settings/settings_controller.dart';
import '../sync/account_scope.dart';
import 'library_cloud.dart';

Future<void> importAndroidLibrary(WidgetRef ref, BuildContext context) async {
  const channel = MethodChannel('dev.flstudy/libraries');
  final space = ref.read(accountSpaceProvider);
  final transfers = ref.read(accountTransfersProvider);
  try {
    final cloud = ref.read(libraryCloudProvider.notifier);
    final root = await transfers.run(() async {
      final selected = await channel.invokeMethod<String>(
      'importFolder',
        space == null ? null : {'spaceKey': space.key},
      );
      if (selected != null && context.mounted) await cloud.registerImportedRoot(selected);
      return selected;
    });
    if (!context.mounted || root == null) return;
    if (space?.isBound == true) ref.read(syncControllerProvider).onLibraryChanged();
    final roots = ref.read(settingsProvider).libraryRoots;
    ref.read(settingsProvider.notifier).set('libraryRoots', [...roots, root]);
    ref.read(noticeProvider.notifier).show('已导入本地文档库');
  } on PlatformException catch (error) {
    if (context.mounted) {
      ref
          .read(noticeProvider.notifier)
          .show(error.message ?? '无法导入文件夹', isError: true);
    }
  }
}
