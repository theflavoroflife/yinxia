// 「碰歌曲文件」的两个动作——改标签（FR-1.9）、转换格式（FR-3.11 / §6.6）——的
// 开关（design.md §23.4）。电脑 / 手机上是原来的两个对话框（ui/library/
// tag_edit_dialog.dart、ui/transcode/transcode_dialog.dart）；网页上都不做：
// 两个 `…Supported` 为假，各入口（曲目行菜单、专辑页）据此不出，函数本身只是
// 占着名字。文件夹页、设置页只有原生才有，照旧直接 import 那两个对话框。
export 'track_file_actions_stub.dart'
    if (dart.library.io) 'track_file_actions_io.dart';
