// 播放地址的网页那一支（design.md §23.4）：到第 6 步换成 `/api/audio/{id}`，
// 现在先给一个调到就抛错的——拼装 PlayerService 时只是把它交进去，不会调。
import 'package:flutter_riverpod/flutter_riverpod.dart';

final trackPathResolverProvider =
    Provider<Future<String?> Function(String trackId)>((ref) {
  return (trackId) async =>
      throw UnsupportedError('网页上的播放地址到第 6 步才接（design.md §23.8）');
});
