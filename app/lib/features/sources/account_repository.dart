// design.md §19.4：账号查库、凭证访问和每个账号的连接池。
import 'dart:convert';

import '../../core/ffi/core_client.dart';
import '../../core/ffi/core_methods.dart';
import '../../core/models/account.dart';
import 'credential_store.dart';
import 'gdrive_provider.dart';
import 'google_auth.dart';
import 'http_factory.dart';
import 'root_uri.dart';
import 'storage_provider.dart';
import 'webdav_provider.dart';

class AccountRepository {
  AccountRepository(this._core, this._credentials);
  final CoreClient _core;
  final CredentialStore _credentials;
  final _providers = <String, StorageProvider>{};

  Future<List<StorageAccount>> list() async {
    final data = await _core.call(CoreMethods.accountList);
    return [
      for (final json in data['accounts'] as List)
        StorageAccount.fromJson(json as Map<String, dynamic>)
    ];
  }

  Future<String> connect({
    required String address,
    required String name,
    required StorageCredential credential,
    required bool allowCleartext,
  }) async {
    final base = webDavBase(address);
    final identity = '$base|${credential.username}';
    final existing = (await list())
        .where((a) => a.kind == 'webdav' && a.identity == identity)
        .firstOrNull;
    final pin = existing?.config['certFingerprint'] as String? ?? '';
    var observed = pin;
    final probe = WebDavProvider(
        base: base,
        username: credential.username,
        password: credential.password,
        allowCleartext: allowCleartext,
        client: storageHttpClient(
            fingerprint: pin,
            trustFirst: base.scheme == 'https' && pin.isEmpty,
            onFingerprint: (fingerprint) => observed = fingerprint));
    try {
      await probe.ensureAuthorized();
    } finally {
      probe.close();
    }

    final data = await _core.call(CoreMethods.accountUpsert, {
      if (existing != null) 'id': existing.id,
      'kind': 'webdav',
      'identity': identity,
      'displayName': name.trim().isEmpty ? base.host : name.trim(),
      'useForSync': existing?.useForSync ?? true,
      'config': {
        'baseUrl': '$base',
        'allowCleartext': allowCleartext,
        'certFingerprint': observed
      },
    });
    final id = data['id'] as String;
    try {
      await _credentials.write(id, credential);
    } catch (_) {
      if (existing == null) {
        await _core.call(CoreMethods.accountRemove, {'id': id});
      }
      rethrow;
    }
    _providers.remove(id)?.close();
    return id;
  }

  Future<String> connectGoogle(
      GoogleClient client, Future<void> Function(Uri) openBrowser,
      {StorageAccount? reconnect}) async {
    final auth = GoogleDesktopAuth(client);
    final session =
        await auth.authorize(openBrowser, loginHint: reconnect?.identity);
    final probe = GoogleDriveProvider(
        ({required forceRefresh}) async => session.accessToken);
    final ({String email, String name}) identity;
    try {
      identity = await probe.account();
    } finally {
      probe.close();
    }
    if (reconnect != null && reconnect.identity != identity.email) {
      throw const StorageException(
          StorageErrorCode.authRequired, '请选择原来的 Google 账号');
    }
    final existing = (await list())
        .where((a) => a.kind == 'gdrive' && a.identity == identity.email)
        .firstOrNull;
    final result = await _core.call(CoreMethods.accountUpsert, {
      if (existing != null) 'id': existing.id,
      'kind': 'gdrive',
      'identity': identity.email,
      'displayName': identity.name,
      'useForSync': false,
    });
    final id = result['id'] as String;
    try {
      await _saveGoogle(id, client, session.refreshToken);
    } catch (_) {
      if (existing == null) {
        await _core.call(CoreMethods.accountRemove, {'id': id});
      }
      throw const StorageException(StorageErrorCode.authRequired,
          'Google 授权已完成，但无法将凭证保存到 Windows 凭证管理器');
    }
    _providers.remove(id)?.close();
    _providers[id] =
        _googleProvider(id, client, session.refreshToken, session: session);
    return id;
  }

