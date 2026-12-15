import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/cloud/yxs_codec.dart';

/// 测试用的可逆认证加密实现：校验 key / nonce / aad 完全一致，格式与真实
/// AES-256-GCM 一致（返回 ciphertext || 16B tag）。真实浏览器的 AES-GCM / PBKDF2
/// 走原生 Web Crypto API（browser_cloud_crypto.dart）。
class FakeCloudCrypto implements CloudCrypto {
  int _counter = 1;

  @override
  Future<Uint8List> pbkdf2Sha256(
    String passphrase,
    Uint8List salt,
    int iterations,
  ) async {
    final digest = crypto.sha256.convert([
      ...utf8.encode(passphrase),
      ...salt,
      ...utf8.encode(':$iterations'),
    ]);
    return Uint8List.fromList(digest.bytes);
  }

  Uint8List _keystream(Uint8List key, Uint8List nonce, int length) {
    final out = Uint8List(length);
    var offset = 0;
    var block = 0;
    while (offset < length) {
      final d = crypto.sha256.convert([...key, ...nonce, block++]).bytes;
      final take = (length - offset) < d.length ? (length - offset) : d.length;
      out.setRange(offset, offset + take, d);
      offset += take;
    }
    return out;
  }

  Uint8List _tag(
      Uint8List key, Uint8List nonce, Uint8List aad, Uint8List ciphertext) {
    final mac = crypto.Hmac(crypto.sha256, key).convert([
      ...nonce,
      0xFF,
      ...aad,
      0xFE,
      ...ciphertext,
    ]).bytes;
    return Uint8List.fromList(mac.sublist(0, kYxsTagLen));
  }

  @override
  Future<Uint8List> aesGcmEncrypt({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
    required Uint8List plaintext,
  }) async {
    final ks = _keystream(key, nonce, plaintext.length);
    final ct = Uint8List(plaintext.length);
    for (var i = 0; i < plaintext.length; i++) {
      ct[i] = plaintext[i] ^ ks[i];
    }
    final tag = _tag(key, nonce, aad, ct);
    final out = Uint8List(ct.length + kYxsTagLen);
    out.setRange(0, ct.length, ct);
    out.setRange(ct.length, out.length, tag);
    return out;
  }

  @override
  Future<Uint8List> aesGcmDecrypt({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
    required Uint8List ciphertextWithTag,
  }) async {
    if (ciphertextWithTag.length < kYxsTagLen) {
      throw const YxsCryptoException(YxsCryptoReason.tampered, '密文长度不足');
    }
    final ctLen = ciphertextWithTag.length - kYxsTagLen;
    final ct = Uint8List.sublistView(ciphertextWithTag, 0, ctLen);
    final actualTag = Uint8List.sublistView(ciphertextWithTag, ctLen);
    final expectedTag = _tag(key, nonce, aad, ct);
    var diff = 0;
    for (var i = 0; i < kYxsTagLen; i++) {
      diff |= actualTag[i] ^ expectedTag[i];
    }
    if (diff != 0) {
      throw const YxsCryptoException(YxsCryptoReason.tampered, '认证标签不匹配');
    }
    final ks = _keystream(key, nonce, ctLen);
    final pt = Uint8List(ctLen);
    for (var i = 0; i < ctLen; i++) {
      pt[i] = ct[i] ^ ks[i];
    }
    return pt;
  }

  @override
  Uint8List randomBytes(int length) {
    final out = Uint8List(length);
    for (var i = 0; i < length; i++) {
      out[i] = (_counter++ * 31) & 0xFF;
    }
    return out;
  }
}

