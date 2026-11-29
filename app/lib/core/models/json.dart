// 几个把 `jsonDecode` 出来的 `Object?` 收成确定类型的小函数。
//
// 为什么不直接 `as int`：核心返回的 Track 有十来个可空字段（trackNo、year、
// bitrate……，见 handlers_library.cpp 的 trackToJson），而且它们是**按 null 下发**
// 而不是省略键的。一路写 `json['trackNo'] == null ? null : json['trackNo'] as int`
// 会让每个 fromJson 都变成噪音。
//
// 另外这里对类型不符一律走兜底值而不是抛：一个字段的类型对不上不该让整页
// 曲目加载失败。真正该拦的版本不一致问题由 CoreClient 的 ABI 检查负责。
library;

int asInt(Object? v, [int fallback = 0]) {
  if (v is int) return v;
  if (v is double) return v.toInt(); // JSON 里 1.0 和 1 没区别，解码出来可能是 double
  return fallback;
}

int? asIntOrNull(Object? v) {
  if (v is int) return v;
  if (v is double) return v.toInt();
  return null;
}

String asString(Object? v, [String fallback = '']) => v is String ? v : fallback;

String? asStringOrNull(Object? v) => v is String ? v : null;

bool asBool(Object? v, [bool fallback = false]) => v is bool ? v : fallback;

/// 把 `{"items": [...]}` 里的列表逐项映射成 T。非列表（含 null）按空列表处理。
List<T> asList<T>(Object? v, T Function(Map<String, dynamic>) fromJson) {
  if (v is! List) return const [];
  return [
    for (final e in v)
      if (e is Map<String, dynamic>) fromJson(e),
  ];
}
