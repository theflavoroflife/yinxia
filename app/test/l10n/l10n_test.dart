import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/config/app_config.dart';
import 'package:yinxia/config/providers.dart';
import 'package:yinxia/l10n/strings_de.dart';
import 'package:yinxia/l10n/strings_en.dart';
import 'package:yinxia/l10n/strings_es.dart';
import 'package:yinxia/l10n/strings_fr.dart';
import 'package:yinxia/l10n/strings_id.dart';
import 'package:yinxia/l10n/strings_it.dart';
import 'package:yinxia/l10n/strings_ja.dart';
import 'package:yinxia/l10n/strings_ko.dart';
import 'package:yinxia/l10n/strings_pt.dart';
import 'package:yinxia/l10n/strings_ru.dart';
import 'package:yinxia/l10n/strings_th.dart';
import 'package:yinxia/l10n/strings_vi.dart';
import 'package:yinxia/l10n/strings_zh_hant.dart';
import 'package:yinxia/l10n/yx_l10n.dart';
import 'package:yinxia/ui/settings/web_settings_page.dart';
import 'package:yinxia/ui/theme/theme.dart';

import '../fake_player.dart';

void main() {
  tearDown(() {
    YxL10n.current = const YxL10n(YxLanguage.zhHans);
  });

  test('AppLocaleMode 编码解析与 AppConfig 读写往返', () {
    expect(AppLocaleMode.fromCode('system'), AppLocaleMode.system);
    expect(AppLocaleMode.fromCode('zh'), AppLocaleMode.zhHans);
    expect(AppLocaleMode.fromCode('zh_CN'), AppLocaleMode.zhHans);
    expect(AppLocaleMode.fromCode('zh-Hans'), AppLocaleMode.zhHans);
    expect(AppLocaleMode.fromCode('zh_TW'), AppLocaleMode.zhHant);
    expect(AppLocaleMode.fromCode('zh-HK'), AppLocaleMode.zhHant);
    expect(AppLocaleMode.fromCode('zh-Hant'), AppLocaleMode.zhHant);
    expect(AppLocaleMode.fromCode('en'), AppLocaleMode.en);
    expect(AppLocaleMode.fromCode('en_US'), AppLocaleMode.en);
    expect(AppLocaleMode.fromCode('ja'), AppLocaleMode.ja);
    expect(AppLocaleMode.fromCode('ko-KR'), AppLocaleMode.ko);
    expect(AppLocaleMode.fromCode('es-MX'), AppLocaleMode.es);
    expect(AppLocaleMode.fromCode('fr-FR'), AppLocaleMode.fr);
    expect(AppLocaleMode.fromCode('de-DE'), AppLocaleMode.de);
    expect(AppLocaleMode.fromCode('pt-BR'), AppLocaleMode.pt);
    expect(AppLocaleMode.fromCode('ru-RU'), AppLocaleMode.ru);
    expect(AppLocaleMode.fromCode('it-IT'), AppLocaleMode.it);
    expect(AppLocaleMode.fromCode('vi-VN'), AppLocaleMode.vi);
    expect(AppLocaleMode.fromCode('th-TH'), AppLocaleMode.th);
    expect(AppLocaleMode.fromCode('id-ID'), AppLocaleMode.id);
    expect(AppLocaleMode.fromCode('in-ID'), AppLocaleMode.id);
    expect(AppLocaleMode.fromCode('unknown'), AppLocaleMode.system);

    // 真实新配置默认跟随系统，测试空配置默认简体中文以保住存量中文测试。
    final fresh = AppConfig.fromJson({'version': 1});
    expect(fresh.locale, AppLocaleMode.system);
    fresh.locale = AppLocaleMode.ja;
    expect(fresh.locale, AppLocaleMode.ja);

    final testing = AppConfig.forTesting();
    expect(testing.locale, AppLocaleMode.zhHans);
  });

  test('YxLanguage.fromLocale 正确解析系统语言并回退到英文', () {
    expect(
      YxLanguage.fromLocale(const Locale('zh', 'CN')),
      YxLanguage.zhHans,
    );
    expect(
      YxLanguage.fromLocale(
        const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
      ),
      YxLanguage.zhHans,
    );
    expect(
      YxLanguage.fromLocale(const Locale('zh', 'TW')),
      YxLanguage.zhHant,
    );
    expect(
      YxLanguage.fromLocale(const Locale('zh', 'HK')),
      YxLanguage.zhHant,
    );
    expect(YxLanguage.fromLocale(const Locale('en', 'US')), YxLanguage.en);
    expect(YxLanguage.fromLocale(const Locale('ja', 'JP')), YxLanguage.ja);
    expect(YxLanguage.fromLocale(const Locale('ko', 'KR')), YxLanguage.ko);
    expect(YxLanguage.fromLocale(const Locale('es', 'ES')), YxLanguage.es);
    expect(YxLanguage.fromLocale(const Locale('fr', 'FR')), YxLanguage.fr);
    expect(YxLanguage.fromLocale(const Locale('de', 'DE')), YxLanguage.de);
    expect(YxLanguage.fromLocale(const Locale('pt', 'BR')), YxLanguage.pt);
    expect(YxLanguage.fromLocale(const Locale('ru', 'RU')), YxLanguage.ru);
    expect(YxLanguage.fromLocale(const Locale('it', 'IT')), YxLanguage.it);
    expect(YxLanguage.fromLocale(const Locale('vi', 'VN')), YxLanguage.vi);
    expect(YxLanguage.fromLocale(const Locale('th', 'TH')), YxLanguage.th);
    expect(YxLanguage.fromLocale(const Locale('id', 'ID')), YxLanguage.id);
    expect(YxLanguage.fromLocale(const Locale('sv', 'SE')), YxLanguage.en);
    expect(YxLanguage.fromLocale(null), YxLanguage.en);
  });

  test('全仓 tr/yxTr 词条在 13 套目标语言词典中 100% 覆盖且占位符一致', () {
    final libDir = Directory('lib');
    expect(libDir.existsSync(), isTrue);

    final extracted = _extractAllKeys(libDir);
    expect(extracted.keys, isNotEmpty);
    expect(
      extracted.dynamicCalls,
      isEmpty,
      reason: '发现非字面量 tr/yxTr 调用：${extracted.dynamicCalls.take(5)}',
    );

    final tables = <String, Map<String, String>>{
      'zh-Hant': kStringsZhHant,
      'en': kStringsEn,
      'ja': kStringsJa,
      'ko': kStringsKo,
      'es': kStringsEs,
      'fr': kStringsFr,
      'de': kStringsDe,
      'pt': kStringsPt,
      'ru': kStringsRu,
      'it': kStringsIt,
      'vi': kStringsVi,
      'th': kStringsTh,
      'id': kStringsId,
    };
    final phRe = RegExp(r'\{[a-zA-Z_][a-zA-Z0-9_]*\}');

    for (final entry in tables.entries) {
      final lang = entry.key;
      final map = entry.value;
      final missing = <String>[];
      final empty = <String>[];
      final mismatch = <String>[];

      for (final key in extracted.keys) {
        if (!map.containsKey(key)) {
          missing.add(key);
          continue;
        }
        final val = map[key]!;
        if (val.isEmpty) {
          empty.add(key);
          continue;
        }
        final srcPh = phRe.allMatches(key).map((m) => m.group(0)!).toList()
          ..sort();
        final dstPh = phRe.allMatches(val).map((m) => m.group(0)!).toList()
          ..sort();
        if (srcPh.join(',') != dstPh.join(',')) {
          mismatch.add('$key => $val ($srcPh vs $dstPh)');
        }
      }

      expect(missing, isEmpty,
          reason: '$lang 缺少 ${missing.length} 条翻译：${missing.take(5)}');
      expect(empty, isEmpty,
          reason: '$lang 存在 ${empty.length} 条空翻译：${empty.take(5)}');
      expect(mismatch, isEmpty,
          reason: '$lang 存在 ${mismatch.length} 条占位符不一致：${mismatch.take(5)}');
    }
  });

  testWidgets('设置页切换语言后界面实时刷新并持久化到 AppConfig', (tester) async {
    Map<String, dynamic>? saved;
    final config = AppConfig.fromJson(
      {'version': 1, 'locale': 'zh-Hans'},
      persist: (j) => saved = Map<String, dynamic>.from(j),
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ...FakePlayer().overridesWith(config),
          localeModeProvider.overrideWith((_) => config.locale),
          themeModeProvider.overrideWith((_) => config.theme),
          unpairProvider.overrideWithValue(() async {}),
        ],
        child: Consumer(
          builder: (context, ref, _) {
            final localeMode = ref.watch(localeModeProvider);
            return MaterialApp(
              locale: YxL10n.toFlutterLocale(localeMode),
              supportedLocales: YxL10n.supportedLocales,
              localeResolutionCallback: YxL10n.resolveSystemLocale,
              localizationsDelegates: const [
                YxL10n.delegate,
                ...GlobalMaterialLocalizations.delegates,
              ],
              theme: buildYxLightTheme(),
              home: const Scaffold(body: SettingsPage(showHeading: true)),
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('设置'), findsOneWidget);
    expect(find.text('外观'), findsOneWidget);
    expect(find.text('语言'), findsOneWidget);

    // 切到 English
    await tester.tap(find.byType(DropdownButton<AppLocaleMode>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('English').last);
    await tester.pumpAndSettle();

    expect(config.locale, AppLocaleMode.en);
    expect(saved?['locale'], 'en');
    expect(find.text(kStringsEn['设置']!), findsOneWidget);
    expect(find.text(kStringsEn['外观']!), findsOneWidget);
    expect(find.text(kStringsEn['语言']!), findsOneWidget);

    // 切到 日本語
    await tester.tap(find.byType(DropdownButton<AppLocaleMode>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('日本語').last);
    await tester.pumpAndSettle();

    expect(config.locale, AppLocaleMode.ja);
    expect(saved?['locale'], 'ja');
    expect(find.text(kStringsJa['设置']!), findsOneWidget);
    expect(find.text(kStringsJa['语言']!), findsOneWidget);

    // 切到 한국어
    await tester.tap(find.byType(DropdownButton<AppLocaleMode>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('한국어').last);
    await tester.pumpAndSettle();

    expect(config.locale, AppLocaleMode.ko);
    expect(saved?['locale'], 'ko');
    expect(find.text(kStringsKo['设置']!), findsOneWidget);
    expect(find.text(kStringsKo['语言']!), findsOneWidget);

    // 切到 繁體中文
    await tester.tap(find.byType(DropdownButton<AppLocaleMode>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('繁體中文').last);
    await tester.pumpAndSettle();

    expect(config.locale, AppLocaleMode.zhHant);
    expect(saved?['locale'], 'zh-Hant');
    expect(find.text(kStringsZhHant['设置']!), findsOneWidget);
    expect(find.text(kStringsZhHant['语言']!), findsOneWidget);

    // 抽检新增主流外语（Español / Русский / ภาษาไทย）切换与 Cupertino/Material 本地化代理无报错
    for (final step in [
      (label: 'Español', mode: AppLocaleMode.es, code: 'es', map: kStringsEs),
      (label: 'Русский', mode: AppLocaleMode.ru, code: 'ru', map: kStringsRu),
      (label: 'ภาษาไทย', mode: AppLocaleMode.th, code: 'th', map: kStringsTh),
    ]) {
      await tester.tap(find.byType(DropdownButton<AppLocaleMode>));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text(step.label).last,
        100,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.tap(find.text(step.label).last);
      await tester.pumpAndSettle();

      expect(config.locale, step.mode);
      expect(saved?['locale'], step.code);
      expect(find.text(step.map['设置']!), findsOneWidget);
      expect(find.text(step.map['语言']!), findsOneWidget);
    }
  });
}

({Set<String> keys, List<String> dynamicCalls}) _extractAllKeys(
  Directory libDir,
) {
  final callRe = RegExp(r'(?:(?<![\w$])yxTr|\.\s*tr)\s*\(');
  final keys = <String>{};
  final dynamicCalls = <String>[];

  for (final entity in libDir.listSync(recursive: true)) {
    if (entity is! File || !entity.path.endsWith('.dart')) continue;
    final norm = entity.path.replaceAll('\\', '/');
    if (norm.contains('/l10n/')) continue;
    final src = entity.readAsStringSync();
    for (final m in callRe.allMatches(src)) {
      final lineStart = src.lastIndexOf('\n', m.start) + 1;
      final prefix = src.substring(lineStart, m.start);
      if (prefix.contains('//')) continue;
      final parsed = _parseDartString(src, m.end);
      if (parsed == null) {
        dynamicCalls.add('$norm:${m.start}');
      } else {
        keys.add(parsed);
      }
    }
  }
  return (keys: keys, dynamicCalls: dynamicCalls);
}

String? _parseDartString(String src, int pos) {
  final n = src.length;
  final parts = <String>[];
  var cur = pos;
  while (true) {
    while (cur < n) {
      final ch = src[cur];
      if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n') {
        cur++;
      } else if (cur + 1 < n && src[cur] == '/' && src[cur + 1] == '/') {
        final nl = src.indexOf('\n', cur);
        cur = nl < 0 ? n : nl + 1;
      } else {
        break;
      }
    }
    if (cur >= n) break;
    var raw = false;
    if (src[cur] == 'r' &&
        cur + 1 < n &&
        (src[cur + 1] == "'" || src[cur + 1] == '"')) {
      raw = true;
      cur++;
    }
    if (cur >= n || (src[cur] != "'" && src[cur] != '"')) break;
    final quote = src[cur];
    final triple = cur + 2 < n && src.substring(cur, cur + 3) == quote * 3;
    if (triple) {
      cur += 3;
      final end = src.indexOf(quote * 3, cur);
      if (end < 0) return null;
      var chunk = src.substring(cur, end);
      cur = end + 3;
      if (!raw) {
        chunk = chunk
            .replaceAll(r'\n', '\n')
            .replaceAll(r'\r', '\r')
            .replaceAll(r'\t', '\t')
            .replaceAll(r"\'", "'")
            .replaceAll(r'\"', '"')
            .replaceAll(r'\$', r'$')
            .replaceAll(r'\\', r'\');
      }
      parts.add(chunk);
    } else {
      cur++;
      final buf = StringBuffer();
      while (cur < n && src[cur] != quote) {
        if (src[cur] == r'\' && !raw && cur + 1 < n) {
          final nxt = src[cur + 1];
          switch (nxt) {
            case 'n':
              buf.write('\n');
            case 'r':
              buf.write('\r');
            case 't':
              buf.write('\t');
            case r'\':
              buf.write(r'\');
            case "'":
              buf.write("'");
            case '"':
              buf.write('"');
            case r'$':
              buf.write(r'$');
            default:
              buf.write(nxt);
          }
          cur += 2;
        } else {
          buf.write(src[cur]);
          cur++;
        }
      }
      if (cur >= n || src[cur] != quote) return null;
      cur++;
      parts.add(buf.toString());
    }
  }
  return parts.isEmpty ? null : parts.join();
}
