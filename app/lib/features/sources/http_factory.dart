// design.md §19.4：固定指纹时禁用默认信任根，确保每条 TLS 连接均检查指纹。
import 'dart:io';

import '../../core/net/cert_pin.dart';

HttpClient storageHttpClient({
  String fingerprint = '',
  bool trustFirst = false,
  void Function(String fingerprint)? onFingerprint,
  String Function(Uri)? findProxy,
}) {
  final pin = normalizeFingerprint(fingerprint);
  final verify = pin.isNotEmpty || trustFirst;
  final client = HttpClient(
      context: verify ? SecurityContext(withTrustedRoots: false) : null)
    ..connectionTimeout = const Duration(seconds: 10)
    // 老安卓/移动 VPN 代理下长连接容易静默半开卡死：缩短空闲保活时间。
    ..idleTimeout = const Duration(seconds: 15)
    ..autoUncompress = false;
  client.findProxy = findProxy ?? (_) => 'DIRECT';
  if (verify) {
    String? first;
    client.badCertificateCallback = (certificate, _, __) {
      final observed = formatFingerprint(certificate.der);
      final normalized = normalizeFingerprint(observed);
      if (pin.isNotEmpty
          ? normalized != pin
          : first != null && normalized != first) {
        return false;
      }
      first ??= normalized;
      onFingerprint?.call(observed);
      return true;
    };
  }
  return client;
}
