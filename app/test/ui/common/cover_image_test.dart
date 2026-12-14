// 封面的开关（ui/common/cover_image.dart，design.md §23.4）：用例跑在 VM 上，
// 拿到的是原生那一支——画的是本地文件的 Image，宽高 / 解码宽度 / 铺满 / 失败
// 时的占位都照传。网页那一支（Image.network，§23.8 第 6 步）在浏览器里才有，
// 这里测不到；「共用的文件不直接 import dart:io」由 test/web_compat_test.dart 盯着。
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/ui/common/cover_image.dart';

void main() {
  const path = r'D:\yx-tmp\nonexistent\cover.jpg';

  testWidgets('原生那一支：画本地文件，宽高、解码宽度、铺满都照传', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: coverImage(
            path,
            width: 40,
            height: 40,
            cacheWidth: 80,
            errorBuilder: (_, __, ___) => const SizedBox.shrink(),
          ),
        ),
      ),
    ));

    final image = tester.widget<Image>(find.byType(Image));
    expect(image.width, 40);
    expect(image.height, 40);
    expect(image.fit, BoxFit.cover);
    expect(tester.getSize(find.byType(Image)), const Size(40, 40));
    final resize = image.image as ResizeImage;
    expect(resize.width, 80);
    expect((resize.imageProvider as FileImage).file.path, path);
  });

  testWidgets('不给解码宽度就是原文件；读不出来时画 errorBuilder 的占位，不画红屏', (tester) async {
    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: coverImage(
            path,
            errorBuilder: (_, __, ___) => const Text('占位'),
          ),
        ),
      ));
      expect(
          ((tester.widget<Image>(find.byType(Image)).image) as FileImage)
              .file
              .path,
          path);
      // 读文件是真的 IO：等占位在界面上出来为止（有上限），别干等一小会儿。
      for (var i = 0; i < 100 && find.text('占位').evaluate().isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
    });
    // Image 这个 widget 还在树上（是它的 build 换成了占位），但底下不再有 RawImage。
    expect(find.text('占位'), findsOneWidget);
    expect(find.byType(RawImage), findsNothing);
  });
}
