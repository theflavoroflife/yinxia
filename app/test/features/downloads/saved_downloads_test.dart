// saved_downloads.dart：唱盘页下载的账本——读、写、销账、落盘和坏文件。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/downloads/saved_downloads.dart';

void main() {
  late Directory tmp;
  late File file;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('yinxia_saved_test_');
    file = File('${tmp.path}${Platform.pathSeparator}data'
        '${Platform.pathSeparator}saved-downloads.json');
  });
  tearDown(() {
    try {
      tmp.deleteSync(recursive: true);
    } on FileSystemException {
      // 句柄偶尔没松开，systemTemp 自己会清。
    }
  });

  SavedDownload item(String id, {String path = 'x.mp3', int bytes = 3}) =>
      SavedDownload(
        trackId: id,
        rootId: 'r',
        title: '歌 $id',
        artist: '甲',
        album: '乙',
        path: path,
        bytes: bytes,
        savedAt: 5,
      );

  test('空账本：读出来是空的，销不存在的账不落盘', () async {
    final store = SavedDownloadStore(() async => file);
    expect(await store.all(), isEmpty);
    expect(await store.find('a'), isNull);
    expect(await store.remove('a'), isFalse);
    expect(file.existsSync(), isFalse);
  });

  test('记了读得回，同一曲目只留最新一笔，最近存的在前', () async {
    final store = SavedDownloadStore(() async => file);
    await store.put(item('a', path: 'one.mp3'));
    await store.put(item('b'));
    await store.put(item('a', path: 'two.mp3', bytes: 9));

    expect((await store.all()).map((e) => e.trackId), ['a', 'b']);
    final latest = (await store.find('a'))!;
    expect(latest.path, 'two.mp3');
    expect(latest.bytes, 9);
    expect(latest.title, '歌 a');
  });

  test('落盘后新开的账本读得回来，销账也落盘', () async {
    await SavedDownloadStore(() async => file).put(item('a'));
    final again = SavedDownloadStore(() async => file);
    expect((await again.find('a'))!.path, 'x.mp3');

    expect(await again.remove('a'), isTrue);
    expect(await again.remove('a'), isFalse);
    expect(await SavedDownloadStore(() async => file).all(), isEmpty);
  });

  test('连着记二十笔不互相覆盖', () async {
    final store = SavedDownloadStore(() async => file);
    await Future.wait([for (var i = 0; i < 20; i++) store.put(item('$i'))]);
    expect((await store.all()).length, 20);
    expect(
        (jsonDecode(file.readAsStringSync()) as Map)['items'], hasLength(20));
  });

  test('文件写坏了当空账本，下次写盘修回来', () async {
    file.parent.createSync(recursive: true);
    file.writeAsStringSync('{ 不是 json');
    final store = SavedDownloadStore(() async => file);
    expect(await store.all(), isEmpty);

    await store.put(item('a'));
    expect((jsonDecode(file.readAsStringSync()) as Map)['items'], hasLength(1));
  });

  test('条目缺字段 / 混进别的类型走兜底，不让整本账读不出来', () async {
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(jsonEncode({
      'items': [
        {'trackId': 'a'},
        '垃圾',
      ],
    }));
    final all = await SavedDownloadStore(() async => file).all();
    expect(all.single.trackId, 'a');
    expect(all.single.path, isEmpty);
    expect(all.single.exists, isFalse);
  });

  // design.md §20.5：iOS 重装后容器换目录名。
  test('rebasePaths：只改旧容器之下的路径，改完落盘，别的条目原样', () async {
    const oldHome = '/var/mobile/Containers/Data/Application/OLD';
    const newHome = '/var/mobile/Containers/Data/Application/NEW';
    final store = SavedDownloadStore(() async => file);
    await store.put(item('a', path: '$oldHome/Documents/Music/Yinxia/a.mp3'));
    await store.put(item('b', path: '/private/var/mobile/Media/b.mp3'));

    expect(await store.rebasePaths(oldHome, newHome), 1);
    final moved = (await store.find('a'))!;
    expect(moved.path, '$newHome/Documents/Music/Yinxia/a.mp3');
    expect(moved.title, '歌 a'); // 其余字段不动
    expect((await store.find('b'))!.path, '/private/var/mobile/Media/b.mp3');
    final stored = jsonDecode(file.readAsStringSync()) as Map;
    expect((stored['items'] as List).map((e) => e['path'] as String),
        contains('$newHome/Documents/Music/Yinxia/a.mp3'));

    // 再搬一次没有可搬的：不写盘。
    final before = file.lastModifiedSync();
    expect(await store.rebasePaths(oldHome, newHome), 0);
    expect(file.lastModifiedSync(), before);
  });
}
