// design.md §23.3「会话」：配过对的浏览器记在 `<数据目录>/web-clients.json` 里。
//
// 每一条是一个随机的 32 字节令牌（浏览器放在 HttpOnly 的 cookie 里）加名字、
// 配对时间、最近一次使用时间。设置卡上列出它们、可以逐个吊销（design.md
// §23.6）。文件用「临时文件 + 改名」落盘（core/atomic_file.dart）。
//
// 这一层只管这张表，不碰 HTTP；纯 Dart + dart:io。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/atomic_file.dart';

/// 一个配过对的浏览器。
class WebClient {
  WebClient({
    required this.token,
    required this.name,
    required this.pairedAt,
    DateTime? lastSeenAt,
  }) : lastSeenAt = lastSeenAt ?? pairedAt;

  factory WebClient.fromJson(Map<String, dynamic> json) => WebClient(
        token: json['token'] as String,
        name: json['name'] as String,
        pairedAt: DateTime.fromMillisecondsSinceEpoch(json['pairedAt'] as int),
        lastSeenAt: json['lastSeenAt'] is int
            ? DateTime.fromMillisecondsSinceEpoch(json['lastSeenAt'] as int)
            : null,
      );

  final String token;

  /// 浏览器自己报的名字（「客厅的平板」一类），只用来给用户看。
  final String name;
  final DateTime pairedAt;

  /// 最近一次带着这个令牌来的时候。隔一会儿才落一次盘（见 [WebClientStore.touch]），
  /// 所以文件里的可能比内存里的旧一点。
  DateTime lastSeenAt;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'token': token,
        'name': name,
        'pairedAt': pairedAt.millisecondsSinceEpoch,
        'lastSeenAt': lastSeenAt.millisecondsSinceEpoch,
      };
}

/// `web-clients.json` 的读写。所有方法串行（内部有一把队列锁），可以放心在
/// HTTP 处理函数里并发调。
class WebClientStore {
  WebClientStore({
    required this.filePath,
    DateTime Function()? now,
    void Function()? onChanged,
  })  : _now = now ?? DateTime.now,
        _onChanged = onChanged;

  /// 文件位置（`<数据目录>/web-clients.json`）。
  final String filePath;
  final DateTime Function() _now;

  /// 名单变了（配对成功一个、解除一个）之后调一声，设置卡拿它刷新列表。
  final void Function()? _onChanged;

  final List<WebClient> _clients = <WebClient>[];
  Future<void> _lock = Future.value();

  /// 读文件。文件不存在、内容坏了都当成「还没有配过对的浏览器」——这张表丢了
  /// 的后果只是要重新配对，不值得为此让服务起不来。
  Future<void> load() => _serialized(() async {
        _clients.clear();
        final file = File(filePath);
        if (!await file.exists()) return;
        try {
          final decoded = jsonDecode(await file.readAsString());
          final items =
              decoded is Map<String, dynamic> ? decoded['clients'] : null;
          if (items is List) {
            for (final item in items) {
              if (item is Map<String, dynamic> && item['token'] is String) {
                _clients.add(WebClient.fromJson(item));
              }
            }
          }
        } on Object {
          _clients.clear();
        }
      });

  /// 配对成功：登记一个新的浏览器，返回它的记录（令牌在这里生成）。
  Future<WebClient> add({required String name}) => _serialized(() async {
        final client = WebClient(
          token: newSessionToken(),
          name: name.trim().isEmpty ? yxTr('浏览器') : name.trim(),
          pairedAt: _now(),
        );
        _clients.add(client);
        await _save();
        _onChanged?.call();
        return client;
      });

  /// 按令牌找一个配过对的浏览器；没有就 null（调用方回 401）。
  WebClient? find(String token) {
    for (final client in _clients) {
      if (client.token == token) return client;
    }
    return null;
  }

  /// 记下「这个浏览器刚刚来过」。一分钟之内重复来的不落盘。
  Future<void> touch(WebClient client) {
    final now = _now();
    client.lastSeenAt = now;
    if (now.difference(_lastSavedAt) < const Duration(minutes: 1)) {
      return Future.value();
    }
    return _save();
  }

  /// 现有的全部记录（按配对时间），给设置卡列出来用。
  List<WebClient> get clients => List.unmodifiable(_clients);

  /// 吊销一个浏览器（它的 cookie 从此不算数）。
  Future<void> revoke(String token) => _serialized(() async {
        _clients.removeWhere((c) => c.token == token);
        await _save();
        _onChanged?.call();
      });

  DateTime _lastSavedAt = DateTime.fromMillisecondsSinceEpoch(0);

  Future<void> _save() async {
    final file = File(filePath);
    await file.parent.create(recursive: true);
    final tmp = File('$filePath.tmp');
    await tmp.writeAsString(
        jsonEncode(<String, dynamic>{
          'clients': [for (final c in _clients) c.toJson()],
        }),
        flush: true);
    await renameOver(tmp, file);
    _lastSavedAt = _now();
  }

  Future<T> _serialized<T>(FutureOr<T> Function() body) {
    final previous = _lock;
    final completer = Completer<T>();
    _lock = previous.then((_) async {
      try {
        completer.complete(await body());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }
}

/// 一个新令牌：32 个随机字节，写成 64 位十六进制。
String newSessionToken() =>
    List.generate(32, (_) => Random.secure().nextInt(256))
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
