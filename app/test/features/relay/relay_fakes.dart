// 接力用例共用的假数据层：一个记下调用的 RelayStore、一台「别的设备」的记录。
// 真核心那一半（nowplaying.* 的五个调用）在 features/sync/mailbox_repository_test
// 里验。
import 'package:yinxia/core/models/now_playing.dart';
import 'package:yinxia/features/relay/data/relay_store.dart';

/// 一台别的设备（「手机」）的记录：正在播它库里的「歌 - 手」，时长 200 秒。
/// [capturedAt] 要用例自己给（和 [FakeRelayStore.now] 比）。
NowPlaying relayPeer({
  String deviceId = 'dev-b',
  bool hidden = false,
  String? trackId = 'a',
  bool playing = true,
  int positionMs = 30000,
  int capturedAt = 0,
}) =>
    NowPlaying(
      deviceId: deviceId,
      mine: false,
      hidden: hidden,
      name: '手机',
      trackId: trackId,
      trackTitle: '歌',
      trackArtist: '手',
      positionMs: positionMs,
      playing: playing,
      ratePermille: 1000,
      durationMs: 200000,
      capturedAt: capturedAt,
    );

/// 记下调用的假数据层。
class FakeRelayStore implements RelayStore {
  /// 各设备的行（listNowPlaying 的返回）。
  List<NowPlaying> items = const [];

  /// 核心的同步时钟「现在」；用例自己拨。
  int now = 1000000;

  /// 本机那一行还没有的时候，「没在播」的空写什么也写不进（和核心一致）。
  bool hasOwnRow = false;
  final writes = <({String? trackId, int positionMs, bool playing})>[];
  final merges = <String>[];

  /// 每台设备解析到本机库的结果；没写的设备 = 本机没有它那一首。
  final resolves = <String, ({String? trackId, List<String> queueIds})>{};

  @override
  Future<bool> setNowPlaying({
    String? trackId,
    required int positionMs,
    required bool playing,
    int? ratePermille,
    int? durationMs,
    List<String>? queueIds,
  }) async {
    writes.add((trackId: trackId, positionMs: positionMs, playing: playing));
    if (trackId == null && !hasOwnRow) return false;
    hasOwnRow = true;
    return true;
  }

  @override
  Future<Map<String, dynamic>?> ownNowPlaying() async => null;

  @override
  Future<void> mergeNowPlaying(String deviceId,
      {String? name, Map<String, dynamic>? record}) async {
    merges.add(deviceId);
  }

  @override
  Future<({int now, List<NowPlaying> items})> listNowPlaying() async =>
      (now: now, items: items);

  @override
  Future<({String? trackId, List<String> queueIds})> resolveNowPlaying(
          String deviceId) async =>
      resolves[deviceId] ?? (trackId: null, queueIds: const <String>[]);
}
