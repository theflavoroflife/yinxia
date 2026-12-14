// 播放页的歌词从哪来（design.md §6.2、§23.4「三种手法」第 2 条）：电脑 / 手机上
// 依次是在 App 里改过的那份、本地（同名 .lrc / 内嵌）、在线歌词；网页上只要核心给
// 的那一份（经 WebCoreClient 问电脑上的核心，读的是电脑上的文件），没有改歌词、
// 没有在线搜索（§23.4）。player_providers.dart 把它转出去——用它的地方（播放页、
// 悬浮歌词、歌词编辑器）不用知道是哪一档。
export 'lyrics_provider_stub.dart'
    if (dart.library.io) 'lyrics_provider_io.dart';
