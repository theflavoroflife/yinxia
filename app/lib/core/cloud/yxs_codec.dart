// design.md §24.3 / §19.10.2–§19.10.4：投递箱文件（.yxs）与 library.json 的纯 Dart
// 编解码，和 C++ 核心（core/src/sync/{crypto,library,mailbox}.cpp）字节级互通。
//
// 文件布局（§19.10.2）：
//   "YXS1"(4) | flags(1，恒 0) | nonce(12) | AES-256-GCM 密文(n) | tag(16)
// AAD：
//   · 普通投递箱文件：`<libraryId>\n<author>\n<fileName>`
//   · library.json 的 keyCheck：`<libraryId>\nkeycheck`
//
// 这个文件不碰 dart:io，也不碰 package:web：底层密码原语经 [CloudCrypto] 注入——
// 浏览器里用原生 Web Crypto API（browser_cloud_crypto.dart），VM 单测里用测试实现。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:yinxia/l10n/yx_l10n.dart';

const kYxsMagic = <int>[0x59, 0x58, 0x53, 0x31]; // "YXS1"
const kYxsNonceLen = 12;
const kYxsTagLen = 16;
const kYxsHeaderLen = 4 + 1 + kYxsNonceLen; // 17
const kYxsMinLen = kYxsHeaderLen + kYxsTagLen; // 33

const kLibraryFormat = 'yinxia-sync';
const kLibraryVersion = 1;
const kKdfAlg = 'pbkdf2-sha256';
const kKeyCheckPlaintext = 'yinxia-key-check';
const kMailboxSchema = 1;

enum YxsCryptoReason { badFormat, tampered }

class YxsCryptoException implements Exception {
  const YxsCryptoException(this.reason, this.message);

  final YxsCryptoReason reason;
  final String message;

  @override
  String toString() => 'YxsCryptoException(${reason.name}): $message';
}

/// 密码原语抽象：浏览器接 `window.crypto.subtle`，单测按需换实现。
abstract class CloudCrypto {
  /// PBKDF2-HMAC-SHA256，返回 32 字节 AES-256 密钥。
  Future<Uint8List> pbkdf2Sha256(
    String passphrase,
    Uint8List salt,
    int iterations,
  );

  /// AES-256-GCM 加密，返回 `ciphertext || tag(16)`（和 Web Crypto 输出一致）。
  Future<Uint8List> aesGcmEncrypt({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
    required Uint8List plaintext,
  });

  /// AES-256-GCM 解密，入参 [ciphertextWithTag] 末尾 16 字节是 tag。
  /// 认证失败抛 [YxsCryptoException]（reason = tampered）。
  Future<Uint8List> aesGcmDecrypt({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
    required Uint8List ciphertextWithTag,
  });

  Uint8List randomBytes(int length);
}

/// 投递箱文件的 AAD（和 core/src/sync/crypto.cpp 的 fileAad 一致）。
Uint8List yxsFileAad(String libraryId, String author, String fileName) =>
    Uint8List.fromList(utf8.encode('$libraryId\n$author\n$fileName'));

/// library.json 里 keyCheck 的固定 AAD（和 core/src/sync/library.cpp 一致）。
Uint8List yxsKeyCheckAad(String libraryId) =>
    Uint8List.fromList(utf8.encode('$libraryId\nkeycheck'));

/// 解析后的 library.json（§19.10.3）。
class YxsLibraryHeader {
  const YxsLibraryHeader({
    required this.libraryId,
    required this.createdAt,
    required this.createdBy,
    required this.iterations,
    required this.salt,
    required this.keyCheck,
  });

  final String libraryId;
  final int createdAt;
  final String createdBy;
  final int iterations;
  final Uint8List salt;
  final Uint8List keyCheck;
}