void main() {
  final fakeCrypto = FakeCloudCrypto();

  test('sealYxs / openYxs 校验魔数、AAD 与篡改', () async {
    final key = Uint8List.fromList(List.generate(32, (i) => i));
    final aad = yxsFileAad('lib-1', 'dev-a', 'catalog.yxs');
    final blob = await sealYxs(
      fakeCrypto,
      key: key,
      aad: aad,
      plaintext: Uint8List.fromList(utf8.encode('hello yinxia')),
    );
    expect(utf8.decode(blob.sublist(0, 4)), 'YXS1');
    expect(blob[4], 0);

    final plain = await openYxs(fakeCrypto, key: key, aad: aad, blob: blob);
    expect(utf8.decode(plain), 'hello yinxia');

    // AAD 改文件名就解不开
    await expectLater(
      openYxs(
        fakeCrypto,
        key: key,
        aad: yxsFileAad('lib-1', 'dev-a', 'device.yxs'),
        blob: blob,
      ),
      throwsA(isA<YxsCryptoException>()
          .having((e) => e.reason, 'reason', YxsCryptoReason.tampered)),
    );

    // 改 1 个字节就解不开
    final broken = Uint8List.fromList(blob);
    broken[broken.length - 1] ^= 0x01;
    await expectLater(
      openYxs(fakeCrypto, key: key, aad: aad, blob: broken),
      throwsA(isA<YxsCryptoException>()
          .having((e) => e.reason, 'reason', YxsCryptoReason.tampered)),
    );

    // 魔数不对报 badFormat
    final badMagic = Uint8List.fromList(blob);
    badMagic[0] = 0x00;
    await expectLater(
      openYxs(fakeCrypto, key: key, aad: aad, blob: badMagic),
      throwsA(isA<YxsCryptoException>()
          .having((e) => e.reason, 'reason', YxsCryptoReason.badFormat)),
    );
  });

  test('library.json 解析与口令解锁', () async {
    final salt = Uint8List.fromList(List.generate(16, (i) => i + 10));
    final key = await fakeCrypto.pbkdf2Sha256('secret-pass', salt, 1000);
    final checkBlob = await sealYxs(
      fakeCrypto,
      key: key,
      aad: yxsKeyCheckAad('lib-42'),
      plaintext: Uint8List.fromList(utf8.encode(kKeyCheckPlaintext)),
    );
    final libJson = jsonEncode({
      'format': kLibraryFormat,
      'version': kLibraryVersion,
      'libraryId': 'lib-42',
      'createdAt': 1000,
      'createdBy': 'dev-a',
      'kdf': {
        'alg': kKdfAlg,
        'iterations': 1000,
        'salt': base64Encode(salt),
      },
      'keyCheck': base64Encode(checkBlob),
    });

    final header = parseLibraryJson(libJson);
    expect(header.libraryId, 'lib-42');
    expect(header.iterations, 1000);

    final ok = await unlockLibraryYxs(fakeCrypto, header, 'secret-pass');
    expect(ok, key);
    final bad = await unlockLibraryYxs(fakeCrypto, header, 'wrong-pass');
    expect(bad, isNull);
  });

  test('sealMetaYxs / openMetaYxs 和 buildSegmentYxs / openMailboxFileYxs 往返',
      () async {
    final key = Uint8List.fromList(List.generate(32, (i) => 255 - i));
    final metaBlob = await sealMetaYxs(
      fakeCrypto,
      key: key,
      libraryId: 'lib-1',
      author: 'dev-a',
      fileName: 'catalog.yxs',
      kind: 'catalog',
      appVersion: '0.3.0',
      nowMs: 1234,
      body: {'version': 1, 'tracks': []},
    );
    final meta = await openMetaYxs(
      fakeCrypto,
      key: key,
      libraryId: 'lib-1',
      author: 'dev-a',
      fileName: 'catalog.yxs',
      expectedKind: 'catalog',
      blob: metaBlob,
    );
    expect(meta['version'], 1);

    final seg = await buildSegmentYxs(
      fakeCrypto,
      key: key,
      libraryId: 'lib-1',
      author: 'web-1',
      appVersion: '0.3.0',
      nowMs: 2000,
      from: 1,
      to: 2,
      changes: [
        {'seq': 1, 'entity': 'playlists', 'entityId': 'p1', 'op': 'upsert'},
        {'seq': 2, 'entity': 'favorites', 'entityId': 't1', 'op': 'upsert'},
      ],
    );
    expect(seg.name, 'seg-000000000001-000000000002.yxs');
    final decoded = await openMailboxFileYxs(
      fakeCrypto,
      key: key,
      libraryId: 'lib-1',
      author: 'web-1',
      fileName: seg.name,
      blob: seg.data,
    );
    expect(decoded.isSnapshot, isFalse);
    expect(decoded.from, 1);
    expect(decoded.to, 2);
    expect(decoded.changes, hasLength(2));
  });
}
