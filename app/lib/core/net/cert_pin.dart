// design.md §19.4：DER 证书的 SHA-256 指纹。
import 'package:crypto/crypto.dart';

String formatFingerprint(List<int> der) => sha256
    .convert(der)
    .bytes
    .map((byte) => byte.toRadixString(16).toUpperCase().padLeft(2, '0'))
    .join(':');

String normalizeFingerprint(String value) =>
    value.toUpperCase().replaceAll(RegExp(r'[\s:]'), '');
