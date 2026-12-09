// 在线歌词那组用例共用的替身：一首曲目、不碰磁盘的缓存、按函数应答的
// provider、不碰核心的解析。
import 'package:yinxia/core/models/library.dart';
import 'package:yinxia/core/models/lyrics.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/lyrics/lyrics_cache.dart';
import 'package:yinxia/features/lyrics/lyric_match.dart';
import 'package:yinxia/features/lyrics/online_lyrics.dart';

Track fakeTrack({
  String id = 't1',
  String title = 'Hello',
  String artist = 'Adele',
  String albumArtist = 'Adele',
  String album = '25',
  int durationMs = 295000,
  String path = 'Adele/01 Hello.flac',
  String rootId = 'r1',
}) =>
    Track(
      id: id,
      rootId: rootId,
      path: path,
      contentId: null,
      title: title,
      artist: artist,
      album: album,
      albumArtist: albumArtist,
      trackNo: 1,
      discNo: null,
      year: 2015,
      genre: 'Pop',
      durationMs: durationMs,
      bitrate: null,
      sampleRate: null,
      channels: null,
      format: 'flac',
      size: 100,
      mtime: 0,
      coverId: null,
      sourceId: null,
      remoteId: null,
      addedAt: 0,
      rev: 0,
      updatedAt: 0,
      deletedAt: null,
    );

LibraryRoot fakeRoot(String path, {String id = 'r1'}) => LibraryRoot(
      id: id,
      path: path,
      enabled: true,
      addedAt: 0,
      trackCount: 1,
    );

/// 不碰磁盘的缓存：规矩（负缓存过期、时长核对）还是 LyricsCache 那一套，
/// 只把存取换成内存里的一个 Map。时钟可注入。
class MemoryLyricsCache extends LyricsCache {
  MemoryLyricsCache({int Function()? nowMs}) : super('', nowMs: nowMs);

  final entries = <String, LyricsCacheEntry>{};
  int loads = 0;
  int stores = 0;

  @override
  Future<LyricsCacheEntry?> loadEntry(String key) async {
    loads++;
    return entries[key];
  }

  @override
  Future<void> storeEntry(String key, LyricsCacheEntry entry) async {
    stores++;
    entries[key] = entry;
  }

  @override
  Future<void> remove(String key) async {
    entries.remove(key);
  }
}

class FakeLyricsProvider implements OnlineLyricsProvider {
  FakeLyricsProvider(
    this.answer, {
    this.id = 'fake',
    this.name = 'Fake',
    this.list = const [],
    this.onSearch,
    this.onFetch,
  });

  final Future<OnlineLyrics?> Function(LyricsQuery query) answer;
  final calls = <LyricsQuery>[];

  /// `candidates()` 回的那一串，原样（[onSearch] 没给时）。
  final List<OnlineLyricsCandidate> list;

  /// `candidates()` 整个换掉（要它慢慢回、或者抛网络错误时用）。
  final Future<List<OnlineLyricsCandidate>> Function(LyricsQuery query)?
      onSearch;

  /// `fetch()`；不给就回候选自带的那份歌词（没带就是 null）。
  final Future<OnlineLyrics?> Function(OnlineLyricsCandidate candidate)?
      onFetch;
  int searches = 0;

  @override
  final String id;

  @override
  final String name;

  @override
  Future<OnlineLyrics?> lookup(LyricsQuery query) async {
    calls.add(query);
    final found = await answer(query);
    if (found == null) return null;
    // 回来的那份算在这家头上（和真 provider 一样，出处就是它自己）。
    return OnlineLyrics(
      provider: id,
      providerName: name,
      text: found.text,
      translation: found.translation,
      transliteration: found.transliteration,
      manual: found.manual,
      candidateKey: found.candidateKey,
    );
  }

  @override
  Future<List<OnlineLyricsCandidate>> candidates(LyricsQuery query) async {
    searches++;
    if (onSearch != null) return onSearch!(query);
    return list;
  }

  @override
  Future<OnlineLyrics?> fetch(OnlineLyricsCandidate candidate) async {
    final found = await (onFetch?.call(candidate) ??
        Future<OnlineLyrics?>.value(candidate.lyrics));
    if (found == null) return null;
    return OnlineLyrics(
      provider: id,
      providerName: name,
      text: found.text,
      translation: found.translation,
      transliteration: found.transliteration,
      candidateKey: candidate.key,
    );
  }
}

/// 一条「Fake」家的候选，标题当 key。[lyrics] 不给就是「取词时才有」的那种
/// （QQ）；给了就是搜的时候自带歌词的那种（LRCLIB）。
OnlineLyricsCandidate fakeCandidate(
  String title, {
  String artist = 'Adele',
  String album = '25',
  int durationMs = 295000,
  OnlineLyrics? lyrics,
}) =>
    OnlineLyricsCandidate(
      title: title,
      key: title,
      provider: 'fake',
      providerName: 'Fake',
      artists: [artist],
      album: album,
      durationMs: durationMs,
      synced: lyrics == null ? null : true,
      lyrics: lyrics,
    );

OnlineLyrics onlineText(
  String text, {
  String provider = 'fake',
  String name = 'Fake',
  String translation = '',
  String candidateKey = '',
}) =>
    OnlineLyrics(
      provider: provider,
      providerName: name,
      text: text,
      translation: translation,
      candidateKey: candidateKey,
    );

final _lrcLine = RegExp(r'^\[(\d+):(\d+)(?:[.:](\d+))?\](.*)$');

/// 不碰核心的解析：够用的 LRC 子集（每行一个时间戳），译文单独给时按相同
/// 时间戳接在原文后面。带时间戳的行才算同步。
Future<Lyrics> simpleParse(OnlineLyrics raw) async {
  final lines = <LyricLine>[];
  final translations = <int, List<String>>{};
  for (final line in raw.translation.split('\n')) {
    final m = _lrcLine.firstMatch(line.trim());
    if (m != null) {
      translations.putIfAbsent(_ms(m), () => []).add(m.group(4)!.trim());
    }
  }
  for (final line in raw.text.split('\n')) {
    final trimmed = line.trim();
    final m = _lrcLine.firstMatch(trimmed);
    if (m == null) {
      // 纯文本行：没有任何一行带时间戳时才算数。
      if (lines.isEmpty && trimmed.isNotEmpty && !raw.text.contains('[')) {
        lines.add(LyricLine(timeMs: null, text: trimmed));
      }
      continue;
    }
    final t = _ms(m);
    lines.add(LyricLine(timeMs: t, text: m.group(4)!.trim()));
    for (final tr in translations[t] ?? const <String>[]) {
      lines.add(LyricLine(timeMs: t, text: tr, kind: LyricKind.translation));
    }
  }
  final synced = lines.isNotEmpty && lines.first.timeMs != null;
  return Lyrics(
    source: 'online',
    synced: synced,
    lines: lines,
    provider: raw.provider,
    providerName: raw.providerName,
    // 和 lyricsServiceProvider 里的解析一样：出处、手选标记都带到 Lyrics 上。
    manual: raw.manual,
    candidateKey: raw.candidateKey,
  );
}

int _ms(RegExpMatch m) =>
    (int.parse(m.group(1)!) * 60 + int.parse(m.group(2)!)) * 1000 +
    switch (m.group(3)?.length) {
      1 => int.parse(m.group(3)!) * 100,
      2 => int.parse(m.group(3)!) * 10,
      3 => int.parse(m.group(3)!),
      _ => 0,
    };

/// 常用的一份假歌词。
const kFakeLrc = '[00:01.00]Hello\n[00:03.00]world\n';
