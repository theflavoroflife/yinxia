// 设置页自己的 provider。§7.2 的设置项里 M2 只落地两块：音乐目录
// （roots 管理）和关于（app.info）。曲源/音质/转码/同步等条目跟着
// M5/M6 的功能一起长出来，现在摆了也是死链接。
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ffi/core_methods.dart';
import '../library/providers.dart' show coreClientProvider;

/// `app.info`：名称 / ABI 版本 / 数据目录 / 数据库路径（§4.2）。
/// 这也是 M1 验收页保留下来的唯一去处。
final appInfoProvider = FutureProvider.autoDispose<Map<String, dynamic>>((ref) async {
  return ref.watch(coreClientProvider).call(CoreMethods.appInfo);
});
