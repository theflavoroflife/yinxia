// design.md §21.2 / §21.3：`nowplaying.list` 的一行——某台设备「此刻在播什么」。
//
// 记录本身（曲目线索 / 进度 / 在不在播 / 倍速 / 时刻 / 队列）是别的设备写在它
// 的设备卡片（device.yxs）里的，核心解开后按设备存进 now_playing 表。这里只有
// 界面和接力用得上的字段；队列不在这里（接力时另调 `nowplaying.resolve`）。
library;

/// 一台设备的播放现场。[trackId] 是记录里的曲目对本机库解析的结果：null = 本机
/// 没有这首，看得到、接力不了。
class NowPlaying {
  const NowPlaying({
    required this.deviceId,
    required this.mine,
    required this.hidden,
    required this.name,
    required this.trackTitle,
    required this.trackArtist,
    required this.positionMs,
    required this.playing,
    required this.ratePermille,
    required this.durationMs,
    required this.capturedAt,
    this.trackId,
  });

  factory NowPlaying.fromJson(Map<String, dynamic> j) {
    final track = j['track'];
    final hint = track is Map<String, dynamic> ? track : const {};
    return NowPlaying(
      deviceId: j['deviceId'] as String? ?? '',
      mine: j['mine'] == true,
      hidden: j['hidden'] == true,
      name: j['name'] as String? ?? '',
      trackId: j['trackId'] as String?,
      trackTitle: hint['title'] as String? ?? '',
      trackArtist: hint['artist'] as String? ?? '',
      positionMs: j['positionMs'] as int? ?? 0,
      playing: j['playing'] == true,
      ratePermille: j['ratePermille'] as int? ?? 1000,
      durationMs: j['durationMs'] as int? ?? 0,
      capturedAt: j['capturedAt'] as int? ?? 0,
    );
  }

  final String deviceId;

  /// 本机自己的那一行。
  final bool mine;

  /// 在设置页的设备列表里被隐藏了（`sync.peers.hide`）。
  final bool hidden;

  /// 设备名（对方 device.yxs 里的 `name`）；没给过名字时是空的。
  final String name;

  /// 本机库里的曲目 id；null = 本机没有这首。
  final String? trackId;

  /// 曲目线索里的歌名 / 歌手（对方库里的标签，本机没有这首时只能靠它显示）。
  final String trackTitle;
  final String trackArtist;

  final int positionMs;

  /// 上报那一刻在不在播。
  final bool playing;

  /// 倍速，千分比（1000 = 原速）。
  final int ratePermille;

  final int durationMs;

  /// 对方写下这条记录的时刻（同步时钟，unix 毫秒）。
  final int capturedAt;

  /// 「歌名 - 歌手」；歌手没有就只有歌名。
  String get trackLabel =>
      trackArtist.isEmpty ? trackTitle : '$trackTitle - $trackArtist';
}
