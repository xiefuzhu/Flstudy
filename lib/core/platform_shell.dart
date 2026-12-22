import 'dart:io';

import 'package:path/path.dart' as p;

import 'log.dart';

/// 平台文件管理器命令行描述（纯数据，便于测试）。
class ShellCommand {
  const ShellCommand(this.executable, this.arguments);

  final String executable;
  final List<String> arguments;
}

/// 构造「打开目录或文件」的跨平台文件管理器命令。
ShellCommand? buildOpenInFileManagerCommand(
  String path, {
  required String os,
  required bool isDirectory,
}) {
  if (path.trim().isEmpty) return null;
  switch (os) {
    case 'windows':
      final winPath = path.replaceAll('/', '\\');
      return isDirectory
          ? ShellCommand('explorer.exe', [winPath])
          : ShellCommand('cmd.exe', ['/c', 'start', '', winPath]);
    case 'macos':
      return ShellCommand('/usr/bin/open', [path]);
    case 'linux':
      return ShellCommand('xdg-open', [path]);
    default:
      return null;
  }
}

/// 构造「在文件管理器中定位并选中指定文件」的跨平台命令。
ShellCommand? buildRevealFileCommand(
  String filePath, {
  required String os,
}) {
  if (filePath.trim().isEmpty) return null;
  switch (os) {
    case 'windows':
      return ShellCommand('explorer.exe', ['/select,${filePath.replaceAll('/', '\\')}']);
    case 'macos':
      return ShellCommand('/usr/bin/open', ['-R', filePath]);
    case 'linux':
      final parent = p.dirname(filePath);
      return ShellCommand('xdg-open', [parent.isEmpty ? filePath : parent]);
    default:
      return null;
  }
}

/// 使用当前桌面平台的文件管理器打开目录或文件。
Future<bool> openInFileManager(String path) async {
  final isDir = Directory(path).existsSync();
  final cmd = buildOpenInFileManagerCommand(
    path,
    os: Platform.operatingSystem,
    isDirectory: isDir,
  );
  if (cmd == null) return false;
  try {
    await Process.start(cmd.executable, cmd.arguments, runInShell: false);
    return true;
  } catch (e) {
    Log.warn('openInFileManager failed ($path): $e');
    return false;
  }
}

/// 在当前桌面平台的文件管理器中定位并高亮指定文件。
Future<bool> revealFileInFileManager(String filePath) async {
  final cmd = buildRevealFileCommand(
    filePath,
    os: Platform.operatingSystem,
  );
  if (cmd == null) return false;
  try {
    await Process.start(cmd.executable, cmd.arguments, runInShell: false);
    return true;
  } catch (e) {
    Log.warn('revealFileInFileManager failed ($filePath): $e');
    return false;
  }
}
