// 跨设备播放接力（design.md §21.3）要碰核心的五个调用。抽成接口只为用例能换成
// 记账的假实现；真实现是 MailboxRepository（接力随投递箱的设备卡片走，方法放在
// 那个文件里）。
import '../../../core/models/now_playing.dart';

abstract interface class RelayStore {
  /// 写本机那一行。返回这一行有没有写进去（曲目在本机库里已经没有时 false）。
  ///
  /// [trackId] 为 null = 本机现在没在播库里的曲（试听在线曲、队列清空）：只把
  /// 原来那一行标成「没在播」，曲目 / 进度 / 队列留着；本机还没有行时什么都不做。
  /// [queueIds] 给了才重建队列，没给沿用原来那份；[ratePermille] / [durationMs]
  /// 没给同理。
  Future<bool> setNowPlaying({
    String? trackId,
    required int positionMs,
    required bool playing,
    int? ratePermille,
    int? durationMs,
    List<String>? queueIds,
  });

  /// 本机那一行（卡片里 `nowPlaying` 的那个对象）；没有 = null。
  Future<Map<String, dynamic>?> ownNowPlaying();

  /// 把某台设备卡片里的记录落进它的行。[record] 为 null = 它不再上报，删行。
  Future<void> mergeNowPlaying(String deviceId,
      {String? name, Map<String, dynamic>? record});

  /// 全部设备的行，外加核心的同步时钟「现在」。
  Future<({int now, List<NowPlaying> items})> listNowPlaying();

  /// 某台设备的当前曲和队列对到本机库的曲目 id（当前曲排第一）；它的当前曲本机
  /// 没有时 trackId 为 null，整条接力不了。
  Future<({String? trackId, List<String> queueIds})> resolveNowPlaying(
      String deviceId);
}
