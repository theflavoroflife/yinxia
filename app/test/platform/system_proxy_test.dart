// design.md §19.2 #23（FR-7.7）：读 Windows 的系统代理设置。只读注册表，不改
// 任何系统设置。Windows 上拿 `reg query` 的输出对一遍（系统自带的工具读的是
// 同一个键）；别的平台只验「不抛异常、当没开」。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/net/proxy.dart';
import 'package:yinxia/platform/system_proxy.dart';

/// `reg query` 的输出里一个值的原文（按系统代码页解码；这几个值都是 ASCII，
/// 中文系统的 GBK 也读得对）。REG_BINARY 的值会折成好几行，这里不取它。
Map<String, String> _regQueryValues(String output) {
  final values = <String, String>{};
  for (final line in const LineSplitter().convert(output)) {
    final match =
        RegExp(r'^\s+(\S+)\s+(REG_SZ|REG_DWORD)\s+(.*)$').firstMatch(line);
    if (match != null) values[match.group(1)!] = match.group(3)!.trim();
  }
  return values;
}

void main() {
  test('读系统代理不抛异常；值是原样的整数 / 字符串，关着时地址留空', () {
    final values = readProxySettings();
    for (final value in values.values) {
      expect(value is int || value is String, isTrue, reason: '$value');
    }
    final proxy = readSystemProxy();
    final server = values['ProxyServer'];
    if (values['ProxyEnable'] != 1 ||
        server is! String ||
        server.trim().isEmpty) {
      expect(proxy.enabled, isFalse, reason: '系统代理没开：地址不该被任何人用上');
      expect(proxy.server, '');
    } else {
      expect(proxy.server, server);
      expect(proxy.enabled, isTrue);
    }
    expect(proxy.bypass, values['ProxyOverride'] ?? '');
    expect(proxy.autoConfigUrl, values['AutoConfigURL'] ?? '');
  });

  test('Windows 上和 reg query 的结果一致', () async {
    if (!Platform.isWindows) return;
    final result = await Process.run('reg', [
      'query',
      r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings',
    ]);
    // 跑不起 reg（精简系统 / 权限）就只验上一条。
    if (result.exitCode != 0) return;
    final reg = _regQueryValues('${result.stdout}');
    final values = readProxySettings();
    final enable = reg['ProxyEnable'];
    if (enable != null) {
      expect(values['ProxyEnable'], int.parse(enable.substring(2), radix: 16));
    } else {
      expect(values.containsKey('ProxyEnable'), isFalse);
    }
    for (final name in ['ProxyServer', 'ProxyOverride', 'AutoConfigURL']) {
      if (reg[name] case final text?) {
        expect(values[name], text, reason: name);
      } else {
        expect(values.containsKey(name), isFalse, reason: name);
      }
    }
  }, skip: !Platform.isWindows);

  test('注册表的值变成规则：关着的地址不外传，开着的按原文解析', () {
    final off = systemProxyFromValues({
      'ProxyEnable': 0,
      'ProxyServer': '127.0.0.1:7897',
      'ProxyOverride': 'localhost;127.*;<local>',
    });
    expect(off.enabled, isFalse);
    expect(off.server, '');
    expect(off.bypass, 'localhost;127.*;<local>');
    expect(off.shouldBypass(Uri.parse('https://nas/')), isTrue);

    final on = systemProxyFromValues({
      'ProxyEnable': 1,
      'ProxyServer': '127.0.0.1:7897',
    });
    final rules =
        ProxyRules(settings: () => const ProxySettings(), system: () => on);
    expect(rules.findProxy(Uri.parse('https://www.googleapis.com/drive/v3')),
        'PROXY 127.0.0.1:7897');
    expect(systemProxyFromValues(const {}).enabled, isFalse);
  });
}
