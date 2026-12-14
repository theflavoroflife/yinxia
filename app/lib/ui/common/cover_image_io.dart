// 封面的原生那一支（design.md §23.4）：一张本地的缩略图文件。
import 'dart:io';

import 'package:material_ui/material_ui.dart';

/// 画一张本地封面文件，铺满给定的 [width] / [height]（null 时由外层的约束
/// 决定）。[cacheWidth] 按显示大小解码——列表 / 网格里几十张一起解码，别按
/// 原图。文件没了（封面缓存被清）走 [errorBuilder]，不画红屏。
Widget coverImage(
  String path, {
  double? width,
  double? height,
  int? cacheWidth,
  ImageErrorWidgetBuilder? errorBuilder,
}) =>
    Image.file(
      File(path),
      width: width,
      height: height,
      fit: BoxFit.cover,
      cacheWidth: cacheWidth,
      errorBuilder: errorBuilder,
    );
