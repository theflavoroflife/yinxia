// main.dart 的 widget 用例：只测「核心没起来」分支（不加载真 DLL——
// 那条链路 core_client_test.dart 已端到端测过）。正常分支（AppShell 各页）
// 的用例在 test/ui/ 下，对着真核心 + 临时目录跑。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:yinxia/main.dart';

void main() {
  testWidgets('without a core the app shows the startup error card',
      (WidgetTester tester) async {
    // 真实 main 在 init 失败时必然带上 startupError（core==null 与
    // startupError==null 的组合在产品代码里不存在）；这里同样不 override
    // coreClientProvider——错误页根本不会碰它。
    // StateError 不是 const 构造，所以 ProviderScope 前面不能带 const。
    await tester.pumpWidget(ProviderScope(
      child: YinxiaApp(startupError: StateError('核心库没找到')),
    ));
    await tester.pumpAndSettle();

    expect(find.text('音匣'), findsOneWidget);
    expect(find.text('核心没起来'), findsOneWidget);
    // 错误页不该出现「添加音乐文件夹」：核心不在是错误，不是「曲库空」。
    expect(find.text('添加音乐文件夹'), findsNothing);
  });

  testWidgets('the error card carries the actual startup error',
      (WidgetTester tester) async {
    await tester.pumpWidget(const ProviderScope(
      child: YinxiaApp(startupError: '核心库 ABI 版本是 99，本 App 需要 1'),
    ));
    await tester.pumpAndSettle();

    expect(find.textContaining('ABI 版本是 99'), findsOneWidget);
  });
}
