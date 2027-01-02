// 在线搜歌红心收藏（方案 1）与音乐库同曲去重单元测试。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/downloads/aggregator_models.dart';
import 'package:yinxia/features/playlist/online_favorites.dart';

Track _fakeTrack({
  required String id,
  required String title,
  String artist = '',
  int durationMs = 0,
}) =>
    Track.fromJson({
      'id': id,
      'rootId': 'r1',
      'path': '$id.flac',
      'title': title,
      'artist': artist,
      'durationMs': durationMs,
    });

void main() {
  test('isSameSongRecording 严格校验歌名/歌手/时长±4s并过滤版本关键词', () {
    expect(
      isSameSongRecording(
        titleA: '晴天',
        artistA: '周杰伦',
        durationSecA: 269,
        titleB: '晴天',
        artistB: '周杰伦',
        durationSecB: 272,
      ),
      isTrue,
    );

    // 时长差超过 4 秒视为不同版本。
    expect(
      isSameSongRecording(
        titleA: '晴天',
        artistA: '周杰伦',
        durationSecA: 269,
        titleB: '晴天',
        artistB: '周杰伦',
        durationSecB: 280,
      ),
      isFalse,
    );

    // 一边带 Live 标记一边不带，拒绝误并。
    expect(
      isSameSongRecording(
        titleA: '晴天',
        artistA: '周杰伦',
        durationSecA: 269,
        titleB: '晴天 (Live)',
        artistB: '周杰伦',
        durationSecB: 270,
      ),
      isFalse,
    );
  });

  test('OnlineFavoritesNotifier toggle 与 JSON 往返持久化', () async {
    String stored = '';
    final notifier = OnlineFavoritesNotifier(
      initial: const [],
      persist: (json) async => stored = json,
    );
    const agg = AggregatorTrack(
      source: AggregatorSource.netease,
      id: '123',
      title: '红豆',
      artist: '王菲',
      durationSec: 256,
    );

    final added = await notifier.toggle(agg);
    expect(added, isTrue);
    expect(notifier.containsTrack(agg), isTrue);

    final decoded = decodeOnlineFavorites(stored);
    expect(decoded.length, 1);
    expect(decoded.first.uniqueKey, 'netease:123');
    expect(decoded.first.title, '红豆');

    final removed = await notifier.toggle(agg);
    expect(removed, isFalse);
    expect(notifier.containsTrack(agg), isFalse);
    expect(decodeOnlineFavorites(stored), isEmpty);
  });

  test('findMatchingLibraryTrack 准确匹配音乐库中同一首歌', () {
    const agg = AggregatorTrack(
      source: AggregatorSource.qq,
      id: 'mid-1',
      title: '暗涌',
      artist: '王菲',
      durationSec: 260,
    );
    final match = findMatchingLibraryTrack(agg, [
      _fakeTrack(
        id: 't-live',
        title: '暗涌 (Live)',
        artist: '王菲',
        durationMs: 260000,
      ),
      _fakeTrack(
        id: 't-orig',
        title: '暗涌',
        artist: '王菲',
        durationMs: 262000,
      ),
    ]);
    expect(match?.id, 't-orig');
  });
}
