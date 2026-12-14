// 网页端「还编不编得过」的棘轮（design.md §22.5、§23）。
//
// `flutter build web --wasm` 从入口（[_baselines] 里的那几个）出发，顺着 import / export /
// part 能走到的文件都要在浏览器里编得过——那里没有 dart:io、dart:ffi，也没有 media_kit。
// 这份用例是同一件事的静态版：从每个入口出发顺着指令走一遍（条件 import 按网页那一档
// 算），把「无条件 import 了网页上没有的库」的文件列出来，再和这个入口的基线比：
//   · 新出现的挡路文件不许有（挡路的只会越修越少，不许回头）；
//   · 基线里有、现在已经不挡路的文件要删掉（基线只许变短）。
// 只看「网页上走得到」的文件。只在 io 那一档才被 import 的文件不算挡路——把桌面上才有的
// 功能放在条件 import 的另一支里，正是修它的办法。
//
// 它比真的 `flutter build web` 快得多（只是读一遍源码），也不像编译器那样撞上第一个错误就
// 停下：这里一次列出全部，还带着「从入口是怎么走到它的」。它只认 import 这一层：
// 用了 `Platform.isWindows` 这种「某个库里有、网页上没有的东西」要等编译器来报。真的能不能
// 编，最后还得跑一次 `flutter build web --wasm`（这一步等它能编过了再加进 CI）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// 这份用例的用处之一就是把名单打给人看；`avoid_print` 管的是产品代码。
// ignore_for_file: avoid_print

/// 入口，以及从它出发现在还挡路的文件（2026-12-14 第一次跑出来的；路径相对 app/）。
///
/// - `lib/main.dart`：桌面 / 手机 / iOS 的入口。网页端的界面和它共用大部分代码，所以从它
///   出发走得到的文件也要能在网页上编；它自己的那一段启动代码（`dart:ffi`、`dart:io`）
///   不必，一直留在基线里。
/// - `lib/web_main.dart`（design.md §23）：网页端的入口，**建出来之后在这里登记，基线留空**
///   ——从它出发走得到的文件里，挡路的一个都不许有。
///
/// 改到哪个文件、让它不再无条件 import 网页上没有的库之后，这个用例会红，提示把哪一行删掉。
/// **不要往里加**：新写的代码要是挡了路，把它改成条件 import 或者挪到只在 io 那一档才走的
/// 文件里（做法见 design.md §23）。
const _baselines = <String, Set<String>>{
  'lib/main.dart': {
    'lib/config/app_config.dart',
    'lib/core/atomic_file.dart',
    'lib/core/ffi/bindings.dart',
    'lib/core/ffi/core_client.dart',
    'lib/core/ffi/library_loader.dart',
    'lib/core/net/proxy.dart',
    'lib/features/backup/backup_repository.dart',
    'lib/features/discover/data/source_http.dart',
    'lib/features/downloads/album_export.dart',
    'lib/features/downloads/album_groups.dart',
    'lib/features/downloads/library_track_download.dart',
    'lib/features/downloads/providers.dart',
    'lib/features/downloads/saved_downloads.dart',
    'lib/features/library/folder_watcher.dart',
    'lib/features/lyrics/lyrics_cache.dart',
    'lib/features/lyrics/lyrics_edits.dart',
    'lib/features/lyrics/lyrics_sidecar.dart',
    'lib/features/lyrics/providers.dart',
    'lib/features/settings/diagnostics.dart',
    'lib/features/sources/account_repository.dart',
    'lib/features/sources/baidu_auth.dart',
    'lib/features/sources/baidu_provider.dart',
    'lib/features/sources/gdrive_provider.dart',
    'lib/features/sources/google_auth.dart',
    'lib/features/sources/http_factory.dart',
    'lib/features/sources/media_proxy.dart',
    'lib/features/sources/offline_cache.dart',
    'lib/features/sources/providers.dart',
    'lib/features/sources/remote_scanner.dart',
    'lib/features/sources/track_resolver.dart',
    'lib/features/sources/webdav_provider.dart',
    'lib/features/sync/data/sync_server.dart',
    'lib/features/sync/mailbox_engine.dart',
    'lib/features/sync/mdns_discovery.dart',
    'lib/features/transcode/data/mflac_converter.dart',
    'lib/features/transcode/providers.dart',
    'lib/main.dart',
    'lib/platform/android_storage.dart',
    'lib/platform/desktop_host.dart',
    'lib/platform/system_proxy.dart',
    'lib/playback/audio_backend.dart',
    'lib/ui/app_shell.dart',
    'lib/ui/common/actions.dart',
    'lib/ui/common/playlist_cover.dart',
    'lib/ui/common/track_cover.dart',
    'lib/ui/discover/discover_page.dart',
    'lib/ui/downloads/downloads_page.dart',
    'lib/ui/downloads/qq_music_downloader_dialog.dart',
    'lib/ui/library/album_detail_page.dart',
    'lib/ui/library/albums_page.dart',
    'lib/ui/library/songs_page.dart',
    'lib/ui/library/tag_edit_dialog.dart',
    'lib/ui/playback/lyrics_view.dart',
    'lib/ui/playback/player_page.dart',
    'lib/ui/settings/playback_settings_card.dart',
    'lib/ui/settings/settings_page.dart',
    'lib/ui/settings/sources_page.dart',
    'lib/ui/transcode/mflac_import_dialog.dart',
    'lib/ui/transcode/transcode_dialog.dart',
  },
};

