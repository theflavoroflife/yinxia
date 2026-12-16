// 界面上开关桌面悬浮歌词的共用入口（design.md §7.8）：播放栏的「词」、播放页
// 标题栏的按钮都走这里。开关本身在 playback/floating_lyrics.dart
// （`setFloatingLyrics`），这一层多的是两句提示——不然「点了没反应」和「打开了
// 但现在没歌可显示」分不清。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../playback/floating_lyrics.dart';
import '../../playback/player_providers.dart';

/// 开 / 关桌面悬浮歌词。打开的时候有两种情况要说一声：这台设备上没有这个
/// 功能（没打开），或者现在没有在播的歌（打开了，但要有带歌词的歌才看得见）。
Future<void> toggleFloatingLyrics(BuildContext context, WidgetRef ref) async {
  final controller = ref.read(floatingLyricsControllerProvider);
  final turningOn = !controller.enabled.value;
  final on = await setFloatingLyrics(ref, turningOn);
  if (!context.mounted) return;
  if (turningOn && !on) {
    _toast(context, context.tr('这台设备上用不了桌面歌词'));
  } else if (turningOn && ref.read(playerServiceProvider).currentId == null) {
    _toast(context, context.tr('桌面歌词已打开：播放带歌词的歌曲时，会显示在屏幕下方'));
  }
}

void _toast(BuildContext context, String text) {
  ScaffoldMessenger.maybeOf(context)
      ?.showSnackBar(SnackBar(content: Text(text)));
}
