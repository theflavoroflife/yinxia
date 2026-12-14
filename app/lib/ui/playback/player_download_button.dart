// 播放页上的下载按钮按平台各一份（design.md §23.4、§23.8 第 5 步）：把远程
// 音乐源上的歌下载到本机要看下载目录、下载器的几个 provider，一路 import 到
// dart:io；网页上不下载（歌曲在电脑上，浏览器只经服务读）。播放页
// （player_page.dart）只从这个开关文件拿。
export 'player_download_button_stub.dart'
    if (dart.library.io) 'player_download_button_io.dart';
