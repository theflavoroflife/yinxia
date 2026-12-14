// 封面的网页那一支（design.md §23.4）：网页服务把 `cover.get` 回的路径改写成了一个
// 完整的网址（`/api/cover?…`，features/webservice/web_sanitizers.dart），这里就画
// Image.network。网页和接口同源，会话是 HttpOnly 的 cookie，取图片时浏览器自己带上；
// 取不到（没配对了）走 [errorBuilder]，和文件没了是同一条路。
import 'package:material_ui/material_ui.dart';

Widget coverImage(
  String path, {
  double? width,
  double? height,
  int? cacheWidth,
  ImageErrorWidgetBuilder? errorBuilder,
}) =>
    Image.network(
      path,
      width: width,
      height: height,
      fit: BoxFit.cover,
      cacheWidth: cacheWidth,
      errorBuilder: errorBuilder,
    );
