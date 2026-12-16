// 播放地址的原生那一支：就是 TrackResolver.resolve。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../features/sources/providers.dart' show trackResolverProvider;

final trackPathResolverProvider =
    Provider<Future<String?> Function(String trackId, {bool interactive})>(
        (ref) => ref.watch(trackResolverProvider).resolve);
