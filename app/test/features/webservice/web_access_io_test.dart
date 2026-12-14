// design.md §23.8 第 7 步：网页访问接到 App 上的那一层（web_access_io.dart）——
// 控制器从 provider 里拿出来时，数据目录问的是核心的 app.info、歌词走的是桌面
// 播放页那一条链。要真的核心库。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/providers.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/features/webservice/web_access_io.dart';

import '../../core_test_util.dart';

void main() {
  group('网页访问接到 App 上（design.md §23.8 第 7 步）',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    test('数据目录从 app.info 来；歌词和桌面播放页同一份；没有网页文件时不开', () async {
      final fixture = await CoreFixture.open();
      final music = fixture.sub('music');
      writeWav('$music/Ann/One/01.wav');
      File('$music/Ann/One/01.lrc')
          .writeAsStringSync('[00:01.00]hello\n[00:02.00]world\n');
      final repo = LibraryRepository(fixture.core);
      await repo.addRoot(music);
      await repo.startScan();
      await waitForScan(fixture.core);
      final trackId = (await repo.queryTracks()).items.single.id;

      final container = ProviderContainer(overrides: [
        coreClientProvider.overrideWithValue(fixture.core),
        appConfigProvider.overrideWithValue(AppConfig.forTesting()),
      ]);
      addTearDown(container.dispose);
      final controller = container.read(webAccessControllerProvider);
      if (!webAccessSupported) {
        expect(controller, isNull);
        return;
      }
      expect(controller, isNotNull);
      // flutter_tester 旁边没有 web\ 目录。
      expect(controller!.hasWebFiles, isFalse);
      expect(await controller.resolveDataDir(), fixture.dir.path);
      final lyrics = await controller.lyricsFor(trackId);
      expect(lyrics?['source'], 'sidecar');
      expect(lyrics?['synced'], isTrue);
      expect(
          (lyrics?['lines'] as List).map((l) => l['text']), ['hello', 'world']);

      await controller.start();
      expect(controller.isRunning, isFalse);
      expect(controller.problem, contains('没有找到网页文件'));
      controller.dispose();
    });
  });
}
