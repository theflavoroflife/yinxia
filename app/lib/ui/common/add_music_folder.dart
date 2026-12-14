// 「添加音乐文件夹」按平台各一份（design.md §23.4、§23.8 第 5 步）：选目录
// 要 dart:io / file_selector / 手机的存储桥，网页上没有；歌库空状态的按钮
// （songs_page.dart）和壳的 Ctrl+O（§7.5）经这个开关文件拿。
export 'add_music_folder_stub.dart'
    if (dart.library.io) 'add_music_folder_io.dart';
