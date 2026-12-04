// album_export.dart：FR-3.8 导出的拷贝规则（桌面目标，真文件）。
// Android 那条 MediaStore 路线在原生里，这里只测 Dart 侧的账怎么记。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/models/download.dart';
import 'package:yinxia/features/downloads/album_export.dart';
import 'package:yinxia/features/downloads/album_groups.dart';
import 'package:yinxia/features/downloads/saved_downloads.dart';

import 'album_groups_test.dart' show task;

void main() {
  late Directory tmp;
  late Directory src;
  late Directory out;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('yinxia_export_test_');
    src = Directory('${tmp.path}/src')..createSync();
    out = Directory('${tmp.path}/out')..createSync();
  });
  tearDown(() {
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // 句柄偶尔没松开，systemTemp 自己会清。
    }
  });

  String write(String name, String content) {
    final f = File('${src.path}${Platform.pathSeparator}$name')
      ..writeAsStringSync(content);
    return f.path;
  }

  String outPath(List<String> parts) =>
      [out.path, ...parts].join(Platform.pathSeparator);

  test('只拷已完成的，放进 艺术家/专辑，sidecar 跟着走', () async {
    final a = write('a.mp3', 'aaaa');
    File('$a.license.json').writeAsStringSync('{}');
    final b = write('b.mp3', 'bb');
    final album = DownloadAlbum(artist: 'Artist', album: 'Album', tasks: [
      task('1', 'Artist', 'Album', state: DownloadState.done, filePath: a),
      task('2', 'Artist', 'Album', state: DownloadState.done, filePath: b),
      task('3', 'Artist', 'Album', state: DownloadState.running),
    ]);

    final r = await exportAlbum(album, DirectoryExportTarget(out.path));
    expect(r.exported, 2);
    expect(r.skipped, 0);
    expect(r.failed, 0);
    expect(
        File(outPath(['Artist', 'Album', 'a.mp3'])).readAsStringSync(), 'aaaa');
    expect(
        File(outPath(['Artist', 'Album', 'a.mp3.license.json'])).existsSync(),
        isTrue);
    expect(File(outPath(['Artist', 'Album', 'b.mp3'])).existsSync(), isTrue);
    // 复制不是移动：下载页和库里的记录还指着原文件。
    expect(File(a).existsSync(), isTrue);
    // 没有残留的 .part。
    expect(
        Directory(outPath(['Artist', 'Album']))
            .listSync()
            .where((e) => e.path.endsWith('.part')),
        isEmpty);
  });

  test('重复导出：同名同大小跳过，大小不同的覆盖', () async {
    final a = write('a.mp3', 'aaaa');
    final album = DownloadAlbum(artist: 'X', album: 'Y', tasks: [
      task('1', 'X', 'Y', state: DownloadState.done, filePath: a),
    ]);
    final target = DirectoryExportTarget(out.path);
    expect((await exportAlbum(album, target)).exported, 1);
    final again = await exportAlbum(album, target);
    expect(again.exported, 0);
    expect(again.skipped, 1);

    // 上次拷到一半的坏文件（大小对不上）不能被当成已存在。
    File(outPath(['X', 'Y', 'a.mp3'])).writeAsStringSync('a');
    final fixed = await exportAlbum(album, target);
    expect(fixed.exported, 1);
    expect(File(outPath(['X', 'Y', 'a.mp3'])).readAsStringSync(), 'aaaa');
  });

  test('源文件不在了：记失败，其余照拷', () async {
    final b = write('b.mp3', 'bb');
    final album = DownloadAlbum(artist: '', album: '', tasks: [
      task('1', '', '',
          state: DownloadState.done, filePath: '${src.path}/gone.mp3'),
      task('2', '', '', state: DownloadState.done, filePath: b),
    ]);
    final r = await exportAlbum(album, DirectoryExportTarget(out.path));
    expect(r.exported, 1);
    expect(r.failed, 1);
    expect(r.firstError, contains('源文件不在了'));
    // 空的艺术家/专辑走兜底名（和下载落盘的兜底一致）。
    expect(File(outPath(['未知艺术家', '未知专辑', 'b.mp3'])).existsSync(), isTrue);
  });

  test('已保存的曲目走同一条链路：分目录、文件不在了记失败、重复导出跳过', () async {
    final a = write('a.mp3', 'aaaa');
    SavedDownload item(String id, String path, {String artist = 'X'}) =>
        SavedDownload(
          trackId: id,
          rootId: 'r',
          title: id,
          artist: artist,
          album: 'Y',
          path: path,
          bytes: 4,
          savedAt: 0,
        );
    final target = DirectoryExportTarget(out.path);

    final r = await exportSavedDownloads(
        [item('a', a), item('gone', '${src.path}/gone.mp3')], target);
    expect(r.exported, 1);
    expect(r.failed, 1);
    expect(r.firstError, contains('源文件不在了'));
    expect(File(outPath(['X', 'Y', 'a.mp3'])).readAsStringSync(), 'aaaa');

    final again = await exportSavedDownloads([item('a', a)], target);
    expect(again.exported, 0);
    expect(again.skipped, 1);

    // 空艺术家走兜底目录名。
    await exportSavedDownloads([item('b', a, artist: '')], target);
    expect(File(outPath(['未知艺术家', 'Y', 'a.mp3'])).existsSync(), isTrue);
  });

  test('safePathSegment：非法字符换掉，尾部点和空格去掉，空名兜底', () {
    expect(safePathSegment('AC/DC', 'x'), 'AC_DC');
    expect(safePathSegment('What? <Live>', 'x'), 'What_ _Live_');
    expect(safePathSegment('Vol. 2...', 'x'), 'Vol. 2');
    expect(safePathSegment('  ', 'x'), 'x');
    expect(safePathSegment('..', 'x'), 'x');
  });
}
