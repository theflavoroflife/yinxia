// 路径的小工具，纯函数，三个平台共用。
//
// 现在只有一组：design.md §20.5 的「容器搬家」。iOS 的 App 容器每次重装都换
// 目录名（/var/mobile/Containers/Data/Application/<UUID>），上次记在库里的绝对
// 路径重启后全指着旧容器。启动时拿 [iosContainerHome] 算出这次的容器在哪，
// 再用 [rebaseAbsolutePath]（核心那边是 library.rebasePaths）把路径搬过去。
//
// iOS 上分隔符是 '/'；这两个函数在 Windows 上跑用例时会遇到 '\\'，两种都认。
library;

/// `path` 是不是落在 `base` 这一层或更深处。只认**整个路径段**：/a/bc 不算在
/// /a/b 之下。`base` 结尾带不带分隔符都一样。
bool isPathUnder(String path, String base) => _relativeTo(path, base) != null;

/// 把 [path] 从 [from] 之下搬到 [to] 之下；不在 [from] 之下（或者 from == to、
/// 有空的）就原样返回。和核心 `db::rebasePaths` 里那一条 isUnder 是同一个规则，
/// 两边要一起改。
String rebaseAbsolutePath(String path, String from, String to) {
  if (from.isEmpty || to.isEmpty || from == to) return path;
  final relative = _relativeTo(path, from);
  if (relative == null) return path;
  final root = _trimSeparators(to);
  // path == from 的时候 relative 是空串，结果是 to 本身。
  return relative.isEmpty ? root : '$root/$relative';
}

/// 这次启动时 iOS 的 App 容器目录，或者 null（不是 iOS 的目录布局，别搬）。
///
/// [dataDir] 是核心的数据目录（<容器>/Library/Application Support），
/// [documentsDir] 是 Documents（<容器>/Documents，导入的歌和下载都放这儿）。
/// 容器取 documentsDir 的上一层，再要求 dataDir 确实也在它之下——两个目录
/// 来自不同的 path_provider 调用，对不上的话说明目录布局和预期不一样，这时
/// 什么都不搬比搬错强。
String? iosContainerHome(String dataDir, String documentsDir) {
  final container = _parent(documentsDir);
  if (container == null || container == '/' || container == '.') return null;
  return isPathUnder(dataDir, container) ? container : null;
}

const int _slash = 0x2F;
const int _backslash = 0x5C;

/// path 在 base 之下时返回相对 base 的那一段（正好等于 base 时是空串），
/// 否则 null。
String? _relativeTo(String path, String base) {
  final root = _trimSeparators(base);
  if (root.isEmpty) return null;
  if (path == root) return '';
  if (path.length <= root.length || !path.startsWith(root)) return null;
  final separator = path.codeUnitAt(root.length);
  if (separator != _slash && separator != _backslash) return null;
  return path.substring(root.length + 1);
}

/// 去掉结尾的分隔符（根目录 '/' 不动）。
String _trimSeparators(String path) {
  var end = path.length;
  while (end > 1 &&
      (path.codeUnitAt(end - 1) == _slash ||
          path.codeUnitAt(end - 1) == _backslash)) {
    end--;
  }
  return path.substring(0, end);
}

/// 上一层目录。已经在最上层（没有分隔符，或者只剩根）时 null。
String? _parent(String path) {
  final slash = path.lastIndexOf('/');
  final backslash = path.lastIndexOf('\\');
  final cut = slash > backslash ? slash : backslash;
  if (cut <= 0) return null;
  return _trimSeparators(path.substring(0, cut));
}