YxsLibraryHeader parseLibraryJson(String text) {
  final dynamic decoded;
  try {
    decoded = jsonDecode(text);
  } on Object {
    throw YxsCryptoException(
        YxsCryptoReason.badFormat, yxTr('library.json 不是合法 JSON'));
  }
  if (decoded is! Map<String, dynamic>) {
    throw YxsCryptoException(
        YxsCryptoReason.badFormat, yxTr('library.json 顶层必须是对象'));
  }
  if (decoded['format'] != kLibraryFormat) {
    throw YxsCryptoException(YxsCryptoReason.badFormat, yxTr('不是音匣的同步库描述文件'));
  }
  final version = decoded['version'];
  if (version is! int || version != kLibraryVersion) {
    throw YxsCryptoException(YxsCryptoReason.badFormat, yxTr('不支持的同步库版本'));
  }
  final libraryId = decoded['libraryId'];
  if (libraryId is! String || libraryId.isEmpty) {
    throw YxsCryptoException(
        YxsCryptoReason.badFormat, yxTr('library.json 缺少 libraryId'));
  }
  final kdf = decoded['kdf'];
  if (kdf is! Map<String, dynamic> || kdf['alg'] != kKdfAlg) {
    throw YxsCryptoException(YxsCryptoReason.badFormat, yxTr('不支持的密钥派生算法'));
  }
  final iterations = kdf['iterations'];
  final saltStr = kdf['salt'];
  final keyCheckStr = decoded['keyCheck'];
  if (iterations is! int ||
      iterations <= 0 ||
      saltStr is! String ||
      keyCheckStr is! String) {
    throw YxsCryptoException(
        YxsCryptoReason.badFormat, yxTr('library.json 缺少盐、轮数或校验块'));
  }
  try {
    return YxsLibraryHeader(
      libraryId: libraryId,
      createdAt: decoded['createdAt'] is int ? decoded['createdAt'] as int : 0,
      createdBy:
          decoded['createdBy'] is String ? decoded['createdBy'] as String : '',
      iterations: iterations,
      salt: base64Decode(saltStr),
      keyCheck: base64Decode(keyCheckStr),
    );
  } on FormatException {
    throw YxsCryptoException(
        YxsCryptoReason.badFormat, yxTr('library.json 里的 base64 损坏'));
  }
}

/// 封装成 .yxs 二进制。
Future<Uint8List> sealYxs(
  CloudCrypto crypto, {
  required Uint8List key,
  required Uint8List aad,
  required Uint8List plaintext,
  Uint8List? nonceOverride,
}) async {
  if (key.length != 32) {
    throw ArgumentError('AES-256 密钥必须是 32 字节');
  }
  final nonce = nonceOverride ?? crypto.randomBytes(kYxsNonceLen);
  if (nonce.length != kYxsNonceLen) {
    throw ArgumentError('GCM nonce 必须是 12 字节');
  }
  final ctAndTag = await crypto.aesGcmEncrypt(
    key: key,
    nonce: nonce,
    aad: aad,
    plaintext: plaintext,
  );
  final out = Uint8List(kYxsHeaderLen + ctAndTag.length);
  out.setRange(0, 4, kYxsMagic);
  out[4] = 0; // flags
  out.setRange(5, 5 + kYxsNonceLen, nonce);
  out.setRange(kYxsHeaderLen, out.length, ctAndTag);
  return out;
}

/// 解开 .yxs 二进制。
Future<Uint8List> openYxs(
  CloudCrypto crypto, {
  required Uint8List key,
  required Uint8List aad,
  required Uint8List blob,
}) async {
  if (key.length != 32) {
    throw ArgumentError('AES-256 密钥必须是 32 字节');
  }
  if (blob.length < kYxsMinLen) {
    throw YxsCryptoException(YxsCryptoReason.badFormat, yxTr('.yxs 长度不足'));
  }
  for (var i = 0; i < 4; i++) {
    if (blob[i] != kYxsMagic[i]) {
      throw YxsCryptoException(YxsCryptoReason.badFormat, yxTr('.yxs 魔数不匹配'));
    }
  }
  if (blob[4] != 0) {
    throw YxsCryptoException(
        YxsCryptoReason.badFormat, yxTr('不支持的 .yxs flags'));
  }
  final nonce = Uint8List.sublistView(blob, 5, kYxsHeaderLen);
  final ctAndTag = Uint8List.sublistView(blob, kYxsHeaderLen);
  return crypto.aesGcmDecrypt(
    key: key,
    nonce: nonce,
    aad: aad,
    ciphertextWithTag: ctAndTag,
  );
}

