// 已缓存名单的网页那一支（design.md §23.4）：网页上不做缓存，永远为空。
import 'package:flutter_riverpod/flutter_riverpod.dart';

final cachedTrackIdsProvider = FutureProvider<Set<String>>((ref) async {
  return const <String>{};
});