/// 编成 WASM 时浏览器里有的 `dart:` 库。不在这里面的都算网页上没有。
///
/// 按编成 JS 算的话 `html` / `js` / `web_audio` 这些也有，但编成 WASM 时它们都不存在
/// （2026-12-14 用 `dart compile wasm` 逐个试过，结果记在 design.md §23）。
const _webDartLibraries = <String>{
  'async',
  'collection',
  'convert',
  'core',
  'developer',
  'js_interop',
  'js_interop_unsafe',
  'math',
  'typed_data',
  'ui',
};

/// 网页上用不了的第三方包（没有网页实现）。
const _webMissingPackages = <String>{
  'ffi',
  'media_kit',
  'media_kit_libs_android_audio',
  'media_kit_libs_ios_audio',
  'media_kit_libs_windows_audio',
};

/// 确认过在浏览器里编得了的第三方包（2026-12-14 逐个看过）。新加依赖时先确认它有没有
/// 网页实现，再补进来；两边都没归类的包这条用例会直接报出来。
///
/// 编得了不等于跑得起来：`path_provider` 没有网页实现（pubspec 里没登记 web 平台），
/// 在网页上调用它会抛 MissingPluginException——网页那一档的代码不要去调它。
const _webOkPackages = <String>{
  'crypto',
  'file_selector', // 网页实现在 file_selector_web，已经跟着解析进来了
  'flutter',
  'flutter_riverpod',
  'material_ui',
  'path_provider',
  'xml',
};

/// 条件 import 里编成 WASM 时为真的 `dart.library.*`。其余的一律按假算——编译器遇到不认识的
/// 库也是按假算。`html` / `js` 只在编成 JS 时为真，编成 WASM 时是假，所以不列。
const _webTrueConditions = <String>{'js_interop', 'js_interop_unsafe'};

final _directiveStart = RegExp(r'^\s*(import|export)\s');
final _partStart = RegExp(r"""^\s*part\s+['"]"""); // 不含 `part of '…';`
final _directive = RegExp(r'^(import|export|part)\s+(.*)$');
final _clause = RegExp(
    r'''if\s*\(\s*dart\.library\.(\w+)\s*\)\s*['"]([^'"]+)['"]|['"]([^'"]+)['"]''');

/// 文件里的一条指令：`import` / `export` / `part`，多行的已经拼成一行、去掉结尾的分号。
class _Directive {
  _Directive(this.text, this.complete);

  final String text;

  /// 读到分号了没有。没读到的按「解析不了」报出来。
  final bool complete;
}

/// 一个文件上挡路的地方：哪几条指令、从 main.dart 怎么走到这里的。
class _Violation {
  _Violation(this.chain);

  /// 例：`lib/main.dart → lib/ui/app_shell.dart`（不含这个文件自己）。
  final String chain;
  final List<String> directives = [];
}

