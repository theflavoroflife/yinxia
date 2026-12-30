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
//
// 播放页的歌词（lyricsProvider）不在这里定义：原生和网页是两套（design.md
// §23.4），经开关文件 lyrics_provider.dart 拿，这里只转出去。
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config/providers.dart';
import '../core/models/track.dart';
import '../features/library/providers.dart';
import '../features/playback/providers.dart';
import 'audio_backend_factory.dart';
import 'player_service.dart';
import 'sleep_timer.dart';
import 'track_path_resolver.dart';

export 'lyrics_provider.dart' show lyricsProvider;
export 'sleep_timer.dart'
    show SleepTimerController, kIdlePausePresets, kSleepTimerPresets;

final playerServiceProvider = ChangeNotifierProvider<PlayerService>((ref) {
  // 后端经开关文件拿（design.md §23.4）：原生是 media_kit，main 里
  // MediaKit.ensureInitialized() 已经跑过（否则 Player 构造就炸）。
  // 播放地址也经开关文件拿：原生是 TrackResolver，网页是 /api/audio/{id}。
  final resolvePath = ref.watch(trackPathResolverProvider);
  final prefetcher = ref.watch(trackPrefetcherProvider);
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
    resolvePath: (id) => resolvePath(id),
    resolvePathInteractive: (id, {required interactive}) =>
        resolvePath(id, interactive: interactive),
    resolveTitle: (id) async {
      try {
        final track = await ref.read(libraryRepositoryProvider).getTrack(id);
        return track.title.trim().isNotEmpty ? track.title.trim() : null;
      } on Object {
        return null;
      }
    },
    prefetchNext: prefetcher.prefetch,
    cancelPrefetch: prefetcher.cancel,
    isPlayableOffline: ref.watch(trackOfflinePlayableProvider),
    bypassVariantOnFailure: ref.watch(trackVariantBypassProvider),
  );
  // 接上 config 里保存的音量滑块位置、倍速和播放模式（启动初始化不计作手动交互）。
  unawaited(service.setVolume(config.volume, userInitiated: false));
  // 倍速：原速不用跨一趟后端（mpv 缺省就是 1）。
  if (config.playbackRate != 1.0) {
    unawaited(service.setRate(config.playbackRate, userInitiated: false));
  }
  // 无缝播放 / 均衡器（FR-5.7 / FR-5.8）：mpv 缺省 gapless=weak，所以关着也
  // 要显式设一次；均衡器关着就不碰 af 属性。
  unawaited(service.setGapless(config.playbackGapless));
  if (config.playbackAudioExclusive) {
    unawaited(service.setAudioExclusive(true));
  }
  unawaited(service.setFade(config.playbackFade));
  unawaited(service.setCrossfade(config.playbackCrossfade));
  if (config.eqEnabled) {
    unawaited(service.setEqualizer(config.eqGains));
  }
  service.setMode(config.playMode, userInitiated: false);
  // 批量校验播放队列中哪些曲目仍在曲库中，自动剔除已被删除的残留 ID 并落盘。
  var pruning = false;
  var pruneQueued = false;
  Future<void> pruneQueueAgainstLibrary() async {
    if (pruning) {
      pruneQueued = true;
      return;
    }
    pruning = true;
    try {
      do {
        pruneQueued = false;
        final ids = service.queueIds;
        if (ids.isEmpty) break;
        final library = ref.read(libraryRepositoryProvider);
        final found = await library.getTracksById(ids);
        final alive = <String>{
          for (final entry in found.entries)
            if (entry.value.deletedAt == null) entry.key,
        };
        if (alive.length == ids.toSet().length) continue;
        // 若一条都没命中，先确认曲库确实已加载（有歌），避免网页端刚打开、尚未拉回
        // 云端快照时误把旧播放队列清空。
        if (alive.isEmpty) {
          final stats = await library.stats();
          if (stats.tracks == 0) continue;
        }
        await service.pruneMissingTracks(alive);
      } while (pruneQueued);
    } on Object {
      // 曲库暂不可达时跳过，下次变更再清理。
    } finally {
      pruning = false;
    }
  }

  // 曲库发生扫描或同步变更时，自动清理队列里已被删除的曲目。
  ref.listen(libraryChangedProvider, (_, __) {
    unawaited(pruneQueueAgainstLibrary());
  });

  // 上次会话恢复（§8.2 lastSession）：停在断点，不自动播；恢复后顺手清理队列里的
  // 已删歌曲，下一次启动也不会再见到。
  if (config.lastTrackId.isNotEmpty) {
    unawaited(service
        .restoreSession(config.lastTrackId, config.lastPositionMs,
            queueIds: config.lastQueueIds, queueIndex: config.lastQueueIndex)
        .then((_) => pruneQueueAgainstLibrary()));
  }
  return service;
});

/// 定时关闭（睡眠定时）+ 长时间无操作自动暂停（PC/Web 默认 2 小时，手机默认关）。
/// 用 ref.read 读播放器，避免播放进度通知反复重建控制器；ChangeNotifierProvider
/// 自身负责 dispose。
final sleepTimerProvider = ChangeNotifierProvider<SleepTimerController>((ref) {
  final player = ref.read(playerServiceProvider);
  final config = ref.read(appConfigProvider);
  return SleepTimerController(
    player,
    idlePauseMinutes: config.playbackIdlePauseMinutes,
    smartExtend: config.sleepTimerSmart,
    finishCurrentTrack: config.sleepTimerFinishTrack,
    onPreferencesChanged: ({smartExtend, finishCurrentTrack}) {
      if (smartExtend != null) config.sleepTimerSmart = smartExtend;
      if (finishCurrentTrack != null) {
        config.sleepTimerFinishTrack = finishCurrentTrack;
      }
      unawaited(config.save().catchError((Object _) {}));
    },
  );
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

/// 列表页点行播放的共用入口（§6.3 队列规则：整个视图顺序入队，从
/// 该行开始）。各列表页只管把自己的 List<Track> 交进来。
/// [skipUnavailable] 为 true（如「播放全部」）时，登录失效会自动跳过未缓存云端曲目。
Future<void> playTrackList(
  WidgetRef ref,
  List<Track> tracks,
  int index, {
  bool skipUnavailable = false,
}) async {
  if (tracks.isEmpty || index < 0 || index >= tracks.length) return;
  await ref.read(playerServiceProvider).playQueue(
    [for (final t in tracks) t.id],
    startIndex: index,
    skipUnavailable: skipUnavailable,
  );
}
