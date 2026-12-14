// design.md §19.2 #23（FR-7.7 应用内代理）：「网络代理」三选一的设置值，存在
// config.json 的 network.proxy（AppConfig.proxySettings）。
//
// 单独放在一个不碰 IO 的文件里（design.md §23.4）：AppConfig 是纯模型，网页上
// 也要编它，而 config 层只需要这两个类型。怎么判、提示怎么说都在
// core/net/proxy.dart（那里有读环境变量的 dart:io 代码，它把这两个类型转出去，
// import 它的地方不用改）。

/// `network.proxy.mode` 的线上值。名字就是线上值。
enum ProxyMode {
  /// 跟随系统：Windows 读「设置 → 网络和 Internet → 代理」；系统代理没开时退回
  /// `http_proxy` / `https_proxy` 环境变量（非 Windows 平台只有这一条）。
  system,

  /// 手动填写一个 HTTP 代理地址（`network.proxy.url`）。
  manual,

  /// 不使用代理。
  none,
}

class ProxySettings {
  const ProxySettings({this.mode = ProxyMode.system, this.url = ''});

  final ProxyMode mode;

  /// 手动模式的代理地址，原样存（`主机:端口`，可以带 `http://` 和用户名密码）。
  final String url;

  @override
  bool operator ==(Object other) =>
      other is ProxySettings && other.mode == mode && other.url == url;

  @override
  int get hashCode => Object.hash(mode, url);

  /// 不带地址：地址里可能有密码，不能跟着日志 / 调试输出到处跑。
  @override
  String toString() => 'ProxySettings(${mode.name})';
}