class _Scan {
  /// 挡路的文件（路径相对 app/）→ 它的哪几条指令挡了路。
  final Map<String, _Violation> violations = {};

  /// 两边都没归类的第三方包 → 在哪些文件里被 import。
  final Map<String, List<String>> unclassified = {};

  final List<String> unparsable = [];
  int reached = 0;
}

/// 读出这个文件里的全部 import / export / part 指令。
///
/// `dart format` 会把带 show / hide 的指令折成两行（分号落在第二行），所以一条指令要一直
/// 读到字符串外面的第一个分号为止，再拼成一行。
List<_Directive> _directivesIn(File file) {
  final result = <_Directive>[];
  final pending = StringBuffer();
  for (final line in file.readAsLinesSync()) {
    final trimmed = line.trim();
    if (pending.isEmpty &&
        !_directiveStart.hasMatch(line) &&
        !_partStart.hasMatch(line)) {
      continue;
    }
    final end = _directiveEnd(trimmed);
    if (end < 0) {
      pending.write(' $trimmed');
      continue;
    }
    pending.write(' ${trimmed.substring(0, end)}');
    result.add(_Directive(pending.toString().trim(), true));
    pending.clear();
  }
  if (pending.isNotEmpty) {
    result.add(_Directive(pending.toString().trim(), false));
  }
  return result;
}

/// 这一行里指令结尾的分号在第几个字符；这一行里没有就返回 -1。引号里的分号不算。
int _directiveEnd(String line) {
  var quote = '';
  for (var i = 0; i < line.length; i++) {
    final c = line[i];
    if (quote.isNotEmpty) {
      if (c == quote) quote = '';
    } else if (c == "'" || c == '"') {
      quote = c;
    } else if (c == ';') {
      return i;
    }
  }
  return -1;
}

String _relative(File file, Directory appRoot) =>
    file.uri.toString().substring(appRoot.uri.toString().length);

/// 从 [entry]（相对 app/ 的路径，如 `lib/main.dart`）出发走一遍。
_Scan _scanWebReachable(Directory appRoot, {String entry = 'lib/main.dart'}) {
  final scan = _Scan();
  final entryFile = File.fromUri(appRoot.uri.resolve(entry));
  // 走到这个文件的路径（不含它自己）；广度优先，所以记下来的是最短的一条。
  final chain = <String, String>{entryFile.path: entry};
  final queue = <File>[entryFile];
  void enqueue(File next, String here) {
    if (!next.existsSync()) return;
    if (chain.containsKey(next.path)) return;
    chain[next.path] = '$here → ${_relative(next, appRoot)}';
    queue.add(next);
  }

  void follow(File from, String here, String target) {
    final uri = Uri.tryParse(target);
    if (uri == null) return;
    enqueue(File.fromUri(from.uri.resolveUri(uri)), here);
  }

  while (queue.isNotEmpty) {
    final file = queue.removeAt(0);
    scan.reached++;
    final here = chain[file.path]!;
    final relative = _relative(file, appRoot);
    _Violation? violation;
    void flag(String kind, String target) {
      (violation ??=
              scan.violations.putIfAbsent(relative, () => _Violation(here)))
          .directives
          .add('$kind $target');
    }

    for (final directive in _directivesIn(file)) {
      final match = _directive.firstMatch(directive.text);
      if (!directive.complete || match == null) {
        scan.unparsable.add('$relative: ${directive.text}');
        continue;
      }
      final kind = match.group(1)!;
      final target = _targetOnWeb(match.group(2)!);
      final uri = target == null ? null : Uri.tryParse(target);
      if (uri == null) {
        scan.unparsable.add('$relative: ${directive.text}');
        continue;
      }
      if (kind == 'part') {
        follow(file, here, target!);
        continue;
      }
      if (uri.scheme == 'dart') {
        if (!_webDartLibraries.contains(uri.path)) flag(kind, target!);
      } else if (uri.scheme == 'package') {
        final package = uri.pathSegments.first;
        if (package == 'yinxia') {
          // 自己这个包：`package:yinxia/a/b.dart` 就是 lib/a/b.dart。
          final inLib = uri.pathSegments.skip(1).join('/');
          enqueue(File.fromUri(appRoot.uri.resolve('lib/$inLib')), here);
        } else if (_webMissingPackages.contains(package)) {
          flag(kind, target!);
        } else if (!_webOkPackages.contains(package)) {
          scan.unclassified
              .putIfAbsent(package, () => [])
              .add('$relative: ${directive.text}');
        }
      } else {
        follow(file, here, target!);
      }
    }
  }
  return scan;
}

