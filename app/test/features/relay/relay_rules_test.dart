// 跨设备播放接力里不碰 IO 的规则（relay_rules.dart，design.md §21.4）：哪些记录
// 还可以接力、「正在播放」的时间窗、从哪一刻接着播、界面上的说法。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/models/now_playing.dart';
import 'package:yinxia/features/relay/relay_rules.dart';

const _minute = Duration.millisecondsPerMinute;
const _day = Duration.millisecondsPerDay;

NowPlaying _item({
  String deviceId = 'dev-b',
  bool mine = false,
  bool hidden = false,
  String? trackId = 't1',
  bool playing = false,
  int positionMs = 30000,
  int durationMs = 200000,
  int ratePermille = 1000,
  int capturedAt = 0,
  String name = '手机',
  String trackTitle = '歌',
  String trackArtist = '手',
}) =>
    NowPlaying(
      deviceId: deviceId,
      mine: mine,
      hidden: hidden,
      name: name,
      trackId: trackId,
      trackTitle: trackTitle,
      trackArtist: trackArtist,
      positionMs: positionMs,
      playing: playing,
      ratePermille: ratePermille,
      durationMs: durationMs,
      capturedAt: capturedAt,
    );

void main() {
  group('跨设备播放接力的规则', () {
    test('「正在播放」的时间窗 = 同步间隔 + 10 分钟，夹在 10–70 分钟', () {
      expect(relayFreshWindow(0), const Duration(minutes: 10));
      expect(relayFreshWindow(5), const Duration(minutes: 15));
      expect(relayFreshWindow(60), const Duration(minutes: 70));
      expect(relayFreshWindow(120), const Duration(minutes: 70));
    });

    test('上报的队列从当前这首起绕一圈，最多 20 首', () {
      expect(relayQueueFrom(['a', 'b', 'c'], 'c'), ['c', 'a', 'b']);
      expect(relayQueueFrom(['a', 'b', 'c'], 'a'), ['a', 'b', 'c']);
      expect(relayQueueFrom(['a', 'b', 'c'], null), ['a', 'b', 'c'],
          reason: '没在播库里的曲：顺序照旧');
      expect(relayQueueFrom(['a', 'b', 'c'], 'zzz'), ['a', 'b', 'c'],
          reason: '当前曲不在队列里：顺序照旧');
      final long = List.generate(30, (i) => 't$i');
      final cut = relayQueueFrom(long, 't25');
      expect(cut, hasLength(kRelayQueueMax));
      expect(cut.first, 't25');
      expect(cut.last, 't14', reason: 't25..t29 之后接着绕回 t0，凑满 20 首');
      expect(relayQueueFrom(long, 't25', max: 3), ['t25', 't26', 't27']);
    });

    test('可以接力的设备：本机的、隐藏的、库里没有这首的、太老的都不算；在播的排前面', () {
      const now = 10 * _day;
      final fresh = relayFreshWindow(5);
      final items = [
        _item(deviceId: 'old', capturedAt: now - 8 * _day),
        _item(deviceId: 'hidden', hidden: true),
        _item(deviceId: 'missing', trackId: null),
        _item(deviceId: 'mine', mine: true),
        _item(
            deviceId: 'edge',
            playing: true,
            capturedAt: now - fresh.inMilliseconds),
        _item(
            deviceId: 'stale',
            playing: true,
            capturedAt: now - fresh.inMilliseconds - 1),
        _item(deviceId: 'paused-new', capturedAt: now - 3 * _minute),
        _item(deviceId: 'live', playing: true, capturedAt: now - 1000),
        _item(deviceId: 'paused-old', capturedAt: now - 60 * _minute),
      ];
      final offers = relayOffers(items, nowMs: now, freshWindow: fresh);
      expect(offers.map((o) => o.deviceId),
          ['live', 'edge', 'paused-new', 'stale', 'paused-old']);
      expect(offers.map((o) => o.active), [true, true, false, false, false],
          reason: 'stale 报的还是在播，但过了时间窗：只当「上次播放到」');
      // 刚好 7 天：还算。
      expect(
        relayOffers([_item(capturedAt: now - kRelayOfferAge.inMilliseconds)],
            nowMs: now, freshWindow: fresh),
        hasLength(1),
      );
    });

    test('起点：在播的按倍速外推到此刻、不出时长；没在播的停在上报的位置', () {
      final item = _item(
          positionMs: 30000,
          durationMs: 200000,
          ratePermille: 1500,
          capturedAt: 1000);
      expect(relayStartPositionMs(item, nowMs: 21000, active: true), 60000,
          reason: '过了 20 秒，1.5 倍速 → 30 秒');
      expect(relayStartPositionMs(item, nowMs: 21000, active: false), 30000);
      expect(
          relayStartPositionMs(item, nowMs: 1000 + 60 * _minute, active: true),
          200000,
          reason: '外推超过了时长：夹回时长（跳不跳下一首另算）');
      expect(relayStartPositionMs(item, nowMs: 0, active: true), 30000,
          reason: '对方的时钟比本机快：不倒退');
      expect(
          relayStartPositionMs(
              _item(positionMs: 10, durationMs: 0, capturedAt: 0),
              nowMs: 5000,
              active: true),
          5010,
          reason: '时长还不知道：不夹');
    });

    test('对方那一首已经放到结尾：从队列里的下一首开头播；没有下一首就这首从头', () {
      expect(
        relayTakeoverTarget(
            trackId: 'a',
            startPositionMs: 150000,
            durationMs: 200000,
            queueIds: ['a', 'b']),
        (trackId: 'a', positionMs: 150000),
      );
      expect(
        relayTakeoverTarget(
            trackId: 'a',
            startPositionMs: 198500,
            durationMs: 200000,
            queueIds: ['a', 'b']),
        (trackId: 'b', positionMs: 0),
        reason: '离结尾不到 2 秒',
      );
      expect(
        relayTakeoverTarget(
            trackId: 'b',
            startPositionMs: 200000,
            durationMs: 200000,
            queueIds: ['a', 'b']),
        (trackId: 'b', positionMs: 0),
        reason: '已经是队列最后一首：这首从头',
      );
      expect(
        relayTakeoverTarget(
            trackId: 'a',
            startPositionMs: 198500,
            durationMs: 0,
            queueIds: ['a', 'b']),
        (trackId: 'a', positionMs: 198500),
        reason: '时长不知道就不管结尾规则',
      );
    });

    test('界面上的说法', () {
      const now = 1000000;
      expect(relayAgo(now - 30 * 1000, now), '刚刚');
      expect(relayAgo(now - 5 * _minute, now), '5 分钟前');
      expect(relayAgo(now - 3 * 60 * _minute, now), '3 小时前');
      expect(relayAgo(now - 2 * _day, now), '2 天前');
      expect(relayAgo(now + 5000, now), '刚刚', reason: '对方时钟快了');

      expect(relayMmss(0), '00:00');
      expect(relayMmss(65000), '01:05');
      expect(relayMmss(3723000), '62:03');
      expect(relayMmss(-5), '00:00');

      expect(relayStatusLine(_item(), nowMs: now, active: true), '正在播放');
      expect(
        relayStatusLine(_item(positionMs: 30000, capturedAt: now - 5 * _minute),
            nowMs: now, active: false),
        '5 分钟前播放到 00:30',
      );

      expect(relayDeviceName(_item(name: '')), '另一台设备');
      expect(relayDeviceName(_item(name: '  ')), '另一台设备');
      expect(relayDeviceName(_item(name: ' 手机 ')), '手机');

      expect(relayNotice(_item()), '「手机」正在播放 歌——可以在播放栏里点接力，在这台设备上继续');
      expect(relayNotice(_item(trackTitle: '', trackArtist: '')),
          '「手机」正在播放 一首曲目——可以在播放栏里点接力，在这台设备上继续');
    });

    test('一行记录从 nowplaying.list 的 JSON 读出来', () {
      final item = NowPlaying.fromJson({
        'deviceId': 'dev-b',
        'mine': false,
        'hidden': true,
        'name': '手机',
        'trackId': null,
        'track': {'title': '歌', 'artist': '手'},
        'positionMs': 1200,
        'playing': true,
        'ratePermille': 1500,
        'durationMs': 200000,
        'capturedAt': 42,
      });
      expect(item.deviceId, 'dev-b');
      expect(item.hidden, isTrue);
      expect(item.mine, isFalse);
      expect(item.trackId, isNull);
      expect(item.trackLabel, '歌 - 手');
      expect(item.positionMs, 1200);
      expect(item.playing, isTrue);
      expect(item.ratePermille, 1500);
      expect(item.capturedAt, 42);
      // 缺的字段有缺省值。
      final sparse = NowPlaying.fromJson(const {'deviceId': 'x'});
      expect(sparse.ratePermille, 1000);
      expect(sparse.trackLabel, '');
    });
  });
}
