// §7.4「提示导出日志」的启动检测用例：上次会话留下崩溃记录 → 壳弹出
// 引导，记账后不再弹。对真 DLL（AppShell 要建 SongsPage，绕不开核心，
// 同 app_shell_mobile_test 的立场）。「导出日志…」按钮会开系统目录
// 选择器（平台通道，出不了 testWidgets），只测「知道了」这条——导出
// 动作本身（exportDiagnostics → exportLogs）在纯 IO 用例和设置页
// 用例里覆盖。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/features/library/providers.dart' show coreClientProvider;
import 'package:yinxia/features/settings/diagnostics.dart';
import 'package:yinxia/features/settings/providers.dart';
import 'package:yinxia/ui/app_shell.dart';

import '../core_test_util.dart';
import '../fake_player.dart';

void main() {
  group('启动崩溃提示（§7.4）',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    String p(String a, String b) => '$a${Platform.pathSeparator}$b';

    /// 建一个壳：真核心 + 假播放后端 + appInfo 盖成给定的 dataDir。
    Future<CoreFixture> pumpShell(WidgetTester tester, String dataDir) async {
      final f = await CoreFixture.open(registerTeardown: false);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          coreClientProvider.overrideWithValue(f.core),
          appInfoProvider.overrideWith((ref) async => {'dataDir': dataDir}),
          ...fakePlayerOverrides(),
        ],
        child: const MaterialApp(home: AppShell()),
      ));
      // appInfo 是异步回话 + 监听后还要过一帧才弹：泵到安静。
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
      return f;
    }

    testWidgets('有没提示过的崩溃记录 → 弹引导；知道了 → 记账收摊',
        (tester) async {
      // dataDir 指向临时目录，crash\ 里种两份「上次会话」的记录——一份
      // Dart 侧（flutter-*）一份核心侧（core-*，crash_record.h 兜底写的），
      // 跨语言的两种前缀同一条管道。
      final dataDir = Directory.systemTemp.createTempSync('yinxia_prompt_');
      addTearDown(() => dataDir.deleteSync(recursive: true));
      final crashDir = Directory(p(dataDir.path, 'crash'))..createSync();
      File(p(crashDir.path, 'flutter-20261129-235959-01.txt'))
          .writeAsStringSync('boom');
      File(p(crashDir.path, 'core-20261130-101010-02.txt'))
          .writeAsStringSync('boom 2');

      final f = await pumpShell(tester, dataDir.path);

      expect(find.text('上次似乎异常退出了'), findsOneWidget);
      expect(find.textContaining('2 份崩溃记录'), findsOneWidget);

      await tester.tap(find.text('知道了'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
      expect(find.text('上次似乎异常退出了'), findsNothing);
      // 记账落盘：再来一次启动检测（纯函数直接问）已经没有可报的。
      expect(previousCrashes(crashDir.path), isEmpty);
      // 文件本体还在 crash\ 里——设置页想导随时能导（§7.4 落地注）。
      expect(File(p(crashDir.path, 'flutter-20261129-235959-01.txt'))
          .existsSync(), isTrue);

      await f.finishInBody();
    });

    testWidgets('都记过账（或没有记录）→ 不弹', (tester) async {
      final dataDir = Directory.systemTemp.createTempSync('yinxia_prompt_');
      addTearDown(() => dataDir.deleteSync(recursive: true));
      final crashDir = Directory(p(dataDir.path, 'crash'))..createSync();
      const name = 'flutter-20261130-101010-01.txt';
      File(p(crashDir.path, name)).writeAsStringSync('boom');
      acknowledgeCrashes(crashDir.path, [name]);

      final f = await pumpShell(tester, dataDir.path);

      expect(find.text('上次似乎异常退出了'), findsNothing);

      await f.finishInBody();
    });
  });
}
