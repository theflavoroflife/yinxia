// §15.6：TranscodeRepository（transcode.*）的 Riverpod 层。进度/完成
// 走事件（§4.3），对话框订阅事件流实时刷，这里只挂仓库本身——转码没有
// 「跨页面共享的列表状态」，每个入口只跟踪自己起的那个任务。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../library/providers.dart' show coreClientProvider;
import 'data/transcode_repository.dart';

final transcodeRepositoryProvider = Provider<TranscodeRepository>(
  (ref) => TranscodeRepository(ref.watch(coreClientProvider)),
);

/// 显式指定 ffmpeg 的路径（§6.6：App 侧可以通过入参指定，绕过
/// transcode.md §6 的自动查找）。null = 自动查找。生产上留给设置页
/// （用户自己装的 ffmpeg 不在 PATH 里的时候指一下）；widget 用例拿它
/// 注入构建树里的假 ffmpeg（core_test_util 的 fakeFfmpegPath），不然
/// 用例跑不跑得起来取决于这台机器装没装真 ffmpeg。
final transcodeFfmpegPathProvider = Provider<String?>((ref) => null);
