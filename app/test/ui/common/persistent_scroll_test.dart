import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/providers.dart';
import 'package:yinxia/ui/common/persistent_scroll.dart';

void main() {
  test('AppConfig.scrollOffsetFor / setScrollOffset 读写、归零清理与 24 键 LRU 上限', () {
    final config = AppConfig.forTesting();
    expect(config.scrollOffsetFor('songs'), 0.0);

    config.setScrollOffset('songs', 4144.4);
    expect(config.scrollOffsetFor('songs'), 4144.0);

    config.setScrollOffset('songs', 0);
    expect(config.scrollOffsetFor('songs'), 0.0);

    for (var i = 0; i < 30; i++) {
      config.setScrollOffset('playlist:$i', (i + 1) * 100.0);
    }
    expect(config.scrollOffsetFor('playlist:0'), 0.0);
    expect(config.scrollOffsetFor('playlist:5'), 0.0);
    expect(config.scrollOffsetFor('playlist:6'), 700.0);
    expect(config.scrollOffsetFor('playlist:29'), 3000.0);
  });

  testWidgets('PersistentScrollView 滚动落盘并在重挂（模拟刷新）后恢复到约第 75 条位置',
      (tester) async {
    final config = AppConfig.forTesting();
    final ids = [for (var i = 0; i < 120; i++) 't-$i'];
    const rowExtent = 56.0;

    Widget buildList({Key? key}) => ProviderScope(
          key: key,
          overrides: [appConfigProvider.overrideWithValue(config)],
          child: MaterialApp(
            home: Scaffold(
              body: SizedBox(
                height: 600,
                child: PersistentScrollView(
                  storageKey: 'songs',
                  trackIds: ids,
                  itemExtent: rowExtent,
                  builder: (context, controller, _) => ListView.builder(
                    controller: controller,
                    itemExtent: rowExtent,
                    itemCount: ids.length,
                    itemBuilder: (_, i) => Text('Track #$i'),
                  ),
                ),
              ),
            ),
          ),
        );

    await tester.pumpWidget(buildList(key: const ValueKey('first')));
    await tester.pumpAndSettle();

    // 滚动到第 75 首附近（index 74 → 4144px）
    final list = find.byType(ListView);
    await tester.drag(list, const Offset(0, -4144));
    await tester.pumpAndSettle();
    // 等过原生端 300ms 写盘防抖窗口
    await tester.pump(const Duration(milliseconds: 350));
    expect(config.scrollOffsetFor('songs'), greaterThan(3500));
    final saved = config.scrollOffsetFor('songs');

    // 模拟浏览器刷新：全新挂载一份同配置页面，验证自动跳回上次位置附近
    await tester.pumpWidget(buildList(key: const ValueKey('reloaded')));
    await tester.pumpAndSettle();
    final scrollable = tester.state<ScrollableState>(find.byType(Scrollable));
    expect(scrollable.position.pixels, closeTo(saved, 2.0));
  });

  testWidgets('PersistentScrollView 无滚动记录时自动定位到上次播放曲目（第 75 首）附近',
      (tester) async {
    final config = AppConfig.forTesting()..setLastSession('t-74', 12000);
    final ids = [for (var i = 0; i < 120; i++) 't-$i'];
    const rowExtent = 56.0;

    await tester.pumpWidget(ProviderScope(
      overrides: [appConfigProvider.overrideWithValue(config)],
      child: MaterialApp(
        home: Scaffold(
          body: SizedBox(
            height: 600,
            child: PersistentScrollView(
              storageKey: 'songs',
              trackIds: ids,
              itemExtent: rowExtent,
              builder: (context, controller, _) => ListView.builder(
                controller: controller,
                itemExtent: rowExtent,
                itemCount: ids.length,
                itemBuilder: (_, i) => Text('Track #$i'),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    expect(find.text('Track #74'), findsOneWidget);
  });

  testWidgets('ScrollPositionKeeper 分页列表恢复深位置时自动触发 loadMore 并到位',
      (tester) async {
    final config = AppConfig.forTesting()..setScrollOffset('songs', 13000);
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    var loadMoreCalls = 0;
    final keeper = ScrollPositionKeeper(
      controller: scroll,
      config: config,
      storageKey: 'songs',
      itemExtent: 56.0,
      onLoadMore: () => loadMoreCalls++,
    )..attach();
    addTearDown(keeper.dispose);

    final count = ValueNotifier<int>(200);
    addTearDown(count.dispose);

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SizedBox(
          height: 600,
          child: ValueListenableBuilder<int>(
            valueListenable: count,
            builder: (_, n, __) => ListView.builder(
              controller: scroll,
              itemExtent: 56.0,
              itemCount: n,
              itemBuilder: (_, i) => Text('Track #$i'),
            ),
          ),
        ),
      ),
    ));
    keeper.scheduleRestore(
      trackIds: [for (var i = 0; i < 200; i++) 't-$i'],
      hasMore: true,
    );
    await tester.pumpAndSettle();
    expect(loadMoreCalls, 1);

    // 补页后达到 400 条 → 自动跳到 13000px
    count.value = 400;
    await tester.pump();
    keeper.scheduleRestore(
      trackIds: [for (var i = 0; i < 400; i++) 't-$i'],
      hasMore: false,
    );
    await tester.pumpAndSettle();
    expect(scroll.offset, closeTo(13000, 1.0));
  });
}
