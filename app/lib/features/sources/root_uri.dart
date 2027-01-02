// design.md §19.3：远程路径分段后编码。账号密码、参数和片段不进根 URI。
import 'package:yinxia/l10n/yx_l10n.dart';

List<String> remoteSegments(String path) {
  if (path.isEmpty) return const [];
  final segments = path.split('/');
  if (segments.any((part) =>
      part.isEmpty ||
      part == '.' ||
      part == '..' ||
      part.contains(RegExp(r'[\\/:\x00-\x1f]')))) {
    throw FormatException(yxTr('远程路径格式无效'));
  }
  return segments;
}

Uri webDavBase(String address) {
  final input = Uri.parse(address.trim());
  if (!(input.scheme == 'https' || input.scheme == 'http') ||
      input.host.isEmpty ||
      input.userInfo.isNotEmpty ||
      input.hasQuery ||
      input.hasFragment) {
    throw FormatException(yxTr('请输入不含用户名、密码或查询参数的 WebDAV 地址'));
  }
  final segments = input.pathSegments.toList();
  if (segments.isNotEmpty && segments.last.isEmpty) segments.removeLast();
  remoteSegments(segments.join('/'));
  if (segments.any((segment) => segment.contains('/'))) {
    throw FormatException(yxTr('WebDAV 地址包含带斜杠的路径段'));
  }
  return input.replace(pathSegments: [...segments, '']);
}

Uri webDavUrl(Uri base, String path, {bool directory = false}) {
  final segments = [
    ...base.pathSegments.where((segment) => segment.isNotEmpty),
    ...remoteSegments(path),
  ];
  return base.replace(pathSegments: [
    ...segments,
    if (directory || segments.isEmpty) '',
  ]);
}

String webDavRootUri(Uri base, String path) =>
    'webdav+${webDavUrl(base, path)}';

/// 百度网盘根：`baidu://<uk>/<应用目录下的相对路径>`（design.md §19.5.3）。
/// 账号根就是应用目录 `/apps/<应用名>`，所以 [path] 是相对它的；为空时没有
/// 尾斜杠。核心按同样的规则校验（handlers_sources.cpp 的 baiduRoot）。
String baiduRootUri(String uk, String path) => path.isEmpty
    ? Uri(scheme: 'baidu', host: uk).toString()
    : Uri(scheme: 'baidu', host: uk, pathSegments: remoteSegments(path))
        .toString();

/// 群晖 QuickConnect 根：`synology://<qcId>/<共享目录相对路径>`（只读音乐源）。
/// [path] 不带前导斜杠（如 `music/Rock`），和核心 `handlers_sources.cpp` 里的校验规则一致。
String synologyRootUri(String qcId, String path) => path.isEmpty
    ? 'synology://$qcId/'
    : Uri(scheme: 'synology', host: qcId, pathSegments: remoteSegments(path))
        .toString();

/// iOS 专属 iCloud Drive 根：`icloud://<bookmarkId>/<相对路径>`（方案 A2）。
String icloudRootUri(String bookmarkId, String path) => path.isEmpty
    ? 'icloud://$bookmarkId/'
    : Uri(
            scheme: 'icloud',
            host: bookmarkId,
            pathSegments: remoteSegments(path))
        .toString();
