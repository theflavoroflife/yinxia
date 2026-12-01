// FR-6.5 备份 / 恢复的 Dart 侧：BackupRepository 对着真核心做一轮 A 导出 → 文件
// → B 导入（B 是另一个库、曲目 id 不同但身份相同）。合并规则本身在
// core/tests/test_backup.cpp。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/backup/backup_repository.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/playlist/data/playlist_repository.dart';

import '../../core_test_util.dart';

class _TempFiles implements BackupFiles {
  _TempFiles(this.savePath, this.openPath);
  final String savePath;
  final String openPath;
  @override
  Future<String?> pickOpenPath() async => openPath;
  @override
  Future<String?> pickSavePath() async => savePath;
}

void main() {
  group('backup repository',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    Future<(CoreFixture, String, String)> libraryWithSong() async {
      final f = await CoreFixture.open();
      final sep = Platform.pathSeparator;
      final music = f.sub('music');
      writeWav('$music${sep}Ann${sep}One${sep}01.wav');
      final repo = LibraryRepository(f.core);
      await repo.addRoot(music);
      await repo.startScan();
      await waitForScan(f.core);
      final page = await repo.queryTracks();
      return (f, page.items.single.id, music);
    }

    test('导出写成 JSON 文件，再从文件导进另一个库', () async {
      final (a, aSong, _) = await libraryWithSong();
      final (b, bSong, _) = await libraryWithSong();
      final playlists = PlaylistRepository(a.core);
      final playlist = await playlists.create('Road');
      await playlists.addItems(playlist, [aSong]);
      await playlists.setFavorite(aSong, true);

      final dir = Directory.systemTemp.createTempSync('yinxia_backup_test_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on FileSystemException {
          // systemTemp 自己会清。
        }
      });
      final path = '${dir.path}${Platform.pathSeparator}backup.json';
      final repoA = BackupRepository(a.core, _TempFiles(path, path));
      expect(await repoA.exportToFile(), path);
      final file = File(path);
      expect(file.existsSync(), isTrue);
      expect(File('$path.tmp').existsSync(), isFalse); // 没留临时文件
      final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      expect(json['format'], 'yinxia-backup');
      expect((json['favorites'] as List), hasLength(1));
      expect((json['playlists'] as List), hasLength(1));
      expect((json['playlistItems'] as List), hasLength(1));

      // B：同一首歌、不同的 track id → 按身份落上去。
      final repoB = BackupRepository(b.core, _TempFiles('', path));
      final report = await repoB.importFromFile();
      expect(report, isNotNull);
      expect(report!.applied, 3);
      expect(report.failed, 0);
      final playlistsB = PlaylistRepository(b.core);
      final lists = await playlistsB.list();
      expect(lists.map((p) => p.name), contains('Road'));
      final items = await playlistsB.items(playlist);
      expect(items.single.trackId, bSong);
      expect((await playlistsB.favorites()).items.map((f) => f.trackId),
          contains(bSong));

      // 再导一遍：全是 duplicate，摘要说「没有改动」。
      final again = await repoB.importFromFile();
      expect(again!.applied, 0);
      expect(again.duplicate, 3);
      expect(again.summary(), contains('没有改动'));
    });

    test('不是备份的文件：JSON 坏了 / 结构不对都给人话', () async {
      final (a, _, _) = await libraryWithSong();
      final dir = Directory.systemTemp.createTempSync('yinxia_backup_test_');
      addTearDown(() {
        try {
          dir.deleteSync(recursive: true);
        } on FileSystemException {
          // systemTemp 自己会清。
        }
      });
      final bad = '${dir.path}${Platform.pathSeparator}bad.json';
      File(bad).writeAsStringSync('{not json');
      await expectLater(
          BackupRepository(a.core, _TempFiles('', bad)).importFromFile(),
          throwsA(isA<BackupFormatException>()));
      File(bad).writeAsStringSync('[1,2,3]');
      await expectLater(
          BackupRepository(a.core, _TempFiles('', bad)).importFromFile(),
          throwsA(isA<BackupFormatException>()));
      File(bad).writeAsStringSync('{"hello": 1}');
      await expectLater(
          BackupRepository(a.core, _TempFiles('', bad)).importFromFile(),
          throwsA(isA<Exception>()));
    });
  });
}
