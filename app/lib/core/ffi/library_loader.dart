// 把核心共享库找出来并 dlopen。单独拆一个文件，是因为"库在哪"完全是打包
// 问题（design.md §9），和 CoreClient 的调用语义没有关系，混在一起会让
// core_client.dart 里一半篇幅在讲路径。
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../platform/yx_platform.dart';

/// 找不到核心库时抛这个，而不是让 `DynamicLibrary.open` 原始的
/// "The specified module could not be found." 冒到 UI——那句话不告诉任何人
/// 该去哪儿放文件。这里把试过的路径一起带上。
class CoreLibraryNotFound implements Exception {
  CoreLibraryNotFound(this.attempted, this.cause, [this.errors = const []]);

  /// 按顺序试过的候选路径/库名。
  final List<String> attempted;

  /// 最后一次 `DynamicLibrary.open` 的失败原因。
  final Object? cause;

  /// 每个候选各自的失败原因（`候选 -> 原因`），顺序和 [attempted] 一致。
  /// 只看最后一条会误导：最后一个候选是开发形态的构建目录，它的"文件不存在"
  /// 完全不代表发布形态（可执行文件旁边）也找不到——2026-11-30 CI 冒烟就
  /// 被这一条带偏过一次。
  final List<String> errors;

  @override
  String toString() {
    final attemptedText = attempted.map((p) => '  - $p').join('\n');
    final errorsBlock = errors.isEmpty
        ? ''
        : yxTr('逐个失败原因：\n{errors}\n', {
            'errors': errors.map((e) => '  - $e').join('\n'),
          });
    return yxTr(
      '找不到音匣核心库（yinxia_core）。已尝试：\n'
      '{attempted}\n'
      '{errors}'
      '最后一次失败：{cause}\n'
      '开发时可以用环境变量 {envVar} 指定绝对路径，'
      '例如 {envVar}=G:/EvolMusic/build/core/libyinxia_core.dll',
      {
        'attempted': attemptedText,
        'errors': errorsBlock,
        'cause': cause,
        'envVar': kCoreLibraryEnvVar,
      },
    );
  }
}

/// 覆盖库路径的环境变量。测试和 `flutter run` 都靠它指向 CMake 的构建产物，
/// 免得为了跑一次就先把 dll 拷到 runner 目录。
const String kCoreLibraryEnvVar = 'YINXIA_CORE_LIB';

/// 打开核心共享库。[overridePath] 优先级最高（测试直接传），其次是
/// 环境变量，最后才是各平台的默认查找。
ffi.DynamicLibrary openCoreLibrary({String? overridePath}) {
  final explicit = overridePath ?? YxPlatform.environment[kCoreLibraryEnvVar];
  if (explicit != null && explicit.isNotEmpty) {
    // 显式指定了就**不做回退**：路径写错时直接报错，比悄悄加载到另一个版本好。
    return ffi.DynamicLibrary.open(explicit);
  }

  // iOS 上核心是静态链进 Runner 的（没有单独的 .dylib 可以 dlopen），
  // 符号直接在进程里。
  if (YxPlatform.isIOS) return ffi.DynamicLibrary.process();

  final candidates = _candidates();
  Object? lastError;
  final errors = <String>[];
  for (final candidate in candidates) {
    try {
      return ffi.DynamicLibrary.open(candidate);
    } on ArgumentError catch (e) {
      lastError = e;
      errors.add('$candidate -> $e');
    } on Exception catch (e) {
      lastError = e;
      errors.add('$candidate -> $e');
    }
  }
  throw CoreLibraryNotFound(
      candidates, lastError ?? 'no candidate paths', errors);
}

/// [openCoreLibrary] 实际会按顺序试的候选。公开出来只给测试用：发布形态的
/// 候选排在最前这件事是一次 CI 事故换来的（2026-11-30 静默安装后启动，
/// 核心没起来），值得钉在用例里。
List<String> coreLibraryCandidates() => _candidates();

/// 按优先级列出候选。发布形态排在最前：库和可执行文件在同一个目录，
/// 用**可执行文件的绝对路径**拼出来（见 [YxPlatform.resolvedExecutable]）。
/// 后面的裸库名是给 Android 的（APK 装进 nativeLibraryDir，见 §9.2，系统
/// loader 自己找得到）；最后是开发形态——从 app/ 跑 `flutter run` /
/// `flutter test` 时去 CMake 的构建目录里捞。
List<String> _candidates() {
  final names = _libraryNames();
  final result = <String>[];

  // Windows 上裸库名能不能找到，取决于 loader 的搜索顺序（应用目录 / cwd /
  // PATH）。换一种拉起方式就可能摸不到：2026-11-30 CI 静默安装后启动，
  // 进程活着但核心起不来，报「找不到核心库」，而 dll 就躺在 exe 旁边。
  // 别赌搜索顺序，直接给绝对路径。Android 的库在 nativeLibraryDir 而不是
  // 可执行文件旁边，所以这条只给桌面端。
  if (YxPlatform.isWindows) {
    final exeDir = File(YxPlatform.resolvedExecutable).parent.path;
    for (final name in names) {
      result.add('$exeDir${YxPlatform.pathSeparator}$name');
    }
  }

  result.addAll(names);

  // 开发构建目录：G:/EvolMusic/build/core/，而 cwd 通常是 G:/EvolMusic/app/。
  // build-notaglib 也列进来，这样跑降级构建时不用改环境变量。
  for (final buildDir in const ['../build/core', '../build-notaglib/core']) {
    for (final name in names) {
      result.add('$buildDir/$name');
    }
  }
  return result;
}

/// 同一个平台上可能有两种文件名：MSVC 产出 `yinxia_core.dll`，
/// MinGW/GCC 会自动加 `lib` 前缀产出 `libyinxia_core.dll`。两个都试。
List<String> _libraryNames() {
  if (YxPlatform.isWindows) {
    return const ['yinxia_core.dll', 'libyinxia_core.dll'];
  }
  if (YxPlatform.isMacOS) return const ['libyinxia_core.dylib'];
  // Android / Linux
  return const ['libyinxia_core.so'];
}
