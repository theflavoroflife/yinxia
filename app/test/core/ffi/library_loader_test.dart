// 核心库的"去哪儿找"规则（2026-11-30 CI 冒烟事故的回归用例）。
//
// 事故：静默安装之后启动，安装目录里明明是 exe + libyinxia_core.dll 并排，
// 进程也活着，核心却没起来——报「找不到核心库」。裸库名能不能被 Windows
// loader 找到取决于它的搜索顺序（应用目录 / cwd / PATH），换个拉起方式就
// 可能摸不到。所以发布形态必须是**可执行文件旁边的绝对路径**，而且排在
// 最前面。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/ffi/library_loader.dart';

void main() {
  group('coreLibraryCandidates', () {
    test('发布形态（可执行文件旁边）排在最前，且是绝对路径', () {
      final candidates = coreLibraryCandidates();

      if (Platform.isWindows) {
        final exeDir = File(Platform.resolvedExecutable).parent.path;
        expect(candidates, hasLength(8)); // 2 绝对 + 2 裸名 + 2×2 构建目录
        expect(candidates[0], '$exeDir${Platform.pathSeparator}yinxia_core.dll');
        expect(candidates[1],
            '$exeDir${Platform.pathSeparator}libyinxia_core.dll');
        // 裸名还留着：Android 靠它（nativeLibraryDir 由系统 loader 负责）。
        expect(candidates.sublist(2, 4), ['yinxia_core.dll', 'libyinxia_core.dll']);
      } else {
        // 非 Windows 桌面/移动端：裸名在最前（rpath / nativeLibraryDir）。
        expect(candidates.first, isNot(contains(Platform.pathSeparator)));
      }

      // 开发形态的构建目录永远在最后兜底：从 app/ 跑 flutter run / test。
      expect(candidates, contains('../build/core/libyinxia_core.dll'));
      expect(candidates, contains('../build-notaglib/core/libyinxia_core.dll'));
    });

    test('都在构建目录之后不再有别的候选', () {
      final candidates = coreLibraryCandidates();
      final devStart =
          candidates.indexWhere((p) => p.startsWith('../build/core/'));
      expect(devStart, isNonNegative);
      expect(candidates.sublist(devStart),
          everyElement(startsWith('../build')));
    });
  });

  group('CoreLibraryNotFound', () {
    test('把每个候选各自的失败原因都写出来', () {
      final e = CoreLibraryNotFound(
        const ['C:/x/yinxia_core.dll', '../build/core/libyinxia_core.dll'],
        'last',
        const ['C:/x/yinxia_core.dll -> error 126', '../build/core/libyinxia_core.dll -> error 126'],
      );
      final text = e.toString();
      expect(text, contains('C:/x/yinxia_core.dll -> error 126'));
      expect(text, contains('../build/core/libyinxia_core.dll -> error 126'));
      expect(text, contains('逐个失败原因'));
      expect(text, contains(kCoreLibraryEnvVar));
    });

    test('没有逐条原因时不留空标题', () {
      final e = CoreLibraryNotFound(const ['x.dll'], 'last');
      expect(e.toString(), isNot(contains('逐个失败原因')));
    });
  });
}
