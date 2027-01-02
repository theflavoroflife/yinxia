// 网页端在线收藏直链解析：经 Cloudflare Worker（webAggregatorApiProvider）。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ui/web/web_online_search_page.dart' show webAggregatorApiProvider;
import '../downloads/aggregator_models.dart';
import 'online_favorites.dart';

Future<String> Function() onlineFavoriteUrlResolver(
  WidgetRef ref,
  OnlineFavoriteTrack fav,
) =>
    () async {
      final api = ref.read(webAggregatorApiProvider);
      if (api == null || !api.isConfigured) {
        throw const AggregatorException('网页端未配置在线搜歌服务');
      }
      final resolved = await api.resolve(fav.toAggregatorTrack());
      return resolved.url;
    };
