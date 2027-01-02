// LenoMusic 风格的免登录多源聚合模型（酷我 / QQ 聚合 / 音乐库）。
// 纯 Dart，不碰 dart:io / package:web，与现有 QQ Cookie 下载器完全隔离。
library;

import 'qq_music_sign.dart';

/// 聚合搜索数据源。
enum AggregatorSource {
  qq(code: 'qq', label: 'QQ'),
  netease(code: 'netease', label: '网易云'),
  kugou(code: 'kugou', label: '酷狗'),
  kuwo(code: 'kuwo', label: '酷我'),
  yinyueku(code: 'yinyueku', label: '音乐库'),
  bilibili(code: 'bilibili', label: 'B站'),
  youtube(code: 'youtube', label: 'YouTube');

  const AggregatorSource({required this.code, required this.label});

  final String code;
  final String label;
}

/// 聚合搜索返回的一条歌曲摘要。
class AggregatorTrack {
  const AggregatorTrack({
    required this.source,
    required this.id,
    required this.title,
    required this.artist,
    this.album = '',
    this.durationSec = 0,
    this.ext = '',
    this.sizeBytes = 0,
    this.coverUrl = '',
    this.directUrl = '',
    this.extra = const {},
  });

  final AggregatorSource source;
  final String id;
  final String title;
  final String artist;
  final String album;
  final int durationSec;
  final String ext;
  final int sizeBytes;
  final String coverUrl;
  final String directUrl;

  /// 数据源私有附加字段（例如音乐库的 `usrc`/`sign`/`lyricId`）。
  final Map<String, String> extra;

  String get uniqueKey => '${source.code}:$id';

  String get fileStem => sanitizeAudioFileName(artist, title);

  String fileNameFor(String resolvedExt) {
    final e = resolvedExt.trim().isEmpty ? 'mp3' : resolvedExt.trim();
    return '$fileStem.$e';
  }

  String get lrcFileName => '$fileStem.lrc';
}

/// 解析得到的免登录直链（供在线试听与下载复用）。
class AggregatorResolved {
  const AggregatorResolved({
    required this.url,
    required this.ext,
    this.sizeBytes = 0,
    this.via = '',
  });

  final String url;
  final String ext;
  final int sizeBytes;
  final String via;
}

class AggregatorException implements Exception {
  const AggregatorException(this.message);
  final String message;
  @override
  String toString() => message;
}
