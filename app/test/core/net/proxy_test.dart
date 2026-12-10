// design.md §19.2 #23（FR-7.7 应用内代理）的纯逻辑：解析用户填的代理地址、把
// 「全局设置 + 系统代理」套到一个地址上（ProxyRules）、连不上时的提示和设置页
// 的状态行。不碰网络和注册表——系统代理设置都是用例里给的。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/net/proxy.dart';

final _google = Uri.parse('https://www.googleapis.com/drive/v3/about');

/// 规则：设置由闭包现读，所以用例里能中途改。
ProxyRules _rules({
  ProxyMode mode = ProxyMode.system,
  String url = '',
  SystemProxy system = SystemProxy.disabled,
}) {
  var settings = ProxySettings(mode: mode, url: url);
  return ProxyRules(settings: () => settings, system: () => system);
}

Matcher _failsWith(String fragment) => throwsA(isA<FormatException>()
    .having((e) => e.message, 'message', contains(fragment)));

void main() {
  group('parseProxyAddress', () {
    test('主机:端口；可以带 http://、首尾空白和结尾的斜杠', () {
      for (final text in [
        '127.0.0.1:7890',
        ' http://127.0.0.1:7890 ',
        'http://127.0.0.1:7890/',
        'proxy.example.com:8080',
      ]) {
        final address = parseProxyAddress(text);
        expect(address.hasCredentials, isFalse, reason: text);
        expect(address.port, text.endsWith('8080') ? 8080 : 7890, reason: text);
        expect(
            address.host,
            text.contains('proxy.example.com')
                ? 'proxy.example.com'
                : '127.0.0.1',
            reason: text);
      }
      expect(parseProxyAddress('127.0.0.1:7890').directive,
          'PROXY 127.0.0.1:7890');
    });

    test('带用户名密码：交给代理，给人看的那份不带密码', () {
      final address =
          parseProxyAddress('http://alice:s3cret@proxy.example.com:8080');
      expect((address.username, address.password), ('alice', 's3cret'));
      expect(address.hasCredentials, isTrue);
      expect(address.directive, 'PROXY alice:s3cret@proxy.example.com:8080');
      expect(address.display, 'alice@proxy.example.com:8080');
    });

    test('用户名和密码里的 % 编码按 URL 的规矩解码：密码里的 @、中文都能用', () {
      // 密码里带 @：写成 %40；指令里出现两个 @ 没关系，HttpClient 按最后一个拆。
      final atSign =
          parseProxyAddress('http://alice:p%40ss@h.example.com:8080');
      expect((atSign.username, atSign.password), ('alice', 'p@ss'));
      expect(atSign.directive, 'PROXY alice:p@ss@h.example.com:8080');
      // 密码里带 : 本来就可以直接写。
      final colon = parseProxyAddress('http://alice:p:w@h.example.com:8080');
      expect((colon.username, colon.password), ('alice', 'p:w'));
      // 中文直接写（Uri 存成 %E7…，这里解回来）。
      final chinese = parseProxyAddress('http://用户:密码@h.example.com:8080');
      expect((chinese.username, chinese.password), ('用户', '密码'));
      // 密码里原本就有 %40 这几个字符：写成 %2540。
      final literal =
          parseProxyAddress('http://alice:p%2540ss@h.example.com:8080');
      expect(literal.password, 'p%40ss');
    });

    test('IPv6 要带方括号，指令里再套回去', () {
      final address = parseProxyAddress('[::1]:7890');
      expect(address.host, '::1');
      expect(address.directive, 'PROXY [::1]:7890');
      expect(address.display, '[::1]:7890');
    });

    test('填错的地址都有对应的说明', () {
      for (final (text, fragment) in <(String, String)>[
        ('', '请填写代理地址'),
        ('   ', '请填写代理地址'),
        ('socks5://127.0.0.1:1080', '不支持 SOCKS'),
        ('socks://127.0.0.1:1080', '不支持 SOCKS'),
        ('https://127.0.0.1:7890', '只能是 http://'),
        ('//127.0.0.1:7890', '请写成 127.0.0.1:7890'),
        ('127.0.0.1', '缺少端口'),
        ('127.0.0.1:0', '1 到 65535'),
        ('127.0.0.1:70000', '1 到 65535'),
        ('127.0.0.1:7890/path', '不要带路径'),
        ('127.0.0.1:7890?x=1', '不要带路径'),
        ('127.0.0.1:abc', '看不懂这个地址'),
        ('http://a:b@c@h:1', '只能有一个 @'),
        ('http://a%40lice:pw@h.example.com:8080', '用户名里不能有'),
        ('http://a%3Alice:pw@h.example.com:8080', '用户名里不能有'),
        ('http://alice:p%FFss@h.example.com:8080', '% 编码不对'),
        // 空格会被 HttpClient 从密码两头去掉，分号会被当成两条指令的分隔。
        ('http://alice:p%20ss@h.example.com:8080', '不能有空格'),
        ('http://alice:p%3Bss@h.example.com:8080', '不能有分号'),
        ('alice@proxy.example.com:8080', '用户名和密码要一起填'),
        ('http://:pw@proxy.example.com:8080', '用户名和密码要一起填'),
      ]) {
        expect(() => parseProxyAddress(text), _failsWith(fragment),
            reason: text);
      }
    });

    test('ProxySettings 的 toString 不带地址（里面可能有密码）', () {
      const settings = ProxySettings(
          mode: ProxyMode.manual, url: 'http://alice:s3cret@h.example:1');
      expect(settings.toString(), 'ProxySettings(manual)');
      expect(settings.toString(), isNot(contains('s3cret')));
    });
  });

  group('ProxyRules.decide', () {
    test('本机地址一律直连，哪怕设了代理', () {
      final rules = _rules(mode: ProxyMode.manual, url: '127.0.0.1:7890');
      for (final host in [
        '127.0.0.1',
        '127.5.6.7',
        'localhost',
        'LOCALHOST',
        'nas.localhost',
        '[::1]',
      ]) {
        final decision = rules.decide(Uri.parse('http://$host:8080/dav'));
        expect(decision.direct, isTrue, reason: host);
        expect(decision.reason, '本机地址一律直连', reason: host);
        expect(rules.findProxy(Uri.parse('http://$host:8080/dav')), 'DIRECT',
            reason: host);
      }
      // 系统代理开着也一样：例外名单不用列回环地址。
      final system = _rules(system: const SystemProxy(server: '10.0.0.1:3128'));
      expect(system.decide(Uri.parse('http://127.0.0.1:1/')).direct, isTrue);
      expect(system.decide(_google).address?.host, '10.0.0.1');
    });

    test('不使用代理：一律直连', () {
      final decision = _rules(mode: ProxyMode.none).decide(_google);
      expect(decision.direct, isTrue);
      expect(decision.reason, '网络代理设成了「不使用代理」');
      expect(_rules(mode: ProxyMode.none).findProxy(_google), 'DIRECT');
    });

    test('手动填写：按填的地址走；每次都重新解析，改了立刻生效', () {
      var settings =
          const ProxySettings(mode: ProxyMode.manual, url: '127.0.0.1:7890');
      final rules = ProxyRules(
          settings: () => settings, system: () => SystemProxy.disabled);
      expect(rules.findProxy(_google), 'PROXY 127.0.0.1:7890');
      settings = const ProxySettings(
          mode: ProxyMode.manual, url: 'http://u:p@[::1]:1080');
      expect(rules.findProxy(Uri.parse('http://example.com/')),
          'PROXY u:p@[::1]:1080');
    });

    test('手动填写：没填地址或地址不对时直连，并说明原因', () {
      final empty = _rules(mode: ProxyMode.manual).decide(_google);
      expect(empty.direct, isTrue);
      expect(empty.reason, '还没有填写代理地址');
      final bad =
          _rules(mode: ProxyMode.manual, url: 'socks5://h:1').decide(_google);
      expect(bad.direct, isTrue);
      expect(
          bad.reason,
          '代理地址没法使用（音匣只支持 HTTP 代理，不支持 SOCKS。'
          '代理软件一般同时提供 HTTP 代理端口，请填那一个）');
      expect(
          _rules(mode: ProxyMode.manual, url: 'socks5://h:1')
              .findProxy(_google),
          'DIRECT');
    });

    test('跟随系统、系统代理没开：直连，findProxy 交给环境变量', () {
      final rules = _rules();
      final decision = rules.decide(_google);
      expect(decision.direct, isTrue);
      expect(decision.fallThrough, isTrue);
      expect(
          decision.reason, Platform.isWindows ? '系统代理没有打开' : '这台设备上没有可读的系统代理');
      expect(rules.findProxy(_google),
          HttpClient.findProxyFromEnvironment(_google));
    });

    test('跟随系统、系统代理开着：按协议取那一条，例外名单里的直连', () {
      final rules = _rules(
          system: const SystemProxy(
              server: 'http=a.internal:80;https=b.internal:443',
              bypass:
                  'localhost;127.*;10.*;192.168.*;*.corp.example.com;<local>'));
      expect(rules.findProxy(_google), 'PROXY b.internal:443');
      expect(rules.findProxy(Uri.parse('http://example.com/a.jpg')),
          'PROXY a.internal:80');
      final bypassed = rules.decide(Uri.https('www.corp.example.com', '/'));
      expect(bypassed.direct, isTrue);
      expect(bypassed.reason, '系统代理的例外名单里有这个地址');
      for (final host in ['10.1.2.3', '192.168.1.2', 'intranet', 'localhost']) {
        expect(rules.decide(Uri.https(host, '/')).direct, isTrue, reason: host);
      }
      // 不带协议名的那一条对所有协议生效；没写端口按 80。
      final plain = _rules(system: const SystemProxy(server: '10.0.0.1'));
      expect(plain.findProxy(_google), 'PROXY 10.0.0.1:80');
      expect(plain.findProxy(Uri.parse('http://example.com/')),
          'PROXY 10.0.0.1:80');
    });

    test('系统代理用不了的情形都说清楚：只配了别的协议、只配了 SOCKS、写坏了', () {
      final ftpOnly = _rules(system: const SystemProxy(server: 'ftp=a:1'));
      expect(ftpOnly.decide(_google).reason, '系统代理没有覆盖 https（只配了别的协议）');
      final socks =
          _rules(system: const SystemProxy(server: 'socks=127.0.0.1:1080'));
      expect(socks.decide(_google).reason, '系统代理只配了 SOCKS，音匣只支持 HTTP 代理');
      expect(socks.findProxy(_google), 'DIRECT');
      for (final server in ['not a host', 'a:abc', 'a:99999']) {
        final broken = _rules(system: SystemProxy(server: server));
        expect(broken.decide(_google).reason, '系统代理的设置音匣看不懂', reason: server);
        expect(broken.findProxy(_google), 'DIRECT', reason: server);
      }
    });

    test('自动配置脚本（PAC）：系统代理没开时说明不支持；开着时按开着的那个走', () {
      final pacOnly = _rules(
          system: const SystemProxy(
              server: '', autoConfigUrl: 'http://proxy/wpad.dat'));
      expect(pacOnly.decide(_google).reason, '系统用的是「自动配置脚本」（PAC），音匣不支持');
      expect(pacOnly.decide(_google).fallThrough, isFalse);
      final pacAndManual = _rules(
          system: const SystemProxy(
              server: '10.0.0.1:3128', autoConfigUrl: 'http://proxy/wpad.dat'));
      expect(pacAndManual.findProxy(_google), 'PROXY 10.0.0.1:3128');
    });
  });

  group('offlineHint', () {
    test('账号没开「走代理」：说怎么打开；设成了不使用代理时一起说', () {
      final hint = _rules().offlineHint(useProxy: false, target: _google)!;
      expect(hint, contains('这个账号没有开「走代理」'));
      expect(hint, contains('「⋯」菜单里打开「走代理」'));
      final none = _rules(mode: ProxyMode.none)
          .offlineHint(useProxy: false, target: _google)!;
      expect(none, contains('网络代理也设成了「不使用代理」'));
    });

    test('已经经过代理还连不上：说代理的地址（不带密码），让人去看代理软件', () {
      final rules = _rules(
          mode: ProxyMode.manual, url: 'http://alice:s3cret@127.0.0.1:7890');
      final hint = rules.offlineHint(useProxy: true, target: _google)!;
      expect(hint, contains('已经经过代理 alice@127.0.0.1:7890'));
      expect(hint, contains('代理软件在运行'));
      expect(hint, isNot(contains('s3cret')));
    });

    test('开了「走代理」但没有可用的代理：按模式给出对应的改法', () {
      expect(_rules().offlineHint(useProxy: true, target: _google),
          contains('打开代理软件的「系统代理」开关'));
      expect(
          _rules(mode: ProxyMode.manual, url: 'socks5://h:1')
              .offlineHint(useProxy: true, target: _google),
          allOf(contains('代理地址没法使用'), contains('请检查「设置 → 音乐源 → 网络代理」')));
      expect(
          _rules(mode: ProxyMode.manual)
              .offlineHint(useProxy: true, target: _google),
          contains('还没有填写代理地址'));
      expect(
          _rules(mode: ProxyMode.none)
              .offlineHint(useProxy: true, target: _google),
          contains('「不使用代理」'));
    });
  });

  group('proxyStatusLine', () {
    test('经过代理 / 直连（可退回环境变量）/ 直连（有原因）', () {
      expect(
          proxyStatusLine(_rules(mode: ProxyMode.manual, url: '127.0.0.1:7890')
              .decide(_google)),
          'Google Drive 的连接将经过代理 127.0.0.1:7890。');
      expect(
          proxyStatusLine(_rules().decide(_google)),
          'Google Drive 目前直连（${Platform.isWindows ? '系统代理没有打开' : '这台设备上没有可读的系统代理'}；'
          '设置了 http_proxy / https_proxy 环境变量时按它走）。');
      expect(proxyStatusLine(_rules(mode: ProxyMode.none).decide(_google)),
          'Google Drive 目前直连：网络代理设成了「不使用代理」。');
    });
  });
}
