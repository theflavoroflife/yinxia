import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/cloud/cloud_library_store.dart';
import 'package:yinxia/core/pinyin.dart';

void main() {
  group('Dart 拼音搜索（与 C++ 核心同源一致）', () {
    test('全拼、首字母简拼、混拼、繁体、多音字与 v/u 兼容', () {
      expect(matchesPinyinToken('笑忘书', 'xiaowangshu'), isTrue);
      expect(matchesPinyinToken('笑忘书', 'xws'), isTrue);
      expect(matchesPinyinToken('笑忘书', 'xiaowangsh'), isTrue);
      expect(matchesPinyinToken('笑忘书', 'xwshu'), isTrue);
      expect(matchesPinyinToken('笑忘書', 'xws'), isTrue);
      expect(matchesPinyinToken('王菲', 'wf'), isTrue);
      expect(matchesPinyinToken('王菲', 'wangfei'), isTrue);
      expect(matchesPinyinToken('周杰伦', 'ZJL'), isTrue);

      // 多音字与 v/u
      expect(matchesPinyinToken('飞儿乐团', 'feieryuetuan'), isTrue);
      expect(matchesPinyinToken('飞儿乐团', 'feyt'), isTrue);
      expect(matchesPinyinToken('重来', 'chonglai'), isTrue);
      expect(matchesPinyinToken('还在流浪', 'hzll'), isTrue);
      expect(matchesPinyinToken('绿色', 'lvse'), isTrue);
      expect(matchesPinyinToken('绿色', 'luse'), isTrue);

      // 中英混排
      expect(matchesPinyinToken('暗涌 MTV版', 'aymtv'), isTrue);

      // 负例：不跨字乱跳
      expect(matchesPinyinToken('笑忘书', 'xs'), isFalse);
      expect(matchesPinyinToken('笑忘书', 'qingtian'), isFalse);

      // 跨字段多词匹配
      expect(matchesSearchFields(['笑忘书', '王菲', '寓言'], 'wf xws'), isTrue);
      expect(matchesSearchFields(['笑忘书', '王菲', '寓言'], '王菲 xws'), isTrue);
      expect(matchesSearchFields(['笑忘书', '王菲', '寓言'], 'zjl xws'), isFalse);
    });

    test('Web 端 CloudLibraryStore 的曲目/专辑/艺术家查询支持拼音搜索', () {
      final store = CloudLibraryStore(deviceId: 'web-1');
      store.loadCatalog({
        'version': 1,
        'updatedAt': 1000,
        'roots': [
          {
            'id': 'r1',
            'kind': 'gdrive',
            'path': 'gdrive://folder/music',
            'displayName': 'music',
            'locator': 'music',
            'lastScanAt': 1000,
          },
        ],
        'tracks': [
          {
            'id': 't1',
            'rootId': 'r1',
            'path': '王菲/笑忘书.flac',
            'locator': 'f1',
            'title': '笑忘书',
            'artist': '王菲',
            'album': '寓言',
            'albumArtist': '王菲',
            'durationMs': 269000,
            'size': 1000,
            'mtime': 1000,
          },
          {
            'id': 't2',
            'rootId': 'r1',
            'path': '周杰伦/晴天.flac',
            'locator': 'f2',
            'title': '晴天',
            'artist': '周杰伦',
            'album': '叶惠美',
            'albumArtist': '周杰伦',
            'durationMs': 269000,
            'size': 1000,
            'mtime': 1000,
          },
        ],
      });

      final r1 = store.queryTracks({
        'filter': {'search': 'xws'},
      });
      expect(r1['total'], 1);
      expect((r1['items'] as List).single['title'], '笑忘书');

      final r2 = store.queryTracks({
        'filter': {'search': 'zjl qt'},
      });
      expect(r2['total'], 1);
      expect((r2['items'] as List).single['title'], '晴天');

      final albums = store.queryAlbums({
        'filter': {'search': 'yhm'},
      });
      expect(albums['total'], 1);
      expect((albums['items'] as List).single['album'], '叶惠美');

      final artists = store.queryArtists({
        'filter': {'search': 'wangfei'},
      });
      expect(artists['total'], 1);
      expect((artists['items'] as List).single['artist'], '王菲');
    });
  });
}
