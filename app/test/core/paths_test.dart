// core/paths.dart：iOS 容器搬家用的两个纯函数（design.md §20.5）。规则要和核心
// db::rebasePaths 的 isUnder 一致（core/tests/test_repo_roots.cpp）。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/paths.dart';

void main() {
  const oldHome = '/var/mobile/Containers/Data/Application/OLD';
  const newHome = '/var/mobile/Containers/Data/Application/NEW';

  group('isPathUnder', () {
    test('这一层和更深的都算', () {
      expect(isPathUnder('/a/b', '/a/b'), isTrue);
      expect(isPathUnder('/a/b/c/d.mp3', '/a/b'), isTrue);
      // base 结尾带不带分隔符一样。
      expect(isPathUnder('/a/b/c', '/a/b/'), isTrue);
      expect(isPathUnder('/a/b/c', '/a/b\\'), isTrue);
    });

    test('只认整个路径段：/a/bc 不算在 /a/b 之下', () {
      expect(isPathUnder('/a/bc', '/a/b'), isFalse);
      expect(isPathUnder('/a/bc/d', '/a/b'), isFalse);
      expect(isPathUnder('/a', '/a/b'), isFalse);
    });

    test('空的 base 什么都不算', () {
      expect(isPathUnder('/a/b', ''), isFalse);
      expect(isPathUnder('', ''), isFalse);
    });

    test('反斜杠分隔的路径（用例在 Windows 上跑）也认', () {
      expect(isPathUnder(r'C:\Music\a.mp3', r'C:\Music'), isTrue);
      expect(isPathUnder(r'C:\Music2\a.mp3', r'C:\Music'), isFalse);
    });
  });

  group('rebaseAbsolutePath', () {
    test('把 from 之下的路径搬到 to 之下', () {
      expect(
          rebaseAbsolutePath(
              '$oldHome/Documents/Music/专辑/a.mp3', oldHome, newHome),
          '$newHome/Documents/Music/专辑/a.mp3');
      // 正好等于 from 的那一层 → to 本身。
      expect(rebaseAbsolutePath(oldHome, oldHome, newHome), newHome);
      // 中文、空格（容器名里没有，但文件夹名里有）原样保留。
      expect(rebaseAbsolutePath('$oldHome/Music/我的 歌/b.mp3', oldHome, newHome),
          '$newHome/Music/我的 歌/b.mp3');
    });

    test('不在 from 之下、或者参数没意义时原样返回', () {
      const outside = '/private/var/mobile/Media/a.mp3';
      expect(rebaseAbsolutePath(outside, oldHome, newHome), outside);
      expect(rebaseAbsolutePath('$oldHome-2/a.mp3', oldHome, newHome),
          '$oldHome-2/a.mp3');
      expect(rebaseAbsolutePath(outside, '', newHome), outside);
      expect(rebaseAbsolutePath(outside, oldHome, ''), outside);
      expect(rebaseAbsolutePath(outside, oldHome, oldHome), outside);
      expect(rebaseAbsolutePath('', oldHome, newHome), '');
    });

    test('from / to 结尾的分隔符不影响结果', () {
      expect(rebaseAbsolutePath('/a/b/c', '/a/', '/x/'), '/x/b/c');
      expect(rebaseAbsolutePath('/a/b/c', '/a', '/x/'), '/x/b/c');
    });
  });

  group('iosContainerHome', () {
    test('容器是 Documents 的上一层，数据目录在它之下', () {
      expect(
        iosContainerHome(
            '$oldHome/Library/Application Support', '$oldHome/Documents'),
        oldHome,
      );
    });

    test('数据目录不在 Documents 所在的容器里：认不出来，不搬', () {
      expect(
        iosContainerHome(
            '/elsewhere/Library/Application Support', '$oldHome/Documents'),
        isNull,
      );
      // 只是前缀长得像。
      expect(
        iosContainerHome(
            '${oldHome}2/Library/Application Support', '$oldHome/Documents'),
        isNull,
      );
    });

    test('Documents 已经是最上层：认不出来', () {
      expect(iosContainerHome('/Library/Application Support', '/'), isNull);
      expect(iosContainerHome('/Library/Application Support', 'Documents'),
          isNull);
    });
  });
}
