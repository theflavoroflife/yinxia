// design.md §19.3：数据库里的非机密账号描述。
class StorageAccount {
  const StorageAccount({
    required this.id,
    required this.kind,
    required this.displayName,
    required this.identity,
    required this.config,
    required this.useForSync,
  });
  factory StorageAccount.fromJson(Map<String, dynamic> json) => StorageAccount(
        id: json['id'] as String,
        kind: json['kind'] as String,
        displayName: json['displayName'] as String,
        identity: json['identity'] as String,
        config: Map.unmodifiable(json['config'] as Map<String, dynamic>),
        useForSync: json['useForSync'] as bool,
      );
  final String id;
  final String kind;
  final String displayName;
  final String identity;
  final Map<String, dynamic> config;
  final bool useForSync;

  /// 这个账号的连接走不走代理（design.md §19.2 #23，FR-7.7）。升级前存的账号没有
  /// 这个键：Google Drive 按走算（国内基本要代理），其余按不走算——和核心补上的
  /// 缺省值一致。
  bool get useProxy {
    final v = config['useProxy'];
    return v is bool ? v : kind == 'gdrive';
  }
}
