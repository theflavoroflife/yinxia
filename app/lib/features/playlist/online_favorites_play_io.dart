// 原生端在线收藏直链解析：走 AggregatorClient + StreamRelay（YouTube 分片代理 / B站 Referer）。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../downloads/aggregator_models.dart';
import '../downloads/aggregator_providers.dart'
    show aggregatorClientProvider, streamRelayProvider;
import 'online_favorites.dart';

Future<String> Function() onlineFavoriteUrlResolver(
  WidgetRef ref,
  OnlineFavoriteTrack fav,
) =>
    () async {
      final client = ref.read(aggregatorClientProvider);
      final relay = ref.read(streamRelayProvider);
      final resolved = await client.resolveUrl(fav.toAggregatorTrack());
      if (fav.source == AggregatorSource.youtube) {
        return relay.wrap(resolved.url, useProxy: true, chunked: true);
      }
      if (fav.source == AggregatorSource.bilibili) {
        return relay.wrap(
          resolved.url,
          headers: const {
            'Referer': 'https://www.bilibili.com/',
            'User-Agent':
                'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
                    '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
          },
        );
      }
      return resolved.url;
    };