  Future<void> reconnectGoogle(
      StorageAccount account, Future<void> Function(Uri) openBrowser) async {
    final credential = await _credentials.read(account.id);
    if (credential == null) {
      throw const StorageException(
          StorageErrorCode.authRequired, '请用桌面 OAuth JSON 重新连接');
    }
    await connectGoogle(_googleClient(credential), openBrowser,
        reconnect: account);
  }

  GoogleClient _googleClient(StorageCredential credential) {
    final saved = jsonDecode(credential.password) as Map<String, dynamic>;
    return (id: credential.username, secret: saved['secret'] as String);
  }

  Future<void> _saveGoogle(String id, GoogleClient client, String refresh) =>
      _credentials.write(id, (
        username: client.id,
        password: jsonEncode({'secret': client.secret, 'refresh': refresh}),
      ));

  GoogleDriveProvider _googleProvider(
      String id, GoogleClient client, String refresh,
      {GoogleSession? session}) {
    final auth = GoogleDesktopAuth(client);
    Future<GoogleSession>? pending;
    Future<GoogleSession> renew() async {
      final token = await auth.refresh(refresh);
      if (token.refreshToken != refresh) {
        await _saveGoogle(id, client, token.refreshToken);
        refresh = token.refreshToken;
      }
      return session = token;
    }

    return GoogleDriveProvider(({required forceRefresh}) async {
      if (!forceRefresh &&
          session != null &&
          session!.expires
              .isAfter(DateTime.now().add(const Duration(minutes: 1)))) {
        return session!.accessToken;
      }
      final flight = pending ??= renew();
      try {
        return (await flight).accessToken;
      } finally {
        if (identical(pending, flight)) pending = null;
      }
    });
  }

  Future<StorageProvider> providerFor(String id) async {
    if (_providers[id] case final provider?) return provider;
    final account = (await list()).where((a) => a.id == id).firstOrNull;
    final credential = account == null ? null : await _credentials.read(id);
    if (account == null || credential == null) {
      throw const StorageException(StorageErrorCode.authRequired, '音乐源需要在本机授权');
    }
    if (account.kind == 'gdrive') {
      final client = _googleClient(credential);
      final saved = jsonDecode(credential.password) as Map<String, dynamic>;
      return _providers.putIfAbsent(
          id, () => _googleProvider(id, client, saved['refresh'] as String));
    }
    if (account.kind != 'webdav') {
      throw const StorageException(StorageErrorCode.unsupported, '不支持该音乐源');
    }
    return _providers.putIfAbsent(
        id,
        () => WebDavProvider(
              base: webDavBase(account.config['baseUrl'] as String),
              username: credential.username,
              password: credential.password,
              allowCleartext: account.config['allowCleartext'] == true,
              client: storageHttpClient(
                  fingerprint:
                      account.config['certFingerprint'] as String? ?? ''),
            ));
  }

  Future<String> addFolder(StorageAccount account, String path,
      {String? locator}) async {
    if (account.kind == 'gdrive') {
      final provider = await providerFor(account.id) as GoogleDriveProvider;
      final folder = await provider.folder(locator ?? 'root');
      final id = folder.locator!;
      final result = await _core.call(CoreMethods.libraryAddRoot, {
        'kind': 'gdrive',
        'accountId': account.id,
        'path': 'gdrive://folder/$id',
        'locator': id,
        'displayName': folder.name,
      });
      return result['rootId'] as String;
    }
    final base = webDavBase(account.config['baseUrl'] as String);
    final result = await _core.call(CoreMethods.libraryAddRoot, {
      'kind': account.kind,
      'accountId': account.id,
      'path': webDavRootUri(base, path),
      'locator': path,
      'displayName': path.isEmpty ? account.displayName : path.split('/').last,
    });
    return result['rootId'] as String;
  }

  Future<void> remove(String id) async {
    await _credentials.delete(id);
    _providers.remove(id)?.close();
    await _core.call(CoreMethods.accountRemove, {'id': id});
  }

  void close() {
    for (final provider in _providers.values) {
      provider.close();
    }
    _providers.clear();
  }
}
