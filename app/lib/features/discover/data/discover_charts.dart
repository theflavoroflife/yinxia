// 免登录公开中文榜单（热歌榜 / 新歌榜 / 飙升榜 / 原创榜）客户端。
// 纯 Dart，不碰 dart:io / package:web，播放直接复用现有 AggregatorClient 与自动换源。
library;

import 'dart:convert';

import '../../downloads/aggregator_client.dart';
import '../../downloads/aggregator_models.dart';

/// 榜单摘要定义。
class DiscoverChart {
  const DiscoverChart({
    required this.id,
    required this.title,
    required this.subtitle,
  });

  final String id;
  final String title;
  final String subtitle;
}

/// 预设四个高频公开中文榜单。
const kDiscoverCharts = <DiscoverChart>[
  DiscoverChart(id: '3778678', title: '热歌榜', subtitle: '华语流行热度风向标'),
  DiscoverChart(id: '3779629', title: '新歌榜', subtitle: '近期上线新歌精选'),
  DiscoverChart(id: '19723756', title: '飙升榜', subtitle: '热度上升最快单曲'),
  DiscoverChart(id: '2884035', title: '原创榜', subtitle: '独立音乐与原创佳作'),
];

/// 拉取指定公开榜单的曲目列表（最多 [limit] 首）。
Future<List<AggregatorTrack>> fetchDiscoverChartTracks(
  AggHttpGet httpGet,
  String chartId, {
  int limit = 50,
}) async {
  final uri = Uri.https('music.163.com', '/api/playlist/detail', {
    'id': chartId,
  });
  final resp = await httpGet(uri, const {
    'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
            '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
    'Referer': 'https://music.163.com/',
  });
  if (resp.statusCode != 200) return const [];
  final data = jsonDecode(resp.body);
  if (data is! Map<String, dynamic> || data['code'] != 200) return const [];
  final tracks = ((data['result'] as Map?)?['tracks'] as List?) ?? const [];
  final out = <AggregatorTrack>[];
  for (final item in tracks) {
    if (item is! Map<String, dynamic>) continue;
    final id = '${item['id'] ?? ''}'.trim();
    final name = (item['name'] as String? ?? '').trim();
    if (id.isEmpty || name.isEmpty) continue;
    final artists = ((item['artists'] as List?) ?? const [])
        .whereType<Map>()
        .map((a) => (a['name'] as String? ?? '').trim())
        .where((s) => s.isNotEmpty)
        .join(' / ');
    final album = (item['album'] as Map?)?['name'] as String? ?? '';
    var cover = (item['album'] as Map?)?['picUrl'] as String? ?? '';
    if (cover.startsWith('http://')) {
      cover = 'https://${cover.substring(7)}';
    }
    final durMs = (item['duration'] as num?)?.toInt() ?? 0;
    out.add(AggregatorTrack(
      source: AggregatorSource.netease,
      id: id,
      title: name,
      artist: artists,
      album: album,
      durationSec: durMs ~/ 1000,
      ext: 'mp3',
      coverUrl: cover,
    ));
    if (out.length >= limit) break;
  }
  return out;
}