/// 一条 import / export / part 指令在网页那一档选中哪个地址。条件 import 的写法是
/// `import '缺省' if (dart.library.x) 'x.dart' if (dart.library.y) 'y.dart';`，第一个成立的
/// 条件生效，都不成立用缺省的那个。
String? _targetOnWeb(String body) {
  String? fallback;
  String? chosen;
  for (final m in _clause.allMatches(body)) {
    if (m.group(1) != null) {
      if (_webTrueConditions.contains(m.group(1))) {
        chosen ??= m.group(2);
      }
    } else {
      fallback ??= m.group(3);
    }
  }
  return chosen ?? fallback;
}

/// 在临时目录里造一个最小的 app（只有 lib/ 下面几个文件），用来看扫描器自己读得对不对。
Directory _fakeApp(Map<String, String> files) {
  final root = Directory.systemTemp.createTempSync('yx_web_compat_');
  for (final entry in files.entries) {
    final file = File.fromUri(root.uri.resolve(entry.key));
    file.createSync(recursive: true);
    file.writeAsStringSync(entry.value);
  }
  addTearDown(() {
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows 上偶尔被杀毒 / 索引占着，删不掉就算了（和 deleteTempDir 一样）。
    }
  });
  return root;
}

Directory _findAppRoot() {
  var dir = Directory.current;
  while (true) {
    final pubspec = File('${dir.path}/pubspec.yaml');
    if (pubspec.existsSync() &&
        pubspec.readAsStringSync().contains('name: yinxia')) {
      return dir;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) {
      throw StateError('从 ${Directory.current.path} 往上找不到音匣的 pubspec.yaml');
    }
    dir = parent;
  }
}

