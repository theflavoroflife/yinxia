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
