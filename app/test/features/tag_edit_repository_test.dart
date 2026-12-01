// FR-1.9 手动编辑标签的 Dart 侧：LibraryRepository.updateTags 对着真核心 + 真
// WAV 扫进来的库跑；表单逻辑（只发改过的字段、空 = 清掉、数字校验）在
// test/ui/tag_edit_dialog_test.dart。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/features/library/data/library_repository.dart';

import '../core_test_util.dart';

void main() {
  group('updateTags', skip: coreLibraryAvailable ? null : kNoCoreLibraryReason,
      () {
    Future<(LibraryRepository, CoreFixture, List<String>)> twoTracks() async {
      final f = await CoreFixture.open();
      final sep = Platform.pathSeparator;
      final music = f.sub('music');
      writeWav('$music${sep}Ann${sep}One${sep}01.wav');
      writeWav('$music${sep}Ann${sep}One${sep}02.wav');
      final repo = LibraryRepository(f.core);
      await repo.addRoot(music);
      await repo.startScan();
      await waitForScan(f.core);
      final page = await repo.queryTracks();
      return (repo, f, [for (final t in page.items) t.id]);
    }

    test(
        'writes the file and the row; empty string / null clear; other keys stay',
        () async {
      final (repo, f, ids) = await twoTracks();
      final id = ids.first;
      final result = await repo.updateTags([
        id
      ], {
        'title': '月亮',
        'artist': '邓丽君',
        'album': '岛国之情',
        'trackNo': 3,
        'year': 1977,
        'genre': 'Pop',
      });
      expect(result.single.fileWritten, isTrue);

      var t = await repo.getTrack(id);
      expect(t.title, '月亮');
      expect(t.artist, '邓丽君');
      expect(t.trackNo, 3);
      expect(t.year, 1977);
      expect(t.genre, 'Pop');
      expect(t.rev, 1);

      // 只给 genre / trackNo：title 不动；空串清风格、null 清音轨号。
      await repo.updateTags([id], {'genre': '', 'trackNo': null});
      t = await repo.getTrack(id);
      expect(t.title, '月亮');
      expect(t.genre, isNull);
      expect(t.trackNo, isNull);

      // 临时副本没留下（只有两个 wav）。
      final dir = Directory(
          '${f.sub('music')}${Platform.pathSeparator}Ann${Platform.pathSeparator}One');
      expect(
          dir.listSync().map((e) => e.path.split(Platform.pathSeparator).last),
          unorderedEquals(['01.wav', '02.wav']));
    });

    test('writeFile=false only touches the library', () async {
      final (repo, _, ids) = await twoTracks();
      final result = await repo
          .updateTags([ids[1]], {'title': 'Library only'}, writeFile: false);
      expect(result.single.fileWritten, isFalse);
      expect((await repo.getTrack(ids[1])).title, 'Library only');
    });

    test('album-level edit on several ids; per-track fields need a single id',
        () async {
      final (repo, _, ids) = await twoTracks();
      final result =
          await repo.updateTags(ids, {'album': '合集', 'albumArtist': 'Various'});
      expect(result, hasLength(2));
      for (final id in ids) {
        final t = await repo.getTrack(id);
        expect(t.album, '合集');
        expect(t.albumArtist, 'Various');
      }
      expect(
        () => repo.updateTags(ids, {'title': 'x'}),
        throwsA(
            isA<CoreException>().having((e) => e.code, 'code', 'invalid_arg')),
      );
      expect(
        () => repo.updateTags(['nope'], {'title': 'x'}),
        throwsA(
            isA<CoreException>().having((e) => e.code, 'code', 'not_found')),
      );
      // 没给任何字段
      expect(
        () => repo.updateTags([ids.first], const {}),
        throwsA(
            isA<CoreException>().having((e) => e.code, 'code', 'invalid_arg')),
      );
    });
  });
}
