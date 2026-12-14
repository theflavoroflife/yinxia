// §15.6：TranscodeRepository（transcode.*）的 Riverpod 层。进度/完成
// 走事件（§4.3），对话框订阅事件流实时刷，这里只挂仓库本身——转码没有
// 「跨页面共享的列表状态」，每个入口只跟踪自己起的那个任务。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../config/providers.dart';
import '../../platform/yx_platform.dart';
import '../library/providers.dart' show coreClientProvider;
import 'data/mflac_converter.dart';
import 'data/transcode_repository.dart';

final transcodeRepositoryProvider = Provider<TranscodeRepository>(
  (ref) => TranscodeRepository(ref.watch(coreClientProvider)),
);

/// 显式指定 ffmpeg 的路径（§6.6：App 侧可以通过入参指定，绕过
/// transcode.md §6 的自动查找）。null = 自动查找。来源是 config.json
/// `transcode.ffmpeg`（§8.2，设置页「转码」卡片写）；widget 用例 override
/// 它注入构建树里的假 ffmpeg（core_test_util 的 fakeFfmpegPath）——
/// override 的优先级比读配置高，用例不受这台机器的 config 影响。
final transcodeFfmpegPathProvider = Provider<String?>((ref) {
  final path = ref.watch(appConfigProvider).transcodeFfmpeg;
  return path.isEmpty ? null : path;
});

/// §6.6：从实际运行的 yinxia.exe 定位随包安装的工具，与启动目录无关。
final bundledMflacToolsProvider = Provider.autoDispose<MflacTools?>(
  (ref) =>
      MflacConverter.bundledTools(File(YxPlatform.resolvedExecutable).parent),
);
