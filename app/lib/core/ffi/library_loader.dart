// 把核心共享库找出来并 dlopen。单独拆一个文件，是因为"库在哪"完全是打包
// 问题（design.md §9），和 CoreClient 的调用语义没有关系，混在一起会让
// core_client.dart 里一半篇幅在讲路径。
import 'dart:ffi' as ffi;
import 'dart:io';

/// 找不到核心库时抛这个，而不是让 `DynamicLibrary.open` 原始的
/// "The specified module could not be found." 冒到 UI——那句话不告诉任何人
/// 该去哪儿放文件。这里把试过的路径一起带上。
class CoreLibraryNotFound implements Exception {
  CoreLibraryNotFound(this.attempted, this.cause);

  /// 按顺序试过的候选路径/库名。
  final List<String> attempted;

  /// 最后一次 `DynamicLibrary.open` 的失败原因。
  final Object cause;

  @override
  String toString() => '找不到音匣核心库（yinxia_core）。已尝试：\n'
      '${attempted.map((p) => '  - $p').join('\n')}\n'
      '最后一次失败：$cause\n'
      '开发时可以用环境变量 $kCoreLibraryEnvVar 指定绝对路径，'
      '例如 $kCoreLibraryEnvVar=G:/EvolMusic/build/core/libyinxia_core.dll';
}

/// 覆盖库路径的环境变量。测试和 `flutter run` 都靠它指向 CMake 的构建产物，
/// 免得为了跑一次就先把 dll 拷到 runner 目录。
const String kCoreLibraryEnvVar = 'YINXIA_CORE_LIB';

/// 打开核心共享库。[overridePath] 优先级最高（测试直接传），其次是
/// 环境变量，最后才是各平台的默认查找。
ffi.DynamicLibrary openCoreLibrary({String? overridePath}) {
  final explicit = overridePath ?? Platform.environment[kCoreLibraryEnvVar];
  if (explicit != null && explicit.isNotEmpty) {
    // 显式指定了就**不做回退**：路径写错时直接报错，比悄悄加载到另一个版本好。
    return ffi.DynamicLibrary.open(explicit);
  }

  // iOS 上核心是静态链进 Runner 的（没有单独的 .dylib 可以 dlopen），
  // 符号直接在进程里。
  if (Platform.isIOS) return ffi.DynamicLibrary.process();

  final candidates = _candidates();
  Object? lastError;
  for (final candidate in candidates) {
    try {
      return ffi.DynamicLibrary.open(candidate);
    } on ArgumentError catch (e) {
      lastError = e;
    } on Exception catch (e) {
      lastError = e;
    }
  }
  throw CoreLibraryNotFound(candidates, lastError ?? 'no candidate paths');
}

/// 按优先级列出候选。裸库名放最前面：那是**发布形态**——库和可执行文件在
/// 同一个目录（Windows），或者由 APK/AppBundle 装进 nativeLibraryDir
/// （Android，见 §9.2），系统 loader 自己找得到。后面的相对路径是
/// **开发形态**：从 app/ 跑 `flutter run` / `flutter test` 时，去 CMake
/// 的构建目录里捞。
List<String> _candidates() {
  final names = _libraryNames();
  final result = <String>[...names];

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
  if (Platform.isWindows) return const ['yinxia_core.dll', 'libyinxia_core.dll'];
  if (Platform.isMacOS) return const ['libyinxia_core.dylib'];
  // Android / Linux
  return const ['libyinxia_core.so'];
}
