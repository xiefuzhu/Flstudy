import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../sync/account_scope.dart';
import 'library_root_picker.dart';

Future<void> importAndroidLibrary(WidgetRef ref, BuildContext context) async {
  const channel = MethodChannel('dev.flstudy/libraries');
  final space = ref.read(accountSpaceProvider);
  final transfers = ref.read(accountTransfersProvider);
  try {
    await transfers.run(() async {
      final selected = await channel.invokeMethod<String>(
        'importFolder', space == null ? null : {'spaceKey': space.key},
      );
      if (selected != null && context.mounted) await addLibraryRoot(context, ref, selected, copy: true);
    });
  } on PlatformException catch (error) {
    if (context.mounted) {
      ref
          .read(noticeProvider.notifier)
          .show(error.message ?? '无法导入文件夹', isError: true);
    }
  }
}
