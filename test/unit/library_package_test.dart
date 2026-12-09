import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flstudy/features/library/library_package.dart';
import 'package:flstudy/features/library/manifest_generator.dart';
import 'package:flstudy/features/library/models.dart';
import 'package:flstudy/features/library/scanner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;
  late String storage;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('fldoc_package_');
    storage = p.join(temp.path, 'imported');
  });

  tearDown(() => temp.deleteSync(recursive: true));

  test('a contract library round-trips with versions, translations, symbols and assets', () async {
    final fixtures = p.absolute(p.join('test', 'fixtures', 'libraries'));
    final library = LibraryScanner.loadLibrary(
      p.join(fixtures, 'sample-riverpod'),
      fixtures,
    )!;
    final package = p.join(temp.path, LibraryPackage.fileName(library));
    await LibraryPackage.export(library, package);

    final imported = await LibraryPackage.importFile(package, storage);
    final restored = LibraryScanner.scan([imported.root]).libraries.single;
    expect(restored.id, library.id);
    expect(restored.name, library.name);
    expect(restored.defaultVersionId, library.defaultVersionId);
    expect(
      restored.versions.map((version) => version.id),
      library.versions.map((version) => version.id),
    );
    expect(
      restored.defaultVersion.pages['pages/index.md']?.original,
      'index.en.md',
    );

    for (final file in Directory(
      library.dir,
    ).listSync(recursive: true).whereType<File>()) {
      final relative = p.relative(file.path, from: library.dir);
      expect(
        File(p.join(restored.dir, relative)).readAsBytesSync(),
        file.readAsBytesSync(),
        reason: relative,
      );
    }

    final renamed = File(package)
        .renameSync(p.join(temp.path, 'received via sharing.zip'));
    expect(await LibraryPackage.importFile(renamed.path, storage), imported);
    expect(Directory(storage).listSync(), hasLength(1));
  });

  test(
    'plain Markdown keeps its directory name, links and binary files',
    () async {
      final dir = Directory(p.join(temp.path, '开发笔记'))..createSync();
      final markdown = File(p.join(dir.path, 'README.md'))
        ..writeAsStringSync('# 首页\n\n[下一章](章节/第二章.md)\n\n![图](assets/示意.png)');
      File(p.join(dir.path, '章节', '第二章.md'))
        ..createSync(recursive: true)
        ..writeAsStringSync('# 第二章');
      final asset = File(p.join(dir.path, 'assets', '示意.png'))
        ..createSync(recursive: true)
        ..writeAsBytesSync([0x81, 0, 0xff]);
      File(p.join(dir.path, '.git', 'config')).createSync(recursive: true);
      final library = LibraryScanner.loadLibrary(dir.path, temp.path)!;
      final package = p.join(temp.path, LibraryPackage.fileName(library));
      await LibraryPackage.export(library, package);

      final first = await LibraryPackage.importFile(package, storage);
      final restored = LibraryScanner.scan([first.root]).libraries.single;
      expect(restored.name, '开发笔记');
      expect(restored.format, LibraryFormat.plain);
      expect(restored.defaultVersion.orderedPages, ['README.md', '章节/第二章.md']);
      expect(
        File(p.join(restored.dir, 'assets', '示意.png')).readAsBytesSync(),
        asset.readAsBytesSync(),
      );
      expect(Directory(p.join(restored.dir, '.git')).existsSync(), isFalse);

      markdown.writeAsStringSync('# 更新');
      ManifestGenerator.generate(library);
      final contract = LibraryScanner.loadLibrary(dir.path, temp.path)!;
      await LibraryPackage.export(contract, package);
      final second = await LibraryPackage.importFile(package, storage);
      expect(second.root, isNot(first.root));
      expect(
        File(p.join(restored.dir, 'README.md')).readAsStringSync(),
        startsWith('# 首页'),
      );
      final updated = LibraryScanner.scan([second.root]).libraries.single;
      expect(updated.format, LibraryFormat.contract);
      expect(updated.defaultVersion.dir, '.');
      expect(File(p.join(updated.dir, 'README.md')).readAsStringSync(), '# 更新');
    },
  );

  test(
    'a malformed package leaves no installed library or partial import',
    () async {
      Future<void> reject(Iterable<ArchiveFile> entries) async {
        final archive = Archive();
        entries.forEach(archive.add);
        final bundle = File(p.join(temp.path, 'invalid.zip'))
          ..writeAsBytesSync(ZipEncoder().encodeBytes(archive));
        await expectLater(
          LibraryPackage.importFile(bundle.path, storage),
          throwsA(isA<FormatException>()),
        );
        expect(Directory(storage).listSync(), isEmpty);
      }

      const descriptor = 'fldoc-package.json';
      ArchiveFile metadata([String format = 'fldoc.package/1']) =>
          ArchiveFile.string(
            descriptor,
            '{"format":"$format","folder":"notes"}',
          );

      // 没有任何有效文档的普通 ZIP 仍应被拒绝
      await reject([ArchiveFile.string('random/notes.txt', 'plain text only')]);
      // 含非法结构/外部路径的 Flstudy 资料包应被拒绝
      await reject([
        metadata(),
        ArchiveFile.string('outside/README.md', '# 非法外层目录'),
      ]);
      await reject([
        metadata('fldoc.package/2'),
        ArchiveFile.string('library/README.md', '# 正文'),
      ]);
      await reject([
        metadata(),
        ArchiveFile.string('library/../outside.md', '# 无效路径'),
      ]);
      await reject([
        metadata(),
        ArchiveFile.string('library/a.md', '# 一'),
        ArchiveFile.string('library/A.md', '# 二'),
      ]);
      await reject([
        metadata(),
        ArchiveFile.string('library/assets/picture.png', 'no pages'),
      ]);
      await reject([
        metadata(),
        ArchiveFile.string('library/README.md', '# 正文'),
        ArchiveFile.string('library/manifest.json', '''
        {"id":"test","name":"Notes","versions":[
          {"id":"default","dir":"../../../","toc":[{"title":"Hello","page":"README.md"}]}
        ]}'''),
      ]);
    },
  );

  test(
    'imports standard zip archives with single root folder or flat markdown files',
    () async {
      // 1. 单顶层目录 + manifest.json 的普通 .zip（如 android-roadmap-v4.zip）
      final singleFolderArchive = Archive()
        ..add(ArchiveFile.directory('android-roadmap-v4/'))
        ..add(
          ArchiveFile.string(
            'android-roadmap-v4/manifest.json',
            '{"schema":"fldoc.library/1","id":"android-roadmap-v4","name":"Android 路线","defaultVersion":"v1","versions":[{"id":"v1","label":"v1","dir":".","toc":[{"title":"总纲","page":"00.md"}]}]}',
          ),
        )
        ..add(ArchiveFile.string('android-roadmap-v4/00.md', '# 总纲\n内容'))
        ..add(ArchiveFile.string('__MACOSX/android-roadmap-v4/._00.md', 'meta'));
      final zip1 = File(p.join(temp.path, 'android-roadmap-v4.zip'))
        ..writeAsBytesSync(ZipEncoder().encodeBytes(singleFolderArchive));

      final res1 = await LibraryPackage.importFile(zip1.path, storage);
      final lib1 = LibraryScanner.scan([res1.root]).libraries.single;
      expect(lib1.id, 'android-roadmap-v4');
      expect(lib1.name, 'Android 路线');
      expect(lib1.defaultVersion.orderedPages, ['00.md']);

      // 2. 根目录平铺 Markdown 的普通 .zip（以压缩包名作为文档库目录名）
      final flatArchive = Archive()
        ..add(ArchiveFile.string('01-intro.md', '# 入门'))
        ..add(ArchiveFile.string('02-practice.md', '# 实战'));
      final zip2 = File(p.join(temp.path, 'Kotlin教程.zip'))
        ..writeAsBytesSync(ZipEncoder().encodeBytes(flatArchive));

      final res2 = await LibraryPackage.importFile(zip2.path, storage);
      final lib2 = LibraryScanner.scan([res2.root]).libraries.single;
      expect(lib2.name, 'Kotlin教程');
      expect(lib2.defaultVersion.orderedPages, ['01-intro.md', '02-practice.md']);
    },
  );
}
