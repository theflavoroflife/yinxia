// 在线歌词的 Riverpod 装配（design.md §6.2「在线歌词」）。
//
//   · [lyricsOnlineProvider]：开关（config.json `lyrics.online`）；
//   · [lyricsServiceProvider]：缓存 + 启用的几家 provider + 解析入口，按
//     config.json `lyrics.<id>.enabled` 和 [AppConfig.knownLyricsProviders] 的
//     顺序拼出来。
//
// HTTP 通道是 features/discover/providers.dart 的 `lyricsHttpProvider(<id>)`
// （每家一道限速闸），用例里按 id override 成假 HTTP。整个链路上任何一步
// 失败都由 playback/player_providers.dart 的 lyricsProvider 接住、退回本地
// 歌词——在线歌词是锦上添花，不该让播放页报错。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app_version.dart';
import '../../config/providers.dart';
import '../../core/models/json.dart' show asString;
import '../../core/models/lyrics.dart';
import '../../platform/yx_platform.dart';
import '../discover/data/source_http.dart';
import '../discover/providers.dart' show lyricsHttpProvider;
import '../library/providers.dart';
import '../settings/providers.dart' show appInfoProvider;
import 'lrclib_source.dart';
import 'lyrics_cache.dart';
import 'lyrics_service.dart';
import 'online_lyrics.dart';
import 'qq_source.dart';

/// 在线歌词开关。AppConfig 是可变对象，设置页改完要 `ref.invalidate` 这里
/// （和 jamendoClientIdProvider 同一个规矩）。
final lyricsOnlineProvider = Provider<bool>(
  (ref) => ref.watch(appConfigProvider).lyricsOnline,
);

/// 造一家 provider。id 不认识返回 null（老版本删了某一家、config 里还留着）。
OnlineLyricsProvider? buildLyricsProvider(
  String id, {
  required SourceHttpClient Function(String id) http,
  required String appVersion,
}) {
  switch (id) {
    case 'qq':
      return QqLyricsSource(http: http('qq'), appVersion: appVersion);
    case 'lrclib':
      return LrclibSource(http: http('lrclib'), appVersion: appVersion);
  }
  return null;
}

/// 在线歌词的调度器。缓存目录是 `<数据目录>/lyrics`（数据目录问核心的
/// app.info，和日志 / 崩溃记录同一个根）。测试 override 成假 HTTP 拼出来的
/// 实例，或者干脆不 override——lyricsProvider 会接住错误退回本地歌词。
final lyricsServiceProvider = FutureProvider<OnlineLyricsService>((ref) async {
  Future<OnlineLyricsService> build() async {
    final config = ref.watch(appConfigProvider);
    final repo = ref.watch(libraryRepositoryProvider);
    final info = await ref.watch(appInfoProvider.future);
    final dataDir = asString(info['dataDir']);
    OnlineLyricsProvider? source(String id) => buildLyricsProvider(
          id,
          http: (id) => ref.watch(lyricsHttpProvider(id)),
          appVersion: appVersion,
        );
    return OnlineLyricsService(
      cache: LyricsCache('$dataDir${YxPlatform.pathSeparator}lyrics'),
      parse: (raw) => repo
          .parseLyrics(
            text: raw.text,
            translation: raw.translation,
            transliteration: raw.transliteration,
          )
          .then((l) => l.withProvider(
                id: raw.provider,
                name: raw.providerName,
                manual: raw.manual,
                candidateKey: raw.candidateKey,
              )),
      providers: [
        for (final id in config.enabledLyricsProviders) source(id),
      ].nonNulls.toList(),
    );
  }

  try {
    return await build();
  } on Object {
    // 装配不出可用的（HTTP 没注入、app.info 读不到、核心没起来）：给一个
    // 空壳——不问任何一家，lookup 恒 null。播放页照常显示本地歌词，不会有
    // 一个没人接的错误 future 满世界跑。
    return OnlineLyricsService(
      cache: LyricsCache(''),
      providers: const [],
      parse: (_) async => Lyrics.none,
    );
  }
});
