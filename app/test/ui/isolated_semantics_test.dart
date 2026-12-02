// IsolatedSemantics（design.md §15.8）：播放栏里进度、音量两个滑块落进
// 同一个语义节点时，其中一个滑块的浮层会变成「孤儿」语义节点——树里有它，但
// 从根节点按遍历顺序走不到。Windows 引擎（Flutter 3.50.1）建无障碍树时会被
// 这种节点带偏，之后改窗口大小就崩。这里把真的壳搭起来，断言语义树里没有孤儿。
//
// 孤儿只在真的壳里出得来：单独拿两个 Slider 放进 Row / Column 怎么摆都不出
// （试过禁用 + 启用、包 Expanded、带音量按钮等几种），所以回归用例对着
// AppShell 跑，而不是摆一个简化布局。
import 'package:flutter/rendering.dart' show DebugSemanticsDumpOrder;
import 'package:flutter/semantics.dart' show SemanticsAction, SemanticsNode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/ui/app_shell.dart';
import 'package:yinxia/ui/common/isolated_semantics.dart';

import '../core_test_util.dart';
import '../fake_player.dart';

void main() {
  /// 语义树里「按遍历顺序从根走不到」的节点 id。
  ///
  /// `visitChildren` 走的是节点的原始子节点表（孤儿也在里面）；
  /// `debugListChildrenInOrder(traversalOrder)` 走的是发给引擎的那份遍历顺序，
  /// 孤儿不在里面。两者的差集就是孤儿。
  Set<int> orphans(SemanticsNode root) {
    final reachable = <int>{};
    void walk(SemanticsNode node) {
      reachable.add(node.id);
      for (final child in node
          .debugListChildrenInOrder(DebugSemanticsDumpOrder.traversalOrder)) {
        walk(child);
      }
    }

    walk(root);

    final all = <int>{};
    void index(SemanticsNode node) {
      all.add(node.id);
      node.visitChildren((child) {
        index(child);
        return true;
      });
    }

    index(root);
    return all.difference(reachable);
  }

  /// MaterialApp 所在那个 PipelineOwner 的语义树根。
  SemanticsNode rootOf(WidgetTester tester) {
    final owner = tester.renderObject(find.byType(MaterialApp)).owner!;
    return owner.semanticsOwner!.rootSemanticsNode!;
  }

  testWidgets('读屏软件照常读得到滑块：数值和增减动作都在', (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: IsolatedSemantics(
            child: Slider(
              value: 0.5,
              onChanged: (_) {},
              semanticFormatterCallback: (value) =>
                  '音量 ${(value * 100).round()}%',
            ),
          ),
        ),
      ),
    ));
    await tester.pump();

    // 包了一层之后滑块自己还是它下面独立的一个节点：在子树里找带着数值的那个。
    SemanticsNode? slider;
    void find(SemanticsNode node) {
      if (node.getSemanticsData().value == '音量 50%') {
        slider = node;
        return;
      }
      for (final child in node
          .debugListChildrenInOrder(DebugSemanticsDumpOrder.traversalOrder)) {
        find(child);
      }
    }

    find(rootOf(tester));
    expect(slider, isNotNull);
    final data = slider!.getSemanticsData();
    expect(data.hasAction(SemanticsAction.increase), isTrue);
    expect(data.hasAction(SemanticsAction.decrease), isTrue);
    handle.dispose();
  });

  group('真的壳（宽屏，播放栏里进度、音量两个滑块）',
      skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    testWidgets('语义树里没有孤儿节点', (tester) async {
      // 收尾在断言之前做：断言失败后挂 addTearDown 的核心夹具收不干净。
      final f = await CoreFixture.open(registerTeardown: false);
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final handle = tester.ensureSemantics();
      await tester.pumpWidget(ProviderScope(
        overrides: [
          coreClientProvider.overrideWithValue(f.core),
          ...fakePlayerOverrides(),
        ],
        child: const MaterialApp(home: AppShell()),
      ));
      // 第一帧和之后几帧都看一眼：引擎收到的第一批就是第一帧之后那棵树。
      final firstFrame = orphans(rootOf(tester));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1200));
      final later = orphans(rootOf(tester));

      handle.dispose();
      await f.finishInBody();
      expect(firstFrame, isEmpty, reason: '第一帧之后');
      expect(later, isEmpty, reason: '启动一秒多之后');
    });
  });
}
