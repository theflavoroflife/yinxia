// QQ 音乐 musics.fcg 纯 Dart 协议签名与基础工具（docs/mobile-downloader-design.md §4.1）。
//
// 纯 Dart，不碰 dart:io / package:web，PC / Android / iOS / Web 均可编译与单测。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// 2026-12 实测与 QQ 音乐网页端 vendor.js `_getSecuritySign` 逐字节一致的
/// `zzc` SHA-1 签名算法：不依赖 Node.js 或任何外部脚本。
String qqMusicZzcSign(String payload) {
  final hex = sha1.convert(utf8.encode(payload)).toString().toUpperCase();
  const p1Indexes = <int>[23, 14, 6, 36, 16, 40, 7, 19];
  const p2Indexes = <int>[16, 1, 32, 12, 19, 27, 8, 5];
  const scramble = <int>[
    89,
    39,
    179,
    150,
    218,
    82,
    58,
    252,
    177,
    52,
    186,
    123,
    120,
    64,
    242,
    133,
    143,
    161,
    121,
    179,
  ];

  final p1 = StringBuffer();
  for (final idx in p1Indexes) {
    if (idx < hex.length) p1.write(hex[idx]);
  }
  final p2 = StringBuffer();
  for (final idx in p2Indexes) {
    if (idx < hex.length) p2.write(hex[idx]);
  }

  final bytes = Uint8List(20);
  for (var i = 0; i < 20; i++) {
    final byte = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    bytes[i] = byte ^ scramble[i];
  }
  final b64 = base64Encode(bytes).replaceAll(RegExp(r'[+/=]'), '');
  return 'zzc$p1$b64$p2'.toLowerCase();
}

/// 清洗粘贴进来的 Cookie 字符串（去掉换行、首尾空白及误粘的 `Cookie:` 前缀）。
String cleanQqCookie(String raw) {
  var s = raw.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
  if (s.toLowerCase().startsWith('cookie:')) {
    s = s.substring(7).trim();
  }
  return s;
}

/// 从 Cookie 串中读取指定键的值；不存在时返回空串。
String extractQqCookieValue(String cookie, String key) {
  final escaped = RegExp.escape(key);
  final match = RegExp('(?:^|;\\s*)$escaped=([^;]*)').firstMatch(cookie);
  return match?.group(1)?.trim() ?? '';
}

/// 将 Cookie 里的 `uin`（可能带 `o`/`O`/前导 `0`）规整为纯数字，缺省返回 `'0'`。
String normalizeQqUin(String cookie) {
  var raw = extractQqCookieValue(cookie, 'uin');
  if (raw.isEmpty) {
    raw = extractQqCookieValue(cookie, 'wxuin');
  }
  if (raw.isEmpty) return '0';
  final stripped = raw.replaceFirst(RegExp(r'^[oO0]+'), '');
  if (stripped.isNotEmpty && RegExp(r'^\d+$').hasMatch(stripped)) {
    return stripped;
  }
  final digits = RegExp(r'\d+').firstMatch(raw)?.group(0);
  return digits ?? '0';
}

/// 按 QQ 音乐前端规约从 `qqmusic_key` / `qm_keyst` / `p_skey` / `skey` 算 `g_tk`。
int calculateQqGtk(String cookie) {
  const candidates = <String>[
    'qqmusic_key',
    'qm_keyst',
    'p_skey',
    'skey',
    'p_lskey',
    'lskey',
  ];
  var token = '';
  for (final name in candidates) {
    final value = extractQqCookieValue(cookie, name);
    if (value.isNotEmpty) {
      token = value;
      break;
    }
  }
  var hash = 5381;
  for (var i = 0; i < token.length; i++) {
    hash += (hash << 5) + token.codeUnitAt(i);
    hash &= 0x7FFFFFFF;
  }
  return hash & 0x7FFFFFFF;
}

/// 判断一串 Cookie 是否至少包含登录所需的账号标识与密钥。
bool hasQqLoginCredential(String cookie) {
  final cleaned = cleanQqCookie(cookie);
  if (cleaned.isEmpty) return false;
  final hasKey = extractQqCookieValue(cleaned, 'qqmusic_key').isNotEmpty ||
      extractQqCookieValue(cleaned, 'qm_keyst').isNotEmpty ||
      extractQqCookieValue(cleaned, 'p_skey').isNotEmpty ||
      extractQqCookieValue(cleaned, 'skey').isNotEmpty;
  final hasUser = normalizeQqUin(cleaned) != '0' ||
      extractQqCookieValue(cleaned, 'wxunionid').isNotEmpty ||
      extractQqCookieValue(cleaned, 'psrf_qqopenid').isNotEmpty;
  return hasKey && hasUser;
}

/// 将歌手与歌名清洗为跨平台安全文件名（不含扩展名）。
String sanitizeAudioFileName(String artist, String title) {
  final a = artist.trim();
  final t = title.trim();
  final raw = a.isEmpty ? (t.isEmpty ? 'unknown' : t) : '$a - $t';
  final cleaned = raw
      .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim()
      .replaceAll(RegExp(r'^\.+|\.+$'), '');
  if (cleaned.isEmpty) return 'unknown';
  return cleaned.length > 140 ? cleaned.substring(0, 140).trim() : cleaned;
}
