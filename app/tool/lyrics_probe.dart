// ignore_for_file: avoid_print
// 一次性探针：拿真的 QQ 音乐 / LRCLIB 接口 + 真核心解析走一遍在线歌词
// （design.md §6.2「在线歌词」）。跑法（app/ 下）：
//   YINXIA_CORE_LIB=... dart run tool/lyrics_probe.dart <标题> <艺术家> [时长秒] [专辑]
// 先逐家单问（看得清谁给了什么），再看「换一条」的候选列表和手选，最后走一遍
// OnlineLyricsService 的调度 + 缓存。
// 输出是 UTF-8，GBK 控制台看中文要接 `| iconv -f utf-8 -t gbk -c`。
import 'dart:io';

import 'package:yinxia/app_version.dart';
import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/core/models/lyrics.dart';
import 'package:yinxia/features/discover/data/source_http_io.dart';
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
  final core = await FfiCoreClient.init(dataDir: dir.path);
  final repo = LibraryRepository(core);
  final io = IoSourceHttpClient();
  Future<Lyrics> parse(OnlineLyrics raw) => repo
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
          ));
  final providers = <OnlineLyricsProvider>[
    QqLyricsSource(http: ThrottledSourceHttpClient(io), appVersion: appVersion),
    LrclibSource(http: ThrottledSourceHttpClient(io), appVersion: appVersion),
  ];
  final service = OnlineLyricsService(
    cache: LyricsCache('${dir.path}${Platform.pathSeparator}lyrics'),
    providers: providers,
    parse: parse,
  );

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

    // 「换一条」的列表（design.md §6.2 落地注「手动换一条」）：各家搜到的候选、
    // 排好序的样子，再手选一条看看。
    for (final p in providers) {
      try {
        final list = await p.candidates(query);
        print('[${p.id}] 搜到 ${list.length} 条候选：');
        for (final c in list.take(10)) {
          final synced = c.synced;
          print('    ${c.key}\t${c.title}\t${c.artists.join('/')}\t'
              '${c.album}\t${c.durationMs}\t'
              '${synced == null ? '' : (synced ? '同步' : '纯文本')}');
        }
      } on Object catch (e) {
        print('[${p.id}] 搜歌失败：$e');
      }
    }
    final hits = await service.candidates(query);
    print('排好序的候选（换一条的列表）：');
    for (final hit in hits.take(10)) {
      print('    ${hit.score?.toStringAsFixed(1) ?? '不认'}\t'
          '${hit.candidate.providerName}\t${hit.candidate.title}\t'
          '${hit.candidate.key}');
    }
    final pick = hits.length > 1 ? hits[1] : null;
    if (pick != null) {
      final chosen = await service.choose(query, pick);
      print(
          '手选第 2 条 → ${chosen == null ? '没取到' : '${chosen.providerName}，${chosen.lines.length} 行，manual=${chosen.manual}，ref=${chosen.refKey}'}');
      final reread = await service.lookup(query);
      print('再读（走缓存）→ manual=${reread?.manual}，ref=${reread?.refKey}');
      await service.forget(query);
    }

    final first = await service.lookup(query);
    print(
        'service → ${first == null ? '没找到' : '${first.providerName}，${first.lines.length} 行，synced=${first.synced}，manual=${first.manual}'}');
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
