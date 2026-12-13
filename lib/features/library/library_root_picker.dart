import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../app/providers.dart';
import '../settings/settings_controller.dart';
import '../sync/account_scope.dart';
import 'android_library_import.dart';
import 'library_sync_store.dart';

Future<void> chooseLibraryRoot(BuildContext context, WidgetRef ref) async {
  if (Platform.isAndroid) return importAndroidLibrary(ref, context);
  final selected = await FilePicker.getDirectoryPath(dialogTitle: '选择文档库文件夹（支持空文件夹）');
  if (!context.mounted || selected == null || selected.trim().isEmpty) return;
  await addLibraryRoot(context, ref, selected);
}

Future<void> addLibraryRoot(BuildContext context, WidgetRef ref, String selected, {bool copy = false}) async {
  final dir = p.normalize(p.absolute(selected)).replaceAll('\\', '/');
  final account = ref.read(accountSpaceProvider);
  final notice = ref.read(noticeProvider.notifier);
  final roots = ref.read(settingsProvider).libraryRoots;
  final settings = ref.read(settingsProvider.notifier);
  if (roots.any((r) => p.equals(r, dir))) {
    notice.show('该目录已经添加');
    return;
  }
  if (!settings.canAddRoot(dir)) {
    notice.show('不能选择其他账号或软件内部数据目录', isError: true);
    return;
  }
  if (account != null && account.isBound) {
    final (int, int) counts;
    try {
      counts = await libraryScopeSize(dir);
    } on FileSystemException {
      if (context.mounted) notice.show('目录无法完整读取，请检查访问权限', isError: true);
      return;
    }
    if (!context.mounted) return;
    final confirmed = await showDialog<bool>(context: context, builder: (ctx) => ContentDialog(
      title: Text('同步到「${account.accountName ?? account.accountId}」'),
      content: SingleChildScrollView(child: Text('$dir\n\n共 ${counts.$1} 个普通文件，${(counts.$2 / 1048576).toStringAsFixed(2)} MB。'
          '\n将自动双向同步此目录内识别到的文档库，包括非 Markdown 文件和以后新增的文件。'
          '跳过版本管理目录、链接及恢复目录。\n'
          '${copy ? "同步导入后的副本，原文件夹保留。" : "其他设备的修改也会写回此目录。移除目录即停止绑定，保留原件及云端资料。"}')),
      actions: [
        Button(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('添加并同步')),
      ],
    ));
    if (!context.mounted || confirmed != true || !identical(account, ref.read(accountSpaceProvider))) return;
  }
  final latest = ref.read(settingsProvider).libraryRoots;
  if (latest.any((r) => p.equals(r, dir))) return;
  settings.set('libraryRoots', [...latest, dir]);
  if (ref.read(settingsProvider).libraryRoots.any((r) => p.equals(r, dir))) {
    notice.show('已添加文档库目录：$dir');
    if (account?.isBound == true) ref.read(syncControllerProvider).onLibraryChanged();
  }
}

Future<(int, int)> libraryScopeSize(String dir) => Isolate.run(() {
  var count = 0, size = 0;
  void visit(String path) {
    for (final item in Directory(path).listSync(followLinks: false)) {
      if (LibrarySyncStore.ignoredExternalNames.contains(p.basename(item.path).toLowerCase())) continue;
      if (item is Directory) {
        visit(item.path);
      } else if (item is File) {
        count++;
        size += item.lengthSync();
      }
    }
  }
  visit(dir);
  return (count, size);
});
