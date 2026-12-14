// design.md §23.2「服务对三个方法的返回值动手脚」。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/features/webservice/web_sanitizers.dart';

void main() {
  const coverBase = 'http://192.168.1.5:8730/api/cover';

  Map<String, dynamic> sanitize(String method,
          {Map<String, dynamic> args = const {},
          Map<String, dynamic> data = const {}}) =>
      sanitizeCoreResult(
        method: method,
        args: args,
        data: data,
        appVersion: '1.2.3',
        coverBase: Uri.parse(coverBase),
      );

  test('app.info 只留 name，版本号是 App 的', () {
    final out = sanitize(CoreMethods.appInfo, data: {
      'name': 'yinxia',
      'abiVersion': 3,
      'dataDir': 'C:/Users/someone/AppData/Roaming/Yinxia',
      'dbPath': 'C:/Users/someone/AppData/Roaming/Yinxia/yinxia.db',
    });
    expect(out, {'name': 'yinxia', 'version': '1.2.3'});
  });

  test('library.roots 去掉每个目录的 path，别的字段原样', () {
    final out = sanitize(CoreMethods.libraryRoots, data: {
      'items': [
        {'id': 'r1', 'path': 'D:/Music', 'enabled': true, 'count': 3},
        {'id': 'r2', 'path': 'N:/Flac', 'enabled': false},
      ],
    });
    expect(out['items'], [
      {'id': 'r1', 'enabled': true, 'count': 3},
      {'id': 'r2', 'enabled': false},
    ]);
  });

  test('cover.get 的 path 换成 /api/cover 的完整地址', () {
    final byTrack = sanitize(CoreMethods.coverGet,
        args: {'trackId': 't1'}, data: {'path': 'C:/data/covers/t1.jpg'});
    expect(byTrack['path'], '$coverBase?trackId=t1');

    final withPx = sanitize(CoreMethods.coverGet,
        args: {'trackId': 't1', 'px': 160},
        data: {'path': 'C:/data/covers/t1.jpg'});
    expect(withPx['path'], '$coverBase?trackId=t1&px=160');

    final byCover = sanitize(CoreMethods.coverGet,
        args: {'coverId': 'c9', 'px': 0},
        data: {'path': 'C:/data/covers/c9.jpg'});
    expect(byCover['path'], '$coverBase?coverId=c9');
  });

  test('没有封面时 path 还是 null；别的方法原样回', () {
    final none = sanitize(CoreMethods.coverGet,
        args: {'trackId': 't1'}, data: {'path': null});
    expect(none, {'path': null});

    final data = {
      'total': 1,
      'items': [
        {'id': 't1', 'path': 'a/b.mp3'}
      ]
    };
    expect(sanitize(CoreMethods.libraryTracksQuery, data: data), same(data));
  });
}
