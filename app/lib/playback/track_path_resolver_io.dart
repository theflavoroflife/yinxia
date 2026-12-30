// 播放地址与下一首预缓存的原生那一支：直接委托 TrackResolver。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../features/sources/providers.dart' show trackResolverProvider;

typedef TrackPrefetcher = ({
  Future<void> Function(String trackId) prefetch,
  void Function() cancel,
});

final trackPathResolverProvider =
    Provider<Future<String?> Function(String trackId, {bool interactive})>(
        (ref) => ref.watch(trackResolverProvider).resolve);

final trackPrefetcherProvider = Provider<TrackPrefetcher>((ref) {
  final resolver = ref.watch(trackResolverProvider);
  return (prefetch: resolver.prefetch, cancel: resolver.cancelPrefetch);
});

final trackOfflinePlayableProvider =
    Provider<Future<bool> Function(String trackId)>(
        (ref) => ref.watch(trackResolverProvider).isPlayableOffline);

final trackVariantBypassProvider = Provider<bool Function(String trackId)>(
    (ref) => ref.watch(trackResolverProvider).bypassVariantForTrack);
