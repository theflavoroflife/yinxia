// 投递箱密钥在系统凭证里存成什么样（design.md §19.10.3）。
//
// CredentialMailboxKeyStore 走原生通道 yinxia/credentials，三个原生端都只认 36 位
// 十六进制加连字符的 id。2026-12-09 之前这条凭证的 id 是 'sync-mailbox-key'，原生端
// 回 invalid_arg，创建 / 加入同步库在「存密钥」这一步就失败了——用例都用
// MemoryCredentialStore，所以一直没暴露。这里的第一条把 id 的形状钉住。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/sources/credential_store.dart';
import 'package:yinxia/features/sync/data/mailbox_key_store.dart';

void main() {
  // 和三端的校验是同一条规则：flutter_window.cpp、CredentialBridge.kt 的 idPattern、
  // CredentialStore.swift 的 CredentialChannel.acceptsId。
  final nativeIdPattern = RegExp(r'^[a-fA-F0-9-]{36}$');

  test('凭证 id 是三个原生端都认的形状（36 位十六进制加连字符）', () {
    expect(CredentialMailboxKeyStore.id, matches(nativeIdPattern));
    expect(CredentialMailboxKeyStore.id, isNot('sync-mailbox-key'));
  });

  test('存取：username 是 libraryId，password 是 JSON {key, libraryJson}', () async {
    final store = CredentialMailboxKeyStore(MemoryCredentialStore());
    expect(await store.read(), isNull);

    await store.write(const StoredMailboxKey(
      libraryId: 'lib-1',
      key: 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=',
      libraryJson: '{"v":1}',
    ));
    final saved = (await store.read())!;
    expect(saved.libraryId, 'lib-1');
    expect(saved.key, 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=');
    expect(saved.libraryJson, '{"v":1}');

    await store.clear();
    expect(await store.read(), isNull);
  });

  test('早期只存了裸密钥的也认（当作没有 library.json）', () async {
    final memory = MemoryCredentialStore();
    await memory.write(CredentialMailboxKeyStore.id,
        (username: 'lib-1', password: 'AAECAwQ=='));
    final saved = (await CredentialMailboxKeyStore(memory).read())!;
    expect(saved.libraryId, 'lib-1');
    expect(saved.key, 'AAECAwQ==');
    expect(saved.libraryJson, '');
  });
}
