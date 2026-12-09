// 投递箱密钥在本机的落点（design.md §19.10.3）。
//
// 口令派生出来的密钥只在两处：系统安全存储（Windows 凭证管理器 / Android
// Keystore，借 CredentialStore 那条通道）和核心的内存。每次启动由引擎取出来
// 交给核心（`sync.key.set`）；App 自己的配置文件里不放它。明文的 library.json
// 也随手册存一份——往新的同步位置铺库时要它（§19.10.3「新增同步位置」）。
import 'dart:convert';

import '../../sources/credential_store.dart';

class StoredMailboxKey {
  const StoredMailboxKey({
    required this.libraryId,
    required this.key,
    required this.libraryJson,
  });

  final String libraryId;

  /// 32 字节密钥的 base64，原样交给 `sync.key.set`。
  final String key;

  /// 同步库描述（明文），写到每个同步位置的 `v1/library.json`。
  final String libraryJson;
}

abstract class MailboxKeyStore {
  /// 没创建 / 加入过同步库时为 null。
  Future<StoredMailboxKey?> read();
  Future<void> write(StoredMailboxKey value);
  Future<void> clear();
}

/// 凭证存储里的一条：username = libraryId，password = JSON `{key, libraryJson}`。
class CredentialMailboxKeyStore implements MailboxKeyStore {
  CredentialMailboxKeyStore(this._credentials);

  /// 这条凭证的 id。原生端（Windows 的凭证管理器、Android 的 Keystore、iOS 的钥匙串）
  /// 只认 **36 位十六进制加连字符**的 id——账号 id 是 UUID，正好是这个形状；这条是
  /// 固定的全 0 开头，和随机生成的账号 id 不会撞。改它之前对一遍三端的校验
  /// （`flutter_window.cpp`、`CredentialBridge.kt`、`CredentialStore.swift`）和
  /// `mailbox_key_store_test.dart`：2026-12-09 之前这里是 `'sync-mailbox-key'`，原生端
  /// 一律回 `invalid_arg`，创建 / 加入同步库在「存密钥」这一步就失败了。
  static const id = '00000000-0000-4000-8000-000000000001';

  final CredentialStore _credentials;

  @override
  Future<StoredMailboxKey?> read() async {
    final saved = await _credentials.read(id);
    if (saved == null || saved.username.isEmpty || saved.password.isEmpty) {
      return null;
    }
    // 早期只存了密钥本身（没有 JSON 外壳）：当作没有 library.json。
    if (!saved.password.startsWith('{')) {
      return StoredMailboxKey(
          libraryId: saved.username, key: saved.password, libraryJson: '');
    }
    try {
      final obj = jsonDecode(saved.password) as Map<String, dynamic>;
      final key = obj['key'] as String? ?? '';
      if (key.isEmpty) return null;
      return StoredMailboxKey(
        libraryId: saved.username,
        key: key,
        libraryJson: obj['libraryJson'] as String? ?? '',
      );
    } on FormatException {
      return null;
    }
  }

  @override
  Future<void> write(StoredMailboxKey value) => _credentials.write(
        id,
        (
          username: value.libraryId,
          password:
              jsonEncode({'key': value.key, 'libraryJson': value.libraryJson}),
        ),
      );

  @override
  Future<void> clear() => _credentials.delete(id);
}
