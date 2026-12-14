// §6.3 PlayerService 的 Riverpod 层：拼装真后端（media_kit）+ 三个
// 持久化回调 + resolvePath，再把「当前在播什么」以 Track 的形状暴露给
// 播放栏。
//
// 事件联动都在回调里做：
//  · recordPlay 之后 invalidate 最近播放（history.* 不发事件，§15.6）；
//  · persistSession 把队列、当前曲和断点一起写入 config.json。
//
// 用例不碰这个文件（media_kit 的 Player 在测试里起不来）：状态机用例
// 拿假后端直构 PlayerService（player_service_test），播放栏用例用
// overrideWith 换掉整个 provider（player_bar_test）。
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config/providers.dart';
import '../core/models/lyrics.dart';
import '../core/models/track.dart';
import '../features/lyrics/lyric_match.dart' show LyricsQuery;
import '../features/lyrics/lyrics_edits.dart' show lyricsEditStoreProvider;
import '../features/lyrics/lyrics_sidecar.dart';
import '../features/lyrics/providers.dart'
    show lyricsOnlineProvider, lyricsServiceProvider;
import '../features/library/providers.dart';
import '../features/playback/providers.dart';
import '../features/sources/providers.dart';
import 'audio_backend_factory.dart';
import 'player_service.dart';

final playerServiceProvider = ChangeNotifierProvider<PlayerService>((ref) {
  // 后端经开关文件拿（design.md §23.4）：原生是 media_kit，main 里
  // MediaKit.ensureInitialized() 已经跑过（否则 Player 构造就炸）。
  final resolver = ref.watch(trackResolverProvider);
  final playback = ref.watch(playbackRepositoryProvider);
  final config = ref.watch(appConfigProvider);
  final service = PlayerService(
    backend: createAudioBackend(),
    // 交叉淡化（FR-5.7）的第二个后端：打开交叉淡化时才建。
    createStandby: createAudioBackend,
    recordPlay: (id) async {
      await playback.recordPlay(id);
      // history.* 不发事件（§15.6 落地注）：改完显式失效最近播放。
      ref.invalidate(recentPlaysProvider);
    },
    savePosition: (id, ms) => playback.setPlayState(id, ms),
    persistSession: (session) async {
      config.setLastSession(session.trackId, session.positionMs,
          queueIds: session.queueIds, queueIndex: session.queueIndex);
      await config.save();
    },
    resolvePath: resolver.resolve,
  );
  // 接上 config 里保存的音量滑块位置、倍速和播放模式。
  unawaited(service.setVolume(config.volume));
  // 倍速：原速不用跨一趟后端（mpv 缺省就是 1）。
  if (config.playbackRate != 1.0) {
    unawaited(service.setRate(config.playbackRate));
  }
  // 无缝播放 / 均衡器（FR-5.7 / FR-5.8）：mpv 缺省 gapless=weak，所以关着也
  // 要显式设一次；均衡器关着就不碰 af 属性。
  unawaited(service.setGapless(config.playbackGapless));
  unawaited(service.setFade(config.playbackFade));
  unawaited(service.setCrossfade(config.playbackCrossfade));
  if (config.eqEnabled) {
    unawaited(service.setEqualizer(config.eqGains));
  }
  service.setMode(config.playMode);
  // 上次会话恢复（§8.2 lastSession）：停在断点，不自动播。
  if (config.lastTrackId.isNotEmpty) {
    unawaited(service.restoreSession(config.lastTrackId, config.lastPositionMs,
        queueIds: config.lastQueueIds, queueIndex: config.lastQueueIndex));
  }
  return service;
});