/// 用口令解锁 library.json。口令正确返回 32 字节密钥，口令错误返回 null。
Future<Uint8List?> unlockLibraryYxs(
  CloudCrypto crypto,
  YxsLibraryHeader header,
  String passphrase,
) async {
  if (passphrase.isEmpty) return null;
  final key = await crypto.pbkdf2Sha256(
    passphrase,
    header.salt,
    header.iterations,
  );
  if (await verifyLibraryKey(crypto, header, key)) return key;
  return null;
}

/// 校验一个已保存的 32 字节密钥是否匹配 [header]。
Future<bool> verifyLibraryKey(
  CloudCrypto crypto,
  YxsLibraryHeader header,
  Uint8List key,
) async {
  if (key.length != 32) return false;
  try {
    final plain = await openYxs(
      crypto,
      key: key,
      aad: yxsKeyCheckAad(header.libraryId),
      blob: header.keyCheck,
    );
    return utf8.decode(plain) == kKeyCheckPlaintext;
  } on YxsCryptoException {
    return false;
  }
}

/// 解开一个元信息文件（device.yxs / cursors.yxs / catalog.yxs），返回第二行的对象。
Future<Map<String, dynamic>> openMetaYxs(
  CloudCrypto crypto, {
  required Uint8List key,
  required String libraryId,
  required String author,
  required String fileName,
  required String expectedKind,
  required Uint8List blob,
}) async {
  final plain = utf8.decode(await openYxs(
    crypto,
    key: key,
    aad: yxsFileAad(libraryId, author, fileName),
    blob: blob,
  ));
  final nl = plain.indexOf('\n');
  if (nl < 0) {
    throw YxsCryptoException(YxsCryptoReason.badFormat, yxTr('元信息文件缺少正文'));
  }
  final header = jsonDecode(plain.substring(0, nl));
  final body = jsonDecode(plain.substring(nl + 1));
  if (header is! Map<String, dynamic> || body is! Map<String, dynamic>) {
    throw YxsCryptoException(YxsCryptoReason.badFormat, yxTr('元信息文件格式错误'));
  }
  if (header['kind'] != expectedKind || header['author'] != author) {
    throw YxsCryptoException(
        YxsCryptoReason.badFormat, yxTr('元信息头 kind 或 author 不匹配'));
  }
  return body;
}

/// 封装一个元信息文件（device.yxs / cursors.yxs / catalog.yxs）。
Future<Uint8List> sealMetaYxs(
  CloudCrypto crypto, {
  required Uint8List key,
  required String libraryId,
  required String author,
  required String fileName,
  required String kind,
  required String appVersion,
  required int nowMs,
  required Map<String, dynamic> body,
}) {
  final header = <String, dynamic>{
    'kind': kind,
    'author': author,
    'createdAt': nowMs,
    'app': appVersion,
    'schema': kMailboxSchema,
  };
  final plain = '${jsonEncode(header)}\n${jsonEncode(body)}\n';
  return sealYxs(
    crypto,
    key: key,
    aad: yxsFileAad(libraryId, author, fileName),
    plaintext: Uint8List.fromList(utf8.encode(plain)),
  );
}

/// 解开后的分段或快照。
class DecodedMailboxFile {
  const DecodedMailboxFile({
    required this.isSnapshot,
    required this.from,
    required this.to,
    required this.changes,
  });

  final bool isSnapshot;
  final int from;
  final int to;
  final List<Map<String, dynamic>> changes;
}

