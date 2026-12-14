// 封面的网页那一支——还没有（design.md §23.4：服务给的是 `/api/cover?…`，
// 画 Image.network；§23.8 第 6 步）。先占着名字，让开关文件两边一致、共用的
// 代码（track_cover / playlist_cover / albums_page / player_page）在网页上编得过。
import 'package:material_ui/material_ui.dart';

Widget coverImage(
  String path, {
  double? width,
  double? height,
  int? cacheWidth,
  ImageErrorWidgetBuilder? errorBuilder,
}) =>
    throw UnsupportedError('网页上的封面还没有接（design.md §23.8 第 6 步）');
