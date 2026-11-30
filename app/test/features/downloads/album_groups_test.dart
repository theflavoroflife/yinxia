// album_groups.dart：分组键、组序、兜底展示名、存储占用的 stat。
// 纯 Dart + dart:io（真文件真 stat），不碰核心库也不碰 widget。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/models/download.dart';
import 'package:yinxia/features/downloads/album_groups.dart';

DownloadTask task(
  String id,
  String artist,
  String album, {
  DownloadState state = DownloadState.queued,
  String? filePath,
}) =>
    DownloadTask(
      id: id,
      sourceId: 'fake',
      remoteId: id,
      title: '歌$id',
      artist: artist,
      album: album,
      url: 'http://x/$id',
      format: 'mp3',
      quality: null,
      bytesTotal: null,
      bytesDone: 0,
      state: state,
      errorCode: null,
      license: null,
      pageUrl: null,
      coverUrl: null,
      filePath: filePath,
      createdAt: 0,
      updatedAt: 0,
    );

void main() {
  group('groupDownloads', () {
    test('groups by the raw artist+album pair, neither alone', () {
      final groups = groupDownloads([
        task('1', '甲', '同名'),
        task('2', '乙', '同名'),
        task('3', '甲', '同名'),
        task('4', '甲', '另一张'),
      ]);
      expect(groups, hasLength(3));
      // 组序 = 该组第一条出现的位置；组内保持原顺序。
      expect(groups[0].tasks.map((t) => t.id), ['1', '3']);
      expect(groups[1].tasks.map((t) => t.id), ['2']);
      expect(groups[2].tasks.map((t) => t.id), ['4']);
    });

    test('empty artist/album form their own group and display fallbacks', () {
      // 键是原始空串（核心 removeAlbum 认的就是这个键），展示名才兜底。
      final groups = groupDownloads([
        task('1', '', ''),
        task('2', '甲', '专辑'),
        task('3', '', ''),
      ]);
      expect(groups, hasLength(2));
      expect(groups[0].artist, isEmpty);
      expect(groups[0].album, isEmpty);
      expect(groups[0].name, '未知专辑');
      expect(groups[0].artistLabel, '未知艺术家');
      expect(groups[0].tasks, hasLength(2));
      expect(groups[1].name, '专辑');
    });

    test('tasks list is unmodifiable and empty input groups to nothing', () {
      expect(groupDownloads(const []), isEmpty);
      final groups = groupDownloads([task('1', '甲', '乙')]);
      expect(() => groups.single.tasks.add(task('2', '甲', '乙')),
          throwsUnsupportedError);
    });
  });

  group('DownloadAlbum.usageBytes / doneCount', () {
    late Directory dir;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('yinxia_album_groups_');
    });
    tearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        // 句柄偶尔没松开，systemTemp 自己会清。
      }
    });

    String plant(String name, List<int> bytes) {
      final f = File('${dir.path}${Platform.pathSeparator}$name');
      f.writeAsBytesSync(bytes);
      return f.path;
    }

    test('stats only done tasks with a real file on disk', () {
      // 占用必须是盘上的真数：标签写回让成品比 bytesDone 大（§6.5），
      // 这里直接用字节数不等的假文件钉住「stat 而非 bytesDone」。
      final a = plant('a.mp3', List.filled(10, 1));
      final b = plant('b.mp3', List.filled(20, 1));
      final groups = groupDownloads([
        task('1', '甲', '专辑', state: DownloadState.done, filePath: a),
        task('2', '甲', '专辑', state: DownloadState.done, filePath: b),
        // 排队/失败的行有 filePath 也不算（实际上不会有，但语义要说清）。
        task('3', '甲', '专辑', filePath: a),
        // 下好之后文件被（别人）删了：doneCount 照算，占用算 0。
        task('4', '甲', '专辑',
            state: DownloadState.done,
            filePath: '${dir.path}${Platform.pathSeparator}没了.mp3'),
      ]);
      final g = groups.single;
      expect(g.doneCount, 3);
      expect(g.usageBytes, 30);
    });

    test('a vanished file counts as zero, never throws', () {
      final gone = '${dir.path}${Platform.pathSeparator}不存在.mp3';
      final g = groupDownloads([
        task('1', '甲', '专辑', state: DownloadState.done, filePath: gone),
      ]).single;
      expect(g.usageBytes, 0);
    });
  });
}
