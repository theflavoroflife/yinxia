// 监视文件夹（features/library/folder_watcher.dart）：真核心 + 真文件系统 +
// 真 dart:io watch，纯 test() 跑真时间——FakeAsync 里 Directory.watch 永远等不到。
// 新文件落进音乐目录 → 防抖后增量扫 → 库里出现；删掉 → 墓碑。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/library/folder_watcher.dart';

import '../../core_test_util.dart';

void main() {
  group('FolderWatcher',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    late CoreFixture f;
    late Directory music;
    late LibraryRepository library;

    setUp(() async {
      f = await CoreFixture.open();
      music = Directory(f.sub('music'))..createSync();
      library = LibraryRepository(f.core);
      await library.addRoot(music.path);
    });

    Future<List<Track>> tracks() async => (await library.queryTracks()).items;

    test('新文件落进音乐目录 → 防抖后自动扫进库', () async {
      final watcher =
          FolderWatcher(library, debounce: const Duration(milliseconds: 300));
      await watcher.start();
      addTearDown(watcher.stop);
      expect(watcher.watchedRoots, 1);
      expect(await tracks(), isEmpty);

      writeWav('${music.path}${Platform.pathSeparator}01.wav');
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (DateTime.now().isBefore(deadline) && (await tracks()).isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(await tracks(), hasLength(1));
      expect(watcher.triggeredScans, greaterThanOrEqualTo(1));
    });

    test('删掉文件 → 库里打墓碑；stop() 之后不再触发', () async {
      final file = File('${music.path}${Platform.pathSeparator}01.wav');
      writeWav(file.path);
      await library.startScan();
      await waitForScan(f.core);
      expect((await tracks()), hasLength(1));

      final watcher =
          FolderWatcher(library, debounce: const Duration(milliseconds: 300));
      await watcher.start();
      addTearDown(watcher.stop);

      file.deleteSync();
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (DateTime.now().isBefore(deadline) && (await tracks()).isNotEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(await tracks(), isEmpty);
      expect(watcher.triggeredScans, greaterThanOrEqualTo(1));

      // 停了以后再放文件：库里不再变化。
      await watcher.stop();
      final before = watcher.triggeredScans;
      writeWav('${music.path}${Platform.pathSeparator}02.wav');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(watcher.triggeredScans, before);
      expect(await tracks(), isEmpty);
    });

    test('resync：后加的根会被订上，删掉的根退订', () async {
      final watcher =
          FolderWatcher(library, debounce: const Duration(milliseconds: 300));
      await watcher.start();
      addTearDown(watcher.stop);
      final other = Directory(f.sub('other'))..createSync();
      await library.addRoot(other.path);
      expect(watcher.watchedRoots, 1); // 还没对账
      await watcher.resync();
      expect(watcher.watchedRoots, 2);
      final roots = await library.roots();
      await library
          .removeRoot(roots.firstWhere((r) => r.path == other.path).id);
      await watcher.resync();
      expect(watcher.watchedRoots, 1);
    });
  });
}
