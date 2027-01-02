// 在线搜歌红心收藏（方案 1：不强制下载，按需解析直链/走缓存播放）。
// 纯 Dart，零 dart:io / package:web，直接序列化到 AppConfig（Windows / Android / iOS / Web 通用）。
// 与音乐库同曲判定复用 lyric_match.dart 的归一化规则 + ±4s 时长容差 + 版本关键词过滤。
library;

import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../config/providers.dart' show appConfigProvider;
import '../../core/models/track.dart';
import '../downloads/aggregator_models.dart';
import '../lyrics/lyric_match.dart' show normalizeText, splitArtistTitle;

/// 标题中的版本标记词：用于避免将原版与现场版/伴奏/翻唱误判为同一首歌。
final _versionTagWords = <String>[
  'live',
  '现场',
  '演唱会',
  '伴奏',
  'instrumental',
  'karaoke',
  'dj',
  'remix',
  '翻唱',
  'cover',
  '纯音乐',
];

bool hasVersionTag(String title) {
  final low = title.toLowerCase();
  for (final w in _versionTagWords) {
    if (low.contains(w)) return true;
  }
  return false;
}

/// 严格判断两首歌是否为同一版本（供「在线收藏与音乐库去重」及「省流智能播放路由」共用）。
bool isSameSongRecording({
  required String titleA,
  required String artistA,
  required int durationSecA,
  required String titleB,
  required String artistB,
  required int durationSecB,
  int durationToleranceSec = 4,
}) {
  final pa = splitArtistTitle(titleA, artistA);
  final pb = splitArtistTitle(titleB, artistB);
  final ta = normalizeText(pa.title);
  final tb = normalizeText(pb.title);
  if (ta.isEmpty || tb.isEmpty || ta != tb) return false;

  // 一边带现场/伴奏/翻唱/DJ 标记而另一边不带时，视为不同版本。
  if (hasVersionTag(pa.title) != hasVersionTag(pb.title)) return false;

  final aa = normalizeText(pa.artist);
  final ab = normalizeText(pb.artist);
  if (aa.isNotEmpty && ab.isNotEmpty) {
    final artistMatch = aa == ab || aa.contains(ab) || ab.contains(aa);
    if (!artistMatch) return false;
  } else if (aa.isEmpty != ab.isEmpty) {
    // 只有一边有歌手信息时，必须有时长且差值在容差内才敢判定同曲。
    if (durationSecA <= 0 || durationSecB <= 0) return false;
  }

  if (durationSecA > 0 && durationSecB > 0) {
    if ((durationSecA - durationSecB).abs() > durationToleranceSec) {
      return false;
    }
  }
  return true;
}

class OnlineFavoriteTrack {
  const OnlineFavoriteTrack({
    required this.sourceCode,
    required this.id,
    required this.title,
    this.artist = '',
    this.album = '',
    this.coverUrl = '',
    this.durationSec = 0,
    this.ext = '',
    this.addedAtMs = 0,
  });

  factory OnlineFavoriteTrack.fromAggregator(AggregatorTrack t) =>
      OnlineFavoriteTrack(
        sourceCode: t.source.code,
        id: t.id,
        title: t.title,
        artist: t.artist,
        album: t.album,
        coverUrl: t.coverUrl,
        durationSec: t.durationSec,
        ext: t.ext,
        addedAtMs: DateTime.now().millisecondsSinceEpoch,
      );

