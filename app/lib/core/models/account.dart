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
}
