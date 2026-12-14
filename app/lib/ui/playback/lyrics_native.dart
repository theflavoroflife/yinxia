// 歌词这块里只有原生才有的几样（design.md §6.2、§23.4）：在线歌词的开关和服务、
// 「保存到歌曲旁边」、在 App 里改歌词的编辑器。网页上都没有（§23.4：在线歌词和
// 改歌词不在网页上做，歌曲文件在电脑上）——那一支给的是「关着的开关」和会抛的
// 占位，播放页 / 歌词区据此不出那几个按钮。共用的 lyrics_view / player_page 只
// import 这个文件。
export 'lyrics_native_stub.dart' if (dart.library.io) 'lyrics_native_io.dart';
