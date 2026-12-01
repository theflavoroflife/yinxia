// ignore_for_file: avoid_print
// 一次性探针：拿真的 QQ 音乐 / LRCLIB 接口 + 真核心解析走一遍在线歌词
// （design.md §6.2「在线歌词」）。跑法（app/ 下）：
//   YINXIA_CORE_LIB=... dart run tool/lyrics_probe.dart <标题> <艺术家> [时长秒] [专辑]
// 先逐家单问（看得清谁给了什么），再走一遍 OnlineLyricsService 的调度 + 缓存。
// 输出是 UTF-8，GBK 控制台看中文要接 `| iconv -f utf-8 -t gbk -c`。
import 'dart:io';

import 'package:yinxia/app_version.dart';
import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/core/models/lyrics.dart';
import 'package:yinxia/features/discover/data/source_http.dart';
import 'package:yinxia/features/discover/data/throttled_http.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/lyrics/lrclib_source.dart';
import 'package:yinxia/features/lyrics/lyric_match.dart';
import 'package:yinxia/features/lyrics/lyrics_cache.dart';
import 'package:yinxia/features/lyrics/lyrics_service.dart';
import 'package:yinxia/features/lyrics/online_lyrics.dart';
import 'package:yinxia/features/lyrics/qq_source.dart';

Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    print('用法：dart run tool/lyrics_probe.dart <标题> <艺术家> [时长秒] [专辑]');
    exitCode = 2;
    return;
  }
  final query = LyricsQuery(
    title: args[0],
    artist: args.length > 1 ? args[1] : '',
    durationMs: args.length > 2 ? (double.parse(args[2]) * 1000).round() : 0,
    album: args.length > 3 ? args[3] : '',
  );

  final dir = Directory.systemTemp.createTempSync('yinxia_lyrics_probe_');
  final core = await CoreClient.init(dataDir: dir.path);
  final repo = LibraryRepository(core);
  final io = IoSourceHttpClient();
  Future<Lyrics> parse(OnlineLyrics raw) => repo
      .parseLyrics(
        text: raw.text,
        translation: raw.translation,
        transliteration: raw.transliteration,
      )
      .then((l) => l.withProvider(id: raw.provider, name: raw.providerName));
  final providers = <OnlineLyricsProvider>[
    QqLyricsSource(http: ThrottledSourceHttpClient(io), appVersion: appVersion),
    LrclibSource(http: ThrottledSourceHttpClient(io), appVersion: appVersion),
  ];

  try {
    for (final p in providers) {
      final stopwatch = Stopwatch()..start();
      try {
        final raw = await p.lookup(query);
        if (raw == null) {
          print('[${p.id}] 没找到（${stopwatch.elapsedMilliseconds}ms）');
          continue;
        }
        final lyrics = await parse(raw);
        final words = lyrics.lines.where((l) => l.hasWords).length;
        final kinds = lyrics.lines
            .where((l) => !l.isOriginal)
            .map((l) => l.kind.name)
            .toSet();
        print(
            '[${p.id}] ${lyrics.synced ? '同步' : '纯文本'} ${lyrics.lines.length} 行，'
            '带逐字的 $words 行，译文 / 音译种类 ${kinds.isEmpty ? '无' : kinds.join('/')}'
            '（${stopwatch.elapsedMilliseconds}ms）');
        for (final line in lyrics.lines.take(14)) {
          print(
              '    ${line.timeMs ?? '-'}\t${line.kind == LyricKind.original ? '' : '(${line.kind.name}) '}${line.text}');
        }
      } on Object catch (e) {
        print('[${p.id}] 失败：$e');
      }
    }

    final service = OnlineLyricsService(
      cache: LyricsCache('${dir.path}${Platform.pathSeparator}lyrics'),
      providers: providers,
      parse: parse,
    );
    final first = await service.lookup(query);
    print(
        'service → ${first == null ? '没找到' : '${first.providerName}，${first.lines.length} 行，synced=${first.synced}'}');
    final again = await service.lookup(query);
    print(
        'service（走缓存）→ ${again == null ? '没找到' : '${again.providerName}，${again.lines.length} 行'}');
    final cacheDir = Directory('${dir.path}${Platform.pathSeparator}lyrics');
    print('缓存文件：${cacheDir.existsSync() ? cacheDir.listSync().length : 0}');
  } finally {
    io.close();
    await core.dispose();
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // 探针的临时目录，留着不碍事。
    }
  }
}
