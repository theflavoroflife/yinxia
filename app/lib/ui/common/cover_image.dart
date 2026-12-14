// 封面怎么画（design.md §23.4「三种手法」第 2 条）：电脑 / 手机上封面的路径是
// 核心封面缓存里的缩略图文件，画 Image.file；网页上服务把 `cover.get` 回的路径
// 改写成了完整的 `/api/cover?…` 地址（§23.2），要画 Image.network——那一支到
// 第 6 步再接，现在 stub 里直接抛。列表里的小封面、歌单拼图、专辑网格 / 详情、
// 播放页的唱片都经这里拿，共用的那几个文件自己不 import dart:io。
export 'cover_image_stub.dart' if (dart.library.io) 'cover_image_io.dart';
