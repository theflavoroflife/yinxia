// design.md §4.4 的调用信封：`{"ok":true,"data":{...}}` /
// `{"ok":false,"error":{"code","message"}}`。
//
// 单独拆出来是为了可测：拆信封是纯字符串处理，不该为了验证它去加载 dll、
// 开数据库。core_client.dart 里只剩"调 native + 把结果交给这里"。
import 'dart:convert';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../core_client.dart' show CoreErrorCodes, CoreException;

/// 把 yx_call 返回的 JSON 拆成 `data`，失败时抛 [CoreException]。
Map<String, dynamic> unwrapEnvelope(String raw) {
  final Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException catch (e) {
    throw CoreException(
        CoreErrorCodes.internal, yxTr('核心返回的不是合法 JSON：{error}', {'error': e}));
  }
  if (decoded is! Map<String, dynamic>) {
    throw CoreException(
        CoreErrorCodes.internal, yxTr('核心返回的信封不是对象：{raw}', {'raw': raw}));
  }

  if (decoded['ok'] == true) {
    final data = decoded['data'];
    // data 允许缺失/为 null：§4.2 里有几个方法本来就没什么可返回的。
    // 统一补成空 map，调用方因此不必判空。
    return data is Map<String, dynamic> ? data : <String, dynamic>{};
  }

  final error = decoded['error'];
  if (error is! Map<String, dynamic>) {
    // ok 不为 true 又没有 error——核心不会这么返回，真遇到就是版本对不上。
    throw CoreException(
        CoreErrorCodes.internal, yxTr('核心返回了无法识别的信封：{raw}', {'raw': raw}));
  }
  final code = error['code'];
  final message = error['message'];
  throw CoreException(
    code is String ? code : CoreErrorCodes.internal,
    message is String ? message : '',
  );
}
