// 全端多语言核心（PC / Android / iOS / Web 共用，纯 Dart + Flutter，无 dart:io）。
//
// 源语言为简体中文，内建 14 种主流语言：
//   - 简体中文（zh-Hans）、繁體中文（zh-Hant）、English（en）
//   - 日本語（ja）、한국어（ko）
//   - Español（es）、Français（fr）、Deutsch（de）、Português（pt）、Русский（ru）、Italiano（it）
//   - Tiếng Việt（vi）、ภาษาไทย（th）、Bahasa Indonesia（id）
// 并支持「跟随系统」（AppLocaleMode.system）。
//
// 用法：
//   · Widget 内：`context.tr('音乐库')` 或 `context.tr('共 {n} 首', {'n': count})`
//     ——经 `Localizations.of<YxL10n>` 订阅，切换语言时原地热刷新且不丢滚动/播放状态。
//   · 非 BuildContext 层（服务、托盘、异常提示等）：`yxTr('...')` 读取同步更新的
//     `YxL10n.current`。
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/widgets.dart';

import '../config/app_config.dart' show AppLocaleMode;
import 'strings_de.dart';
import 'strings_en.dart';
import 'strings_es.dart';
import 'strings_fr.dart';
import 'strings_id.dart';
import 'strings_it.dart';
import 'strings_ja.dart';
import 'strings_ko.dart';
import 'strings_pt.dart';
import 'strings_ru.dart';
import 'strings_th.dart';
import 'strings_vi.dart';
import 'strings_zh_hant.dart';

/// 实际生效的显示语言（不包含「跟随系统」）。
enum YxLanguage {
  zhHans,
  zhHant,
  en,
  ja,
  ko,
  es,
  fr,
  de,
  pt,
  ru,
  it,
  vi,
  th,
  id;

  Locale get flutterLocale => switch (this) {
        YxLanguage.zhHans =>
          const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
        YxLanguage.zhHant =>
          const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
        YxLanguage.en => const Locale('en'),
        YxLanguage.ja => const Locale('ja'),
        YxLanguage.ko => const Locale('ko'),
        YxLanguage.es => const Locale('es'),
        YxLanguage.fr => const Locale('fr'),
        YxLanguage.de => const Locale('de'),
        YxLanguage.pt => const Locale('pt'),
        YxLanguage.ru => const Locale('ru'),
        YxLanguage.it => const Locale('it'),
        YxLanguage.vi => const Locale('vi'),
        YxLanguage.th => const Locale('th'),
        YxLanguage.id => const Locale('id'),
      };

  static YxLanguage fromLocale(Locale? locale) {
    if (locale == null) return YxLanguage.en;
    final lang = locale.languageCode.toLowerCase();
    if (lang == 'zh') {
      final script = (locale.scriptCode ?? '').toLowerCase();
      final country = (locale.countryCode ?? '').toUpperCase();
      if (script == 'hant' ||
          country == 'TW' ||
          country == 'HK' ||
          country == 'MO') {
        return YxLanguage.zhHant;
      }
      return YxLanguage.zhHans;
    }
    return switch (lang) {
      'ja' => YxLanguage.ja,
      'ko' => YxLanguage.ko,
      'es' => YxLanguage.es,
      'fr' => YxLanguage.fr,
      'de' => YxLanguage.de,
      'pt' => YxLanguage.pt,
      'ru' => YxLanguage.ru,
      'it' => YxLanguage.it,
      'vi' => YxLanguage.vi,
      'th' => YxLanguage.th,
      'id' || 'in' => YxLanguage.id,
      _ => YxLanguage.en,
    };
  }
}

/// 音匣多语言查找器。
class YxL10n {
  const YxL10n(this.language);

  final YxLanguage language;

  /// `MaterialApp.supportedLocales` 列表（顺序同时作为系统回退基准）。
  static const List<Locale> supportedLocales = [
    Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
    Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
    Locale('en'),
    Locale('ja'),
    Locale('ko'),
    Locale('es'),
    Locale('fr'),
    Locale('de'),
    Locale('pt'),
    Locale('ru'),
    Locale('it'),
    Locale('vi'),
    Locale('th'),
    Locale('id'),
  ];

  /// `MaterialApp.localizationsDelegates` 中注册的代理。
  static const LocalizationsDelegate<YxL10n> delegate = _YxL10nDelegate();

  /// 全局当前语言快照，供无 `BuildContext` 层（托盘、错误提示、web_main 回调等）使用。
  /// 由 `_YxL10nDelegate.load` 与 `syncMode` 同步维护。
  static YxL10n current = const YxL10n(YxLanguage.zhHans);

  /// 供 `MaterialApp.locale` 使用：`system` 返回 null，让系统语言经回调解析。
  static Locale? toFlutterLocale(AppLocaleMode mode) => switch (mode) {
        AppLocaleMode.system => null,
        AppLocaleMode.zhHans => YxLanguage.zhHans.flutterLocale,
        AppLocaleMode.zhHant => YxLanguage.zhHant.flutterLocale,
        AppLocaleMode.en => YxLanguage.en.flutterLocale,
        AppLocaleMode.ja => YxLanguage.ja.flutterLocale,
        AppLocaleMode.ko => YxLanguage.ko.flutterLocale,
        AppLocaleMode.es => YxLanguage.es.flutterLocale,
        AppLocaleMode.fr => YxLanguage.fr.flutterLocale,
        AppLocaleMode.de => YxLanguage.de.flutterLocale,
        AppLocaleMode.pt => YxLanguage.pt.flutterLocale,
        AppLocaleMode.ru => YxLanguage.ru.flutterLocale,
        AppLocaleMode.it => YxLanguage.it.flutterLocale,
        AppLocaleMode.vi => YxLanguage.vi.flutterLocale,
        AppLocaleMode.th => YxLanguage.th.flutterLocale,
        AppLocaleMode.id => YxLanguage.id.flutterLocale,
      };

