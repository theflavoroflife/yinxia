// 封面怎么画（design.md §23.4「三种手法」第 2 条）：电脑 / 手机上封面的路径是
// 核心封面缓存里的缩略图文件，画 Image.file（cover_image_io.dart）；网页上服务把
// `cover.get` 回的路径改写成了完整的 `/api/cover?…` 地址（§23.2），画 Image.network
// （cover_image_web.dart）。列表里的小封面、歌单拼图、专辑网格 / 详情、播放页的唱片
// 都经这里拿，共用的那几个文件自己不 import dart:io。
//
// 条件 import 的分析器只看写在最前面的那一条地址（design.md §23.4 末尾）：两边对外
// 的东西一样，都只有 coverImage 这一个函数。
export 'cover_image_web.dart' if (dart.library.io) 'cover_image_io.dart';
