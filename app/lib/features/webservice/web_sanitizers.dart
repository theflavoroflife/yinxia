// design.md §23.2「服务对三个方法的返回值动手脚」：让网页那一端（WebCoreClient
// 和各个仓库）不用知道自己是网页。
//
//   app.info       只留 name，补上 App 的版本号（核心的 app.info 里是数据目录和
//                  库文件路径——那是电脑上的事，不给浏览器看）；
//   library.roots  去掉每个目录的 path（LibraryRoot.fromJson 对缺失的键兜成空串，
//                  网页上用不着绝对路径）；
//   cover.get      data.path 换成 /api/cover?… 的完整地址（按请求的 Host 头拼），
//                  于是封面在网页上就是一个网址，LibraryRepository.coverPath
//                  一行不用改。
//
// 纯 Dart，不 import dart:io。
import '../../core/ffi/core_methods.dart';

/// 把核心对 [method] 的返回值 [data] 改成可以交给浏览器的样子；别的方法原样回。
/// [args] 是浏览器原来的入参（拼封面地址要用），[coverBase] 是不带查询串的
/// `/api/cover` 地址。
Map<String, dynamic> sanitizeCoreResult({
  required String method,
  required Map<String, dynamic> args,
  required Map<String, dynamic> data,
  required String appVersion,
  required Uri coverBase,
}) {
  switch (method) {
    case CoreMethods.appInfo:
      return <String, dynamic>{
        'name': data['name'] is String ? data['name'] : 'yinxia',
        'version': appVersion,
      };
    case CoreMethods.libraryRoots:
      final items = data['items'];
      if (items is! List) return data;
      return <String, dynamic>{
        ...data,
        'items': [
          for (final item in items)
            if (item is Map<String, dynamic>)
              <String, dynamic>{...item}..remove('path')
            else
              item,
        ],
      };
    case CoreMethods.coverGet:
      final path = data['path'];
      // 没有封面（null）照旧回 null：界面显示占位图。
      if (path is! String) return data;
      final query = <String, String>{};
      final trackId = args['trackId'];
      final coverId = args['coverId'];
      if (trackId is String) {
        query['trackId'] = trackId;
      } else if (coverId is String) {
        query['coverId'] = coverId;
      }
      final px = args['px'];
      if (px is int && px != 0) query['px'] = '$px';
      return <String, dynamic>{
        ...data,
        'path': coverBase.replace(queryParameters: query).toString(),
      };
    default:
      return data;
  }
}