  /// 供 `MaterialApp.localeResolutionCallback` 使用：未内建的系统语言自动回落英文。
  static Locale resolveSystemLocale(
    Locale? deviceLocale,
    Iterable<Locale> supported,
  ) {
    return YxLanguage.fromLocale(deviceLocale).flutterLocale;
  }

  /// 在启动期（`runApp` 之前）先把 `current` 同步好，确保首屏前的错误提示也跟语言一致。
  static void syncMode(AppLocaleMode mode, {Locale? platformLocale}) {
    final lang = switch (mode) {
      AppLocaleMode.system => YxLanguage.fromLocale(platformLocale),
      AppLocaleMode.zhHans => YxLanguage.zhHans,
      AppLocaleMode.zhHant => YxLanguage.zhHant,
      AppLocaleMode.en => YxLanguage.en,
      AppLocaleMode.ja => YxLanguage.ja,
      AppLocaleMode.ko => YxLanguage.ko,
      AppLocaleMode.es => YxLanguage.es,
      AppLocaleMode.fr => YxLanguage.fr,
      AppLocaleMode.de => YxLanguage.de,
      AppLocaleMode.pt => YxLanguage.pt,
      AppLocaleMode.ru => YxLanguage.ru,
      AppLocaleMode.it => YxLanguage.it,
      AppLocaleMode.vi => YxLanguage.vi,
      AppLocaleMode.th => YxLanguage.th,
      AppLocaleMode.id => YxLanguage.id,
    };
    current = YxL10n(lang);
  }

  /// 从 `BuildContext` 取当前多语言对象；单测若未挂 delegate 则平滑退回 [current]。
  static YxL10n of(BuildContext context) {
    return Localizations.of<YxL10n>(context, YxL10n) ?? current;
  }

  /// 语言选项显示名：具体语言始终用母语显示，避免误切后找不到切换入口。
  static String modeLabel(AppLocaleMode mode, BuildContext context) =>
      switch (mode) {
        AppLocaleMode.system => of(context).tr('跟随系统'),
        AppLocaleMode.zhHans => '简体中文',
        AppLocaleMode.zhHant => '繁體中文',
        AppLocaleMode.en => 'English',
        AppLocaleMode.ja => '日本語',
        AppLocaleMode.ko => '한국어',
        AppLocaleMode.es => 'Español',
        AppLocaleMode.fr => 'Français',
        AppLocaleMode.de => 'Deutsch',
        AppLocaleMode.pt => 'Português',
        AppLocaleMode.ru => 'Русский',
        AppLocaleMode.it => 'Italiano',
        AppLocaleMode.vi => 'Tiếng Việt',
        AppLocaleMode.th => 'ภาษาไทย',
        AppLocaleMode.id => 'Bahasa Indonesia',
      };

  Map<String, String> get _table => switch (language) {
        YxLanguage.zhHans => const <String, String>{},
        YxLanguage.zhHant => kStringsZhHant,
        YxLanguage.en => kStringsEn,
        YxLanguage.ja => kStringsJa,
        YxLanguage.ko => kStringsKo,
        YxLanguage.es => kStringsEs,
        YxLanguage.fr => kStringsFr,
        YxLanguage.de => kStringsDe,
        YxLanguage.pt => kStringsPt,
        YxLanguage.ru => kStringsRu,
        YxLanguage.it => kStringsIt,
        YxLanguage.vi => kStringsVi,
        YxLanguage.th => kStringsTh,
        YxLanguage.id => kStringsId,
      };

  /// 翻译简体中文模板并替换 `{key}` 占位符。
  String tr(String zh, [Map<String, Object?>? params]) {
    var out = language == YxLanguage.zhHans ? zh : (_table[zh] ?? zh);
    if (params != null && params.isNotEmpty) {
      params.forEach((key, value) {
        out = out.replaceAll('{$key}', '${value ?? ''}');
      });
    }
    return out;
  }
}

class _YxL10nDelegate extends LocalizationsDelegate<YxL10n> {
  const _YxL10nDelegate();

  @override
  bool isSupported(Locale locale) => true;

  @override
  Future<YxL10n> load(Locale locale) {
    final instance = YxL10n(YxLanguage.fromLocale(locale));
    YxL10n.current = instance;
    return SynchronousFuture<YxL10n>(instance);
  }

  @override
  bool shouldReload(covariant _YxL10nDelegate old) => false;
}

/// Widget 层快捷扩展：`context.tr('音乐库')`。
extension YxL10nContext on BuildContext {
  YxL10n get l10n => YxL10n.of(this);

  String tr(String zh, [Map<String, Object?>? params]) =>
      YxL10n.of(this).tr(zh, params);
}

/// 非 Widget 层（服务、托盘、异常文案等）快捷翻译入口。
String yxTr(String zh, [Map<String, Object?>? params]) =>
    YxL10n.current.tr(zh, params);
