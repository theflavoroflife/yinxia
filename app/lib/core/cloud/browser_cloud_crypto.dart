// design.md §24.3：浏览器原生 Web Crypto API（window.crypto.subtle）实现的 CloudCrypto。
// PBKDF2-HMAC-SHA256 + AES-256-GCM，与 C++ 核心（core/src/sync/crypto.cpp）字节级互通。
// 只有 web_main.dart 导入它（依赖 package:web）。
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' hide WebTransport;
import 'package:yinxia/l10n/yx_l10n.dart';

import 'yxs_codec.dart';

class BrowserCloudCrypto implements CloudCrypto {
  const BrowserCloudCrypto();

  SubtleCrypto get _subtle => window.crypto.subtle;

  @override
  Future<Uint8List> pbkdf2Sha256(
    String passphrase,
    Uint8List salt,
    int iterations,
  ) async {
    final passBytes = Uint8List.fromList(utf8.encode(passphrase));
    final baseKey = await _subtle
        .importKey(
          'raw',
          passBytes.toJS,
          'PBKDF2'.toJS,
          false,
          ['deriveBits'.toJS].toJS,
        )
        .toDart;
    final params = JSObject()
      ..['name'] = 'PBKDF2'.toJS
      ..['hash'] = 'SHA-256'.toJS
      ..['salt'] = salt.toJS
      ..['iterations'] = iterations.toJS;
    final bits = await _subtle.deriveBits(params, baseKey, 256).toDart;
    return bits.toDart.asUint8List();
  }

  @override
  Future<Uint8List> aesGcmEncrypt({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
    required Uint8List plaintext,
  }) async {
    final cryptoKey = await _importAesKey(key, 'encrypt');
    final params = _gcmParams(nonce, aad);
    final result =
        await _subtle.encrypt(params, cryptoKey, plaintext.toJS).toDart;
    return (result as JSArrayBuffer).toDart.asUint8List();
  }

  @override
  Future<Uint8List> aesGcmDecrypt({
    required Uint8List key,
    required Uint8List nonce,
    required Uint8List aad,
    required Uint8List ciphertextWithTag,
  }) async {
    final cryptoKey = await _importAesKey(key, 'decrypt');
    final params = _gcmParams(nonce, aad);
    try {
      final result = await _subtle
          .decrypt(params, cryptoKey, ciphertextWithTag.toJS)
          .toDart;
      return (result as JSArrayBuffer).toDart.asUint8List();
    } on Object {
      throw YxsCryptoException(
          YxsCryptoReason.tampered, yxTr('AES-GCM 认证失败或密钥不匹配'));
    }
  }

  @override
  Uint8List randomBytes(int length) {
    // dart2wasm 里 Uint8List.toJS 会拷一份 JS Uint8Array，必须把填完随机数的
    // jsBuf 再 .toDart 拿回来，不能返回原来的全零数组。
    final jsBuf = Uint8List(length).toJS;
    window.crypto.getRandomValues(jsBuf);
    return jsBuf.toDart;
  }

  Future<CryptoKey> _importAesKey(Uint8List key, String usage) async {
    final algo = JSObject()..['name'] = 'AES-GCM'.toJS;
    return _subtle
        .importKey('raw', key.toJS, algo, false, [usage.toJS].toJS)
        .toDart;
  }

  JSObject _gcmParams(Uint8List nonce, Uint8List aad) => JSObject()
    ..['name'] = 'AES-GCM'.toJS
    ..['iv'] = nonce.toJS
    ..['additionalData'] = aad.toJS
    ..['tagLength'] = 128.toJS;
}
