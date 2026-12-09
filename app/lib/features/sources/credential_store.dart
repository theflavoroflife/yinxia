// design.md §19.4：系统凭证通道和测试用的内存实现。
import 'dart:convert';
import 'package:flutter/services.dart';

typedef StorageCredential = ({String username, String password});

/// [id] 必须是 36 位十六进制加连字符（账号 id 是 UUID）：三个原生端都按这个形状校验，
/// 不合的直接回 `invalid_arg`。
abstract class CredentialStore {
  Future<StorageCredential?> read(String id);
  Future<void> write(String id, StorageCredential value);
  Future<void> delete(String id);
}

class MemoryCredentialStore implements CredentialStore {
  final _values = <String, StorageCredential>{};
  @override
  Future<StorageCredential?> read(String id) async => _values[id];
  @override
  Future<void> write(String id, StorageCredential value) async {
    _values[id] = value;
  }

  @override
  Future<void> delete(String id) async {
    _values.remove(id);
  }
}

class SecureCredentialStore implements CredentialStore {
  static const _channel = MethodChannel('yinxia/credentials');
  @override
  Future<StorageCredential?> read(String id) async {
    final text = await _channel.invokeMethod<String>('read', {'id': id});
    if (text == null) return null;
    final obj = jsonDecode(text) as Map<String, dynamic>;
    return (
      username: obj['username'] as String,
      password: obj['password'] as String
    );
  }

  @override
  Future<void> write(String id, StorageCredential value) =>
      _channel.invokeMethod<void>('write', {
        'id': id,
        'value': jsonEncode({
          'username': value.username,
          'password': value.password,
        })
      });

  @override
  Future<void> delete(String id) =>
      _channel.invokeMethod<void>('delete', {'id': id});
}
