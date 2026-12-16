// 跨设备播放接力（design.md §21）里不碰 IO 的那部分：一条记录还算不算「此刻在
// 播」、哪些设备可以接力、从哪里接着播、界面上怎么说。
//
// 记录是轮询来的（随每轮同步走），不是实时的：别的设备看到的「本机在播什么」
// 至少晚一轮同步，所以这里一律按上报时刻外推，并给「正在播放」一个时间窗——
// 那台设备被系统杀掉、来不及报「停了」的时候，窗口过了就自动降成「上次播放到」。
library;

import 'dart:math' as math;

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/now_playing.dart';

/// 还可以接力的记录最老多久（design.md §21.4）：再老的只是历史上的某一刻，没人
/// 想从那儿接着听。
const kRelayOfferAge = Duration(days: 7);

/// 本机上报时队列里最多带多少首（和核心 now_playing.queue 的上限一致，§21.2）。
const kRelayQueueMax = 20;

/// 离结尾不到这么多毫秒就算「那一首已经放完了」，接力从下一首的开头播。
const kRelayNearEndMs = 2000;

/// 「正在播放」的记录超过这个岁数就只当「上次播放到」。别的设备的新记录要等
/// 一轮同步才到，所以窗口是「同步间隔 + 10 分钟」，夹在 10–70 分钟之间（§13.1）。
Duration relayFreshWindow(int autoSyncMinutes) =>
    Duration(minutes: (autoSyncMinutes + 10).clamp(10, 70));

/// 本机上报时带的队列：从当前这首起、按队列顺序绕一圈，最多 [max] 首。别的设备
/// 接力时「下一首」和本机看到的一致，当前曲也一定在队列里。
List<String> relayQueueFrom(List<String> queueIds, String? currentId,
    {int max = kRelayQueueMax}) {
  final start = currentId == null ? -1 : queueIds.indexOf(currentId);
  final rotated = start <= 0
      ? queueIds
      : [...queueIds.skip(start), ...queueIds.take(start)];
  return rotated.length > max ? rotated.sublist(0, max) : List.of(rotated);
}

/// 那台设备此刻还在不在播：上报时在播，而且记录还在时间窗之内。
bool relayIsActive(NowPlaying item,
        {required int nowMs, required Duration freshWindow}) =>
    item.playing && nowMs - item.capturedAt <= freshWindow.inMilliseconds;

/// 一条可以接力的记录（别的设备的）。[active] = 那台设备此刻还在播。
class RelayOffer {
  const RelayOffer({required this.device, required this.active});

  final NowPlaying device;
  final bool active;

  String get deviceId => device.deviceId;
}

/// 别的设备里可以接力的那些：本机库里有这首、[kRelayOfferAge] 之内上报过、没被
/// 隐藏。正在播放的排前面，其余按上报时刻新的在前。
List<RelayOffer> relayOffers(Iterable<NowPlaying> items,
    {required int nowMs, required Duration freshWindow}) {
  final offers = <RelayOffer>[];
  for (final item in items) {
    if (item.mine || item.hidden || item.trackId == null) continue;
    if (item.capturedAt < nowMs - kRelayOfferAge.inMilliseconds) continue;
    offers.add(RelayOffer(
        device: item,
        active: relayIsActive(item, nowMs: nowMs, freshWindow: freshWindow)));
  }
  offers.sort((a, b) {
    if (a.active != b.active) return a.active ? -1 : 1;
    return b.device.capturedAt.compareTo(a.device.capturedAt);
  });
  return offers;
}

/// 从哪里接着播。还在播的按倍速外推到「现在」；超出了时长就夹回时长（该不该
/// 跳到下一首见 [relayTakeoverTarget]）。两台设备的时钟不准只会让起点偏一点，
/// 不会出错。
int relayStartPositionMs(NowPlaying item,
    {required int nowMs, required bool active}) {
  final elapsed = active
      ? math.max(0, nowMs - item.capturedAt) * item.ratePermille ~/ 1000
      : 0;
  final start = item.positionMs + elapsed;
  if (item.durationMs > 0 && start > item.durationMs) return item.durationMs;
  return math.max(0, start);
}

/// 接力落在哪一首、哪一刻。那一首在别的设备上已经放到结尾（算上外推，离结束
/// 不到 [kRelayNearEndMs]）就从队列里的下一首开头播；队列里没有下一首就还是
/// 这首、从头播。[queueIds] 是解析过后的队列，当前曲排第一。
({String trackId, int positionMs}) relayTakeoverTarget({
  required String trackId,
  required int startPositionMs,
  required int durationMs,
  required List<String> queueIds,
}) {
  final ended =
      durationMs > 0 && startPositionMs >= durationMs - kRelayNearEndMs;
  if (!ended) return (trackId: trackId, positionMs: startPositionMs);
  final index = queueIds.indexOf(trackId);
  final next =
      index >= 0 && index + 1 < queueIds.length ? queueIds[index + 1] : trackId;
  return (trackId: next, positionMs: 0);
}

/// 「刚刚 / 5 分钟前 / 3 小时前 / 2 天前」。
String relayAgo(int capturedAt, int nowMs) {
  final minutes =
      math.max(0, nowMs - capturedAt) ~/ Duration.millisecondsPerMinute;
  if (minutes < 1) return yxTr('刚刚');
  if (minutes < 60) return yxTr('{n} 分钟前', {'n': minutes});
  final hours = minutes ~/ 60;
  if (hours < 24) return yxTr('{n} 小时前', {'n': hours});
  return yxTr('{n} 天前', {'n': hours ~/ 24});
}

/// 「03:12」。
String relayMmss(int positionMs) {
  final s = math.max(0, positionMs) ~/ Duration.millisecondsPerSecond;
  final minutes = (s ~/ 60).toString().padLeft(2, '0');
  return '$minutes:${(s % 60).toString().padLeft(2, '0')}';
}

/// 设备那一行的第二句话：「正在播放」或者「2 小时前播放到 03:12」。
String relayStatusLine(NowPlaying item,
    {required int nowMs, required bool active}) {
  if (active) return yxTr('正在播放');
  return yxTr('{ago}播放到 {time}', {
    'ago': relayAgo(item.capturedAt, nowMs),
    'time': relayMmss(item.positionMs),
  });
}

/// 设备在设置里没起过名字、对方也没给时的叫法。
String relayDeviceName(NowPlaying item) =>
    item.name.trim().isEmpty ? yxTr('另一台设备') : item.name.trim();

/// 本机没在播的时候，别的设备开始播了，提示用的那句话。
String relayNotice(NowPlaying item) => yxTr(
      '「{device}」正在播放 {title}——可以在播放栏里点接力，在这台设备上继续',
      {
        'device': relayDeviceName(item),
        'title': item.trackTitle.isEmpty ? yxTr('一首曲目') : item.trackTitle,
      },
    );
