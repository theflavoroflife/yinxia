// 改标签、转换格式的网页那一支（design.md §23.4）：网页上都不做。各入口按下面
// 两个常量不出这两项，这两个函数照理不会被调到。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/track.dart';

const transcodeAvailable = false;
const tagEditSupported = false;

Future<bool> showTagEditDialog(
  BuildContext context,
  WidgetRef ref, {
  required List<Track> tracks,
  String? title,
}) async {
  throw UnsupportedError('网页上不改标签（design.md §23.4）');
}

Future<void> showTranscodeDialog(
  BuildContext context, {
  required List<String> inputs,
  required String title,
}) async {
  throw UnsupportedError('网页上不转换格式（design.md §23.4）');
}