/// 解开一个分段（seg-*.yxs）或快照（snap-*.yxs）。
Future<DecodedMailboxFile> openMailboxFileYxs(
  CloudCrypto crypto, {
  required Uint8List key,
  required String libraryId,
  required String author,
  required String fileName,
  required Uint8List blob,
}) async {
  final plain = utf8.decode(await openYxs(
    crypto,
    key: key,
    aad: yxsFileAad(libraryId, author, fileName),
    blob: blob,
  ));
  final lines = const LineSplitter().convert(plain);
  Map<String, dynamic>? header;
  final changes = <Map<String, dynamic>>[];
  for (final raw in lines) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    final parsed = jsonDecode(line);
    if (parsed is! Map<String, dynamic>) {
      throw YxsCryptoException(YxsCryptoReason.badFormat, yxTr('NDJSON 行不是对象'));
    }
    if (header == null) {
      header = parsed;
    } else {
      changes.add(parsed);
    }
  }
  if (header == null) {
    throw YxsCryptoException(YxsCryptoReason.badFormat, yxTr('投递箱文件缺少头行'));
  }
  final kind = header['kind'];
  if (kind != 'segment' && kind != 'snapshot') {
    throw YxsCryptoException(YxsCryptoReason.badFormat, yxTr('未知的投递箱文件类型'));
  }
  if (header['author'] != author) {
    throw YxsCryptoException(YxsCryptoReason.badFormat, yxTr('投递箱文件作者与目录不符'));
  }
  final schema = header['schema'];
  if (schema is! int || schema > kMailboxSchema) {
    throw YxsCryptoException(YxsCryptoReason.badFormat, yxTr('不支持的投递箱 schema'));
  }
  final isSnapshot = kind == 'snapshot';
  final from = isSnapshot ? 0 : (header['from'] as int? ?? 0);
  final to =
      isSnapshot ? (header['upTo'] as int? ?? 0) : (header['to'] as int? ?? 0);
  return DecodedMailboxFile(
    isSnapshot: isSnapshot,
    from: from,
    to: to,
    changes: changes,
  );
}

/// 打包一个分段（seg-<from:012>-<to:012>.yxs）。
Future<({String name, Uint8List data})> buildSegmentYxs(
  CloudCrypto crypto, {
  required Uint8List key,
  required String libraryId,
  required String author,
  required String appVersion,
  required int nowMs,
  required int from,
  required int to,
  required List<Map<String, dynamic>> changes,
}) async {
  String pad12(int v) => v.toString().padLeft(12, '0');
  final name = 'seg-${pad12(from)}-${pad12(to)}.yxs';
  final header = <String, dynamic>{
    'kind': 'segment',
    'author': author,
    'from': from,
    'to': to,
    'createdAt': nowMs,
    'app': appVersion,
    'schema': kMailboxSchema,
  };
  final buf = StringBuffer()..writeln(jsonEncode(header));
  for (final c in changes) {
    buf.writeln(jsonEncode(c));
  }
  final data = await sealYxs(
    crypto,
    key: key,
    aad: yxsFileAad(libraryId, author, name),
    plaintext: Uint8List.fromList(utf8.encode(buf.toString())),
  );
  return (name: name, data: data);
}

/// 打包一个快照（snap-<upTo:012>.yxs，§19.10.8），用于压缩本浏览器积累的多个小分段。
Future<({String name, Uint8List data})> buildSnapshotYxs(
  CloudCrypto crypto, {
  required Uint8List key,
  required String libraryId,
  required String author,
  required String appVersion,
  required int nowMs,
  required int upTo,
  required List<Map<String, dynamic>> changes,
}) async {
  final name = 'snap-${upTo.toString().padLeft(12, '0')}.yxs';
  final header = <String, dynamic>{
    'kind': 'snapshot',
    'author': author,
    'upTo': upTo,
    'createdAt': nowMs,
    'app': appVersion,
    'schema': kMailboxSchema,
  };
  final buf = StringBuffer()..writeln(jsonEncode(header));
  for (final c in changes) {
    buf.writeln(jsonEncode(c));
  }
  final data = await sealYxs(
    crypto,
    key: key,
    aad: yxsFileAad(libraryId, author, name),
    plaintext: Uint8List.fromList(utf8.encode(buf.toString())),
  );
  return (name: name, data: data);
}