void main() {
  // 先看扫描器自己读得对不对（在造出来的小 app 上），再看真的 lib/。
  group('扫描器', () {
    test('无条件 import 了网页上没有的库的文件被列出来，带着从入口走过来的路', () {
      final scan = _scanWebReachable(_fakeApp({
        'lib/main.dart': "import 'a/b.dart';\nexport 'c.dart';\n",
        'lib/a/b.dart':
            "import 'dart:io' as io;\nimport 'package:media_kit/media_kit.dart';\n"
                "import 'package:yinxia/d.dart';\n",
        'lib/c.dart':
            "import 'package:ffi/ffi.dart';\nimport 'dart:js_interop';\n",
        'lib/d.dart': "import 'dart:core';\nimport 'package:xml/xml.dart';\n",
      }));
      expect(scan.reached, 4);
      expect(scan.violations.keys, ['lib/a/b.dart', 'lib/c.dart']);
      expect(scan.violations['lib/a/b.dart']!.chain,
          'lib/main.dart → lib/a/b.dart');
      expect(scan.violations['lib/a/b.dart']!.directives,
          ['import dart:io', 'import package:media_kit/media_kit.dart']);
      expect(scan.violations['lib/c.dart']!.directives,
          ['import package:ffi/ffi.dart']);
      expect(scan.unparsable, isEmpty);
      expect(scan.unclassified, isEmpty);
    });

    test('条件 import 按编成 WASM 那一档算：io 那一支和 html 那一支都不走', () {
      final scan = _scanWebReachable(_fakeApp({
        'lib/main.dart': "import 'stub.dart'\n"
            "    if (dart.library.io) 'io.dart'\n"
            "    if (dart.library.html) 'html.dart';\n"
            "import 'x.dart' if (dart.library.js_interop) 'y.dart';\n",
        'lib/stub.dart': "import 'dart:core';\n",
        'lib/io.dart': "import 'dart:io';\n",
        'lib/html.dart': "import 'dart:html';\n",
        'lib/x.dart': "import 'dart:io';\n",
        'lib/y.dart': "import 'dart:js_interop';\n",
      }));
      expect(scan.violations, isEmpty);
      expect(scan.unparsable, isEmpty);
    });

    test('折成多行的指令、part 指令读得到；代码里以 part 开头的行不当成指令', () {
      final scan = _scanWebReachable(_fakeApp({
        'lib/main.dart': "import 'a.dart'\n    show foo\n    hide bar;\n"
            "part 'p.dart';\n",
        'lib/a.dart': "const foo = 1;\nconst bar = 2;\n"
            "bool f(String part) {\n  return part == '.' ||\n      part == '..';\n}\n",
        'lib/p.dart': "part of 'main.dart';\nconst baz = 3;\n",
      }));
      expect(scan.reached, 3);
      expect(scan.violations, isEmpty);
      expect(scan.unparsable, isEmpty);
    });

    test('没归类的包和读到文件末尾还没有分号的指令会报出来', () {
      final scan = _scanWebReachable(_fakeApp({
        'lib/main.dart': "import 'package:some_new_package/a.dart';\n"
            "import 'no_semicolon.dart'\n",
      }));
      expect(scan.unclassified.keys, ['some_new_package']);
      expect(scan.unparsable, ["lib/main.dart: import 'no_semicolon.dart'"]);
    });
  });

  final root = _findAppRoot();
  for (final entry in _baselines.keys) {
    final baseline = _baselines[entry]!;
    final scan = _scanWebReachable(root, entry: entry);
    void describe(String path) {
      final v = scan.violations[path]!;
      print(path);
      print('    ${v.chain}');
      for (final d in v.directives) {
        print('    → $d');
      }
    }

    group(entry, () {
      test('没有读不出的指令、没有没归类的第三方包', () {
        expect(scan.unparsable, isEmpty,
            reason: '这些 import / export / part 指令读不出地址——看看是不是写法特殊，'
                '是的话改这个用例的 _directivesIn');
        expect(scan.unclassified, isEmpty,
            reason: '这些第三方包还没归类：确认它在网页上用得了就加进 _webOkPackages，'
                '用不了就加进 _webMissingPackages');
      });

      test('基线里的文件都还在', () {
        final missing =
            baseline.where((path) => !File('${root.path}/$path').existsSync());
        expect(missing, isEmpty, reason: '文件改名或删掉了，基线里对应的那一行也要改');
      });

      // 修网页兼容性的时候想看整份名单：
      //   YINXIA_WEB_COMPAT_ALL=1 flutter test test/web_compat_test.dart
      if (Platform.environment['YINXIA_WEB_COMPAT_ALL'] == '1') {
        test('（列出全部）', () {
          final paths = scan.violations.keys.toList()..sort();
          print('从 $entry 出发走得到的文件 ${scan.reached} 个，其中 ${paths.length} 个'
              '无条件 import 了网页上没有的库：');
          for (final path in paths) {
            describe(path);
          }
        }, skip: scan.violations.isEmpty);
      }

      test('网页上走得到的文件里，挡路的文件不许比基线多', () {
        final added = scan.violations.keys
            .where((path) => !baseline.contains(path))
            .toList()
          ..sort();
        if (added.isNotEmpty) {
          printOnFailure('从 $entry 出发走得到的文件 ${scan.reached} 个，'
              '其中 ${scan.violations.length} 个'
              '无条件 import 了网页上没有的库；基线之外的这 ${added.length} 个是新挡路的：');
          for (final path in added) {
            final v = scan.violations[path]!;
            printOnFailure('  $path');
            printOnFailure('      ${v.chain}');
            for (final d in v.directives) {
              printOnFailure('      → $d');
            }
          }
        }
        expect(added, isEmpty,
            reason: '这些新挡路的文件不在基线里。把其中网页上用不了的 import 改成条件 import，'
                '或者把这部分代码挪到只在 io 那一档才被 import 的文件里（design.md §23）');
      });

      test('已经不挡路的文件要从基线里删掉', () {
        final fixed = baseline
            .where((path) => !scan.violations.containsKey(path))
            .toList()
          ..sort();
        expect(fixed, isEmpty, reason: '这些文件已经不挡路了，把基线里对应的行删掉（基线只许变短）');
      });
    });
  }
}
