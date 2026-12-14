// 缓存动作的网页那一支（design.md §23.4）：网页上不做缓存。菜单里不出这两项
// （trackCacheSupported 为假），这个函数照理不会被调到。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/track.dart';

const trackCacheSupported = false;

Future<void> cacheTracks(
  BuildContext context,
  WidgetRef ref,
  List<Track> tracks, {
  required bool remove,
}) async {
  throw UnsupportedError('网页上不做缓存（design.md §23.4）');
}