/// 当前在播的曲目（null = 没在播）。watch 的是 service.currentId 的
/// select——只有换曲才重查 getTrack，进度 tick 不动它。
final nowPlayingProvider = FutureProvider.autoDispose<Track?>((ref) async {
  final id = ref.watch(playerServiceProvider.select((s) => s.currentId));
  if (id == null || id.isEmpty) return null;
  try {
    return await ref.watch(libraryRepositoryProvider).getTrack(id);
  } on Object {
    return null; // 试听（playStream）时 currentId 是 null，不会走到这；
  }
});

/// 队列面板的一行（按 id 查 Track，查不到 = 已移出库，给 null 让 UI
/// 退回显示 id）。autoDispose：面板关了就放掉，行是懒建的，长队列只查
/// 滚到的那几行。
final queueTrackProvider =
    FutureProvider.autoDispose.family<Track?, String>((ref, id) async {
  try {
    return await ref.watch(libraryRepositoryProvider).getTrack(id);
  } on Object {
    return null;
  }
});

/// 播放页的歌词（§6.2）。按 trackId 缓存在 provider 里：播放页开着时
/// 进度 tick 不会重查，关页（autoDispose）再开才重新读文件。
///
/// 在 App 里改过的那份（§6.2「改歌词」，features/lyrics/lyrics_edits.dart
/// 的覆盖层）排在最前。其次是本地：同名 .lrc / 内嵌歌词带时间轴就用它。
/// 本地没有、或只有不带时间轴的纯文本，而且在线歌词开着（§6.2「在线
/// 歌词」），再拿歌名 / 歌手去网上找；网上也没有就还是本地那一份（可能
/// 是空）。在线这条路上的任何失败都退回本地——锦上添花的功能不该让播放页
/// 报错。
final lyricsProvider =
    FutureProvider.autoDispose.family<Lyrics, String>((ref, trackId) async {
  // ref 只在第一个 await 之前用：autoDispose 的 provider 可能在等 IO 的
  // 时候已经被放掉了，那之后再碰 ref 是错的。
  final repo = ref.watch(libraryRepositoryProvider);
  final service = ref.watch(lyricsOnlineProvider)
      ? ref.watch(lyricsServiceProvider.future)
      : null;
  // 在 App 里改过的那一份（§6.2「改歌词」）。先等数据目录定下来（app.info，
  // 和在线歌词的缓存同根）：不等的话它一到位这个 provider 就要重来一遍，
  // 正在找的在线歌词白找一次。
  final store = ref.watch(lyricsEditStoreProvider.future);
  final container = ref.container;
  final edited = await (await store).read(trackId);
  if (edited != null) {
    try {
      final lyrics = await repo.parseLyrics(text: edited, source: 'edit');
      if (!lyrics.isEmpty) return lyrics;
    } on Object {
      // 存着的那份解不出歌词（保存时验过，几乎不可能）：当没有。
    }
  }
  var local = await repo.lyrics(trackId);
  Track? track;
  if (local.isEmpty) {
    try {
      final current = track = await repo.getTrack(trackId);
      final root = (await repo.roots())
          .where((root) => root.id == current.rootId && root.isRemote)
          .firstOrNull;
      if (root != null) {
        final accounts = container.read(accountRepositoryProvider);
        local = await readRemoteSidecar(repo, accounts, root, current);
      }
    } on Object {
      // 远程歌词失败后仍可查在线歌词。
    }
  }
  if (local.synced || service == null) return local;
  try {
    final current = track ?? await repo.getTrack(trackId);
    final online = await (await service).lookup(LyricsQuery.of(current));
    return online ?? local;
  } on Object {
    return local;
  }
});

/// 列表页点行播放的共用入口（§6.3 队列规则：整个视图顺序入队，从
/// 该行开始）。各列表页只管把自己的 List<Track> 交进来。
Future<void> playTrackList(
  WidgetRef ref,
  List<Track> tracks,
  int index,
) async {
  if (tracks.isEmpty || index < 0 || index >= tracks.length) return;
  await ref.read(playerServiceProvider).playQueue(
    [for (final t in tracks) t.id],
    startIndex: index,
  );
}
