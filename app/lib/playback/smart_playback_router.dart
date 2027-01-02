// 省 VPN 流量智能播放源路由（L1 本地/缓存 → L2 免登录国内在线源 → L3 QQ Cookie → L4 Google Drive → L5 群晖）。
// 纯 Dart，零 dart:io / package:web，全平台共用。
// - 刻意排除 YouTube（同样消耗 VPN 流量）与 B站（容易误命中 Live/翻唱版本）。
// - 严格同曲匹配（复用 isSameSongRecording：归一化歌名/歌手 + ±4s 时长容差 + 版本关键词保护）。
// - 命中缓存 6 小时，未命中记住 24 小时，避免冷门曲目每次点播都重复联网搜索。
library;

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/models/track.dart';
import '../features/downloads/aggregator_client.dart';
import '../features/downloads/aggregator_models.dart';
import '../features/lyrics/lyric_match.dart' show splitArtistTitle;
import '../features/playlist/online_favorites.dart' show isSameSongRecording;

/// 当前正在播放的曲目实际使用的音频来源（展示在播放页来源标签上）。
class ActivePlaybackSource {
  const ActivePlaybackSource({
    required this.trackId,
    required this.label,
    required this.isOnlineFallback,
  });

  final String trackId;
  final String label;
  final bool isOnlineFallback;
}

/// 全局当前曲目的实际播放来源状态（仅内存，切歌更新）。
final activePlaybackSourceProvider =
    StateProvider<ActivePlaybackSource?>((_) => null);

class _MatchCacheEntry {
  const _MatchCacheEntry({
    required this.track,
    required this.expiresAtMs,
  });

  final AggregatorTrack? track;
  final int expiresAtMs;
}

/// 在国内搜索结果中按「严格同曲 + 音源优先级」挑出唯一最合适的一条。
AggregatorTrack? pickBestDomesticMatch(
  Track track,
  List<AggregatorTrack> candidates,
) {
  final durationSec = track.durationMs > 0 ? track.durationMs ~/ 1000 : 0;
  final matched = <AggregatorTrack>[];
  for (final c in candidates) {
    if (c.source == AggregatorSource.youtube ||
        c.source == AggregatorSource.bilibili) {
      continue;
    }
    if (isSameSongRecording(
      titleA: track.title,
      artistA: track.displayArtist,
      durationSecA: durationSec,
      titleB: c.title,
      artistB: c.artist,
      durationSecB: c.durationSec,
    )) {
      matched.add(c);
    }
  }
  if (matched.isEmpty) return null;
  int rank(AggregatorSource s) => switch (s) {
        AggregatorSource.qq => 0,
        AggregatorSource.netease => 1,
        AggregatorSource.kugou => 2,
        AggregatorSource.kuwo => 3,
        _ => 4,
      };
  matched.sort((a, b) => rank(a.source).compareTo(rank(b.source)));
  return matched.first;
}

String sourceDisplayLabel(AggregatorSource s) => switch (s) {
      AggregatorSource.qq => 'QQ 音乐',
      AggregatorSource.netease => '网易云',
      AggregatorSource.kugou => '酷狗',
      AggregatorSource.kuwo => '酷我',
      AggregatorSource.yinyueku => '音乐库源',
      AggregatorSource.bilibili => 'B站',
      AggregatorSource.youtube => 'YouTube',
    };

class SmartPlaybackRouter {
  SmartPlaybackRouter({
    required AggregatorClient aggregator,
    Future<({String url, String label})?> Function(Track track)?
        resolveQqCookie,
    this.searchTimeout = const Duration(seconds: 3),
  })  : _aggregator = aggregator,
        _resolveQqCookie = resolveQqCookie;

  final AggregatorClient _aggregator;
  final Future<({String url, String label})?> Function(Track track)?
      _resolveQqCookie;
  final Duration searchTimeout;

  static const _hitTtlMs = 6 * 60 * 60 * 1000;
  static const _missTtlMs = 24 * 60 * 60 * 1000;
  static const _domesticSources = <AggregatorSource>{
    AggregatorSource.qq,
    AggregatorSource.netease,
    AggregatorSource.kugou,
    AggregatorSource.kuwo,
  };

  final Map<String, _MatchCacheEntry> _cache = {};
  final Set<String> _bypassedOnce = {};
  final Set<String> _lastServedOnline = {};

  /// 若上一次实际走的是 L2/L3 在线源且播放失败，标记本次绕过并回退原文件。
  bool bypassOnlineForTrack(String trackId) {
    if (trackId.isEmpty) return false;
    if (!_lastServedOnline.remove(trackId)) return false;
    return _bypassedOnce.add(trackId);
  }

  /// 本次播放强制走原文件（不绕过永远记住）。
  void forceOriginalOnce(String trackId) {
    if (trackId.isEmpty) return;
    _bypassedOnce.add(trackId);
    _lastServedOnline.remove(trackId);
  }

  /// L2（免登录国内在线源）→ L3（QQ Cookie 登录源）。
  /// 命中时返回可播放直链和来源标签；未命中/超时/已绕过时返回 null，交由调用方回退 L4/L5。
  Future<({String url, String label})?> resolveDomestic(Track track) async {
    if (_bypassedOnce.remove(track.id)) {
      _lastServedOnline.remove(track.id);
      return null;
    }

    // L2：免登录国内在线源（排除 YouTube 与 B站）
    try {
      final hit = await _resolveL2(track).timeout(searchTimeout);
      if (hit != null) {
        _lastServedOnline.add(track.id);
        return hit;
      }
    } on Object {
      // 超时或出错，平滑降级到 L3。
    }

    // L3：QQ 音乐 Cookie 登录源（若已配置）
    final qqCookie = _resolveQqCookie;
    if (qqCookie != null) {
      try {
        final hit = await qqCookie(track).timeout(searchTimeout);
        if (hit != null && hit.url.startsWith('http')) {
          _lastServedOnline.add(track.id);
          return hit;
        }
      } on Object {
        // 超时或 Cookie 失效，回退 L4/L5 原文件。
      }
    }

    _lastServedOnline.remove(track.id);
    return null;
  }

  Future<({String url, String label})?> _resolveL2(Track track) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final cached = _cache[track.id];
    AggregatorTrack? picked;
    if (cached != null && cached.expiresAtMs > now) {
      picked = cached.track;
      if (picked == null) return null;
    } else {
      final split = splitArtistTitle(track.title, track.displayArtist);
      final keyword =
          split.artist.isEmpty ? split.title : '${split.title} ${split.artist}';
      if (keyword.trim().isEmpty) return null;
      final candidates = await _aggregator.search(
        keyword,
        sources: _domesticSources,
        limitPerSource: 8,
      );
      picked = pickBestDomesticMatch(track, candidates);
      _cache[track.id] = _MatchCacheEntry(
        track: picked,
        expiresAtMs: now + (picked != null ? _hitTtlMs : _missTtlMs),
      );
      if (picked == null) return null;
    }

    final resolved = await _aggregator.resolveUrl(picked);
    if (!resolved.url.startsWith('http')) return null;
    return (url: resolved.url, label: sourceDisplayLabel(picked.source));
  }
}
