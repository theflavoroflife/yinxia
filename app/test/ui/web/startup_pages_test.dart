// 网页入口在主界面之前的那两页（design.md §23.3「配对」、§23.4「网页入口怎么起来」）：
// 配对页怎么收配对码、每种结果说什么话，连不上电脑的页怎么重试。
// 做什么都是交进来的回调，这里给假的。
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/core/web/web_session.dart';
import 'package:yinxia/ui/theme/theme.dart';
import 'package:yinxia/ui/web/startup_pages.dart';

Widget _app(Widget page) => MaterialApp(theme: buildYxLightTheme(), home: page);

/// 页面上只有这一个按钮；等回话的时候它的字换成了转圈，所以按类型找。
Finder get _pairButton => find.byType(FilledButton);

/// 按钮「点得动」= onPressed 不是 null。
bool? _pairEnabled(WidgetTester tester) =>
    tester.widget<FilledButton>(_pairButton).onPressed != null;

void main() {
  group('配对页', () {
    testWidgets('只收数字、最多 6 位；不满 6 位时「配对」点不动', (tester) async {
      final submissions = <(String, String)>[];
      await tester.pumpWidget(_app(PairingPage(
        address: '192.168.1.5:8730',
        autofocus: false,
        onSubmit: (code, name) async {
          submissions.add((code, name));
          return PairOutcome.rejected;
        },
        reload: () {},
      )));
      await tester.pump();

      expect(find.text('现在连的是：192.168.1.5:8730'), findsOneWidget);
      expect(_pairEnabled(tester), isFalse);

      // 先滤掉不是数字的，再截到 6 位。
      await tester.enterText(find.byType(TextField).first, '12ab456789');
      await tester.pump();
      final codeField = tester.widget<TextField>(find.byType(TextField).first);
      expect(codeField.controller!.text, '124567');

      await tester.enterText(find.byType(TextField).first, '123');
      await tester.pump();
      expect(_pairEnabled(tester), isFalse);
      expect(submissions, isEmpty);
    });

    testWidgets('提交时把配对码和名字交出去；配好了重新进一次页面', (tester) async {
      final answer = Completer<PairOutcome>();
      final submissions = <(String, String)>[];
      var reloaded = 0;
      await tester.pumpWidget(_app(PairingPage(
        address: '192.168.1.5:8730',
        autofocus: false,
        onSubmit: (code, name) {
          submissions.add((code, name));
          return answer.future;
        },
        reload: () => reloaded++,
      )));
      await tester.enterText(find.byType(TextField).first, '123456');
      await tester.enterText(find.byType(TextField).last, ' 书房的平板 ');
      await tester.pump();
      expect(_pairEnabled(tester), isTrue);

      await tester.tap(_pairButton);
      await tester.pump();
      // 等回话的时候按钮点不动，也不显示别的话。
      expect(_pairEnabled(tester), isFalse);
      expect(submissions, [('123456', '书房的平板')]);

      answer.complete(PairOutcome.ok);
      await tester.pump();
      expect(reloaded, 1);
    });

    testWidgets('配对码不对、错得太多、连不上各说一句', (tester) async {
      final answers = <PairOutcome>[
        PairOutcome.rejected,
        PairOutcome.blocked,
        PairOutcome.failed,
      ];
      await tester.pumpWidget(_app(PairingPage(
        address: '192.168.1.5:8730',
        autofocus: false,
        onSubmit: (code, name) async => answers.removeAt(0),
        reload: () => fail('没配成不该重新进页面'),
      )));
      await tester.enterText(find.byType(TextField).first, '123456');
      await tester.pump();

      await tester.tap(_pairButton);
      await tester.pump();
      expect(find.text('配对码不对，或者已经过期。在电脑上出一个新的再试。'), findsOneWidget);
      expect(_pairEnabled(tester), isTrue);

      await tester.tap(_pairButton);
      await tester.pump();
      expect(find.text('输错的次数太多了，一分钟后再试。'), findsOneWidget);

      await tester.tap(_pairButton);
      await tester.pump();
      expect(find.text('没配成：连不上电脑上的音匣。'), findsOneWidget);
    });
  });

  group('连不上电脑的页', () {
    testWidgets('写着连的是哪里和该查什么；点「重试」', (tester) async {
      var retried = 0;
      await tester.pumpWidget(_app(UnreachablePage(
        address: '192.168.1.5:8730',
        onRetry: () => retried++,
      )));

      expect(find.text('连不上电脑上的音匣'), findsOneWidget);
      expect(find.text('现在连的是：192.168.1.5:8730'), findsOneWidget);

      await tester.tap(find.widgetWithText(FilledButton, '重试'));
      expect(retried, 1);
    });
  });
}
