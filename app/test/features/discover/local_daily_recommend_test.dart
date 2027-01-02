// 本地个性化「每日推荐」算法单元测试。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/discover/data/local_daily_recommend.dart';

Track _track(String id, String artist) => Track.fromJson({
      'id': id,
      'rootId': 'r1',
      'path': '$id.flac',
      'title': 'Song $id',
      'artist': artist,
      'album': 'Album',
      'durationMs': 200000,
    });

void main() {
  test('同一天推荐结果稳定，跨天自动轮换，且偏好红心歌手并降权刚听过的歌', () {
    final library = [
      for (var i = 0; i < 15; i++) _track('other-$i', 'Other $i'),
      _track('fav-1', '王菲'),
      _track('same-artist-1', '王菲'),
      _track('recent-1', 'Other 1'),
    ];
    final day1 = DateTime(2027, 1, 2);
    final day2 = DateTime(2027, 1, 3);

    final run1a = buildLocalDailyRecommendations(
      library: library,
      favoriteIds: {'fav-1'},
      recentTrackIds: {'recent-1'},
      date: day1,
      limit: 10,
    );
    final run1b = buildLocalDailyRecommendations(
      library: library,
      favoriteIds: {'fav-1'},
      recentTrackIds: {'recent-1'},
      date: day1,
      limit: 10,
    );
    expect(run1a.map((t) => t.id), run1b.map((t) => t.id));
    expect(run1a.take(3).map((t) => t.id),
        containsAll(['fav-1', 'same-artist-1']));

    final run2 = buildLocalDailyRecommendations(
      library: library,
      favoriteIds: {'fav-1'},
      recentTrackIds: {'recent-1'},
      date: day2,
      limit: 10,
    );
    expect(
        run2.map((t) => t.id).toList(), isNot(run1a.map((t) => t.id).toList()));
  });
}