  static OnlineFavoriteTrack? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final sourceCode = (raw['source'] ?? '').toString().trim();
    final id = (raw['id'] ?? '').toString().trim();
    final title = (raw['title'] ?? '').toString().trim();
    if (sourceCode.isEmpty || id.isEmpty || title.isEmpty) return null;
    return OnlineFavoriteTrack(
      sourceCode: sourceCode,
      id: id,
      title: title,
      artist: (raw['artist'] ?? '').toString(),
      album: (raw['album'] ?? '').toString(),
      coverUrl: (raw['coverUrl'] ?? '').toString(),
      durationSec: (raw['durationSec'] as num?)?.toInt() ?? 0,
      ext: (raw['ext'] ?? '').toString(),
      addedAtMs: (raw['addedAtMs'] as num?)?.toInt() ?? 0,
    );
  }

  final String sourceCode;
  final String id;
  final String title;
  final String artist;
  final String album;
  final String coverUrl;
  final int durationSec;
  final String ext;
  final int addedAtMs;

  String get uniqueKey => '$sourceCode:$id';

  AggregatorSource get source => switch (sourceCode) {
        'qq' => AggregatorSource.qq,
        'netease' => AggregatorSource.netease,
        'kugou' => AggregatorSource.kugou,
        'kuwo' => AggregatorSource.kuwo,
        'yinyueku' => AggregatorSource.yinyueku,
        'bilibili' => AggregatorSource.bilibili,
        'youtube' => AggregatorSource.youtube,
        _ => AggregatorSource.qq,
      };

  AggregatorTrack toAggregatorTrack() => AggregatorTrack(
        source: source,
        id: id,
        title: title,
        artist: artist,
        album: album,
        durationSec: durationSec,
        ext: ext,
        coverUrl: coverUrl,
      );

  Map<String, dynamic> toJson() => {
        'source': sourceCode,
        'id': id,
        'title': title,
        if (artist.isNotEmpty) 'artist': artist,
        if (album.isNotEmpty) 'album': album,
        if (coverUrl.isNotEmpty) 'coverUrl': coverUrl,
        if (durationSec > 0) 'durationSec': durationSec,
        if (ext.isNotEmpty) 'ext': ext,
        if (addedAtMs > 0) 'addedAtMs': addedAtMs,
      };

  bool matchesTrack(Track track) => isSameSongRecording(
        titleA: title,
        artistA: artist,
        durationSecA: durationSec,
        titleB: track.title,
        artistB: track.displayArtist,
        durationSecB: track.durationMs > 0 ? track.durationMs ~/ 1000 : 0,
      );
}

List<OnlineFavoriteTrack> decodeOnlineFavorites(String raw) {
  if (raw.trim().isEmpty) return const [];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const [];
    return [
      for (final item in decoded)
        if (OnlineFavoriteTrack.fromJson(item) case final fav?) fav,
    ];
  } on Object {
    return const [];
  }
}

String encodeOnlineFavorites(List<OnlineFavoriteTrack> items) =>
    jsonEncode([for (final item in items) item.toJson()]);

class OnlineFavoritesNotifier extends StateNotifier<List<OnlineFavoriteTrack>> {
  OnlineFavoritesNotifier({
    required List<OnlineFavoriteTrack> initial,
    required Future<void> Function(String json) persist,
  })  : _persist = persist,
        super(initial);

  final Future<void> Function(String json) _persist;

  bool containsKey(String uniqueKey) =>
      state.any((item) => item.uniqueKey == uniqueKey);

  bool containsTrack(AggregatorTrack track) => containsKey(track.uniqueKey);

  /// 切换收藏状态：返回 true 表示已收藏，false 表示已取消收藏。
  Future<bool> toggle(AggregatorTrack track) async {
    final key = track.uniqueKey;
    final idx = state.indexWhere((item) => item.uniqueKey == key);
    if (idx >= 0) {
      final next = [...state]..removeAt(idx);
      state = next;
      await _persist(encodeOnlineFavorites(next));
      return false;
    }
    final next = [
      OnlineFavoriteTrack.fromAggregator(track),
      ...state,
    ];
    state = next;
    await _persist(encodeOnlineFavorites(next));
    return true;
  }

  Future<void> removeByKey(String uniqueKey) async {
    final next = state.where((item) => item.uniqueKey != uniqueKey).toList();
    if (next.length == state.length) return;
    state = next;
    await _persist(encodeOnlineFavorites(next));
  }

  /// 批量移除已并入本地音乐库的重复在线收藏。
  Future<void> removeByKeys(Set<String> keys) async {
    if (keys.isEmpty) return;
    final next = state.where((item) => !keys.contains(item.uniqueKey)).toList();
    if (next.length == state.length) return;
    state = next;
    await _persist(encodeOnlineFavorites(next));
  }
}

final onlineFavoritesProvider =
    StateNotifierProvider<OnlineFavoritesNotifier, List<OnlineFavoriteTrack>>(
  (ref) {
    final config = ref.watch(appConfigProvider);
    return OnlineFavoritesNotifier(
      initial: decodeOnlineFavorites(config.onlineFavoritesJson),
      persist: (json) async {
        config.onlineFavoritesJson = json;
        await config.save();
      },
    );
  },
);

/// 在曲库候选列表中查找与在线曲目完全匹配的同曲（用于去重合并到「我喜欢的」）。
Track? findMatchingLibraryTrack(AggregatorTrack agg, List<Track> candidates) {
  for (final track in candidates) {
    if (track.deletedAt != null) continue;
    if (isSameSongRecording(
      titleA: agg.title,
      artistA: agg.artist,
      durationSecA: agg.durationSec,
      titleB: track.title,
      artistB: track.displayArtist,
      durationSecB: track.durationMs > 0 ? track.durationMs ~/ 1000 : 0,
    )) {
      return track;
    }
  }
  return null;
}
