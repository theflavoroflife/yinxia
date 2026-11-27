// design.md §15 的套路：一个 *Repository 包一组 FFI 方法 + 订阅相关事件。
// PlaylistRepository / DownloadRepository / TranscodeRepository 照此结构建。
import '../../../core/ffi/core_client.dart';

class LibraryRepository {
  LibraryRepository(this._core);
  final CoreClient _core;

  Future<Map<String, dynamic>> queryTracks({
    int offset = 0,
    int limit = 200,
  }) async {
    return _core.call('library.tracks.query', {
      'offset': offset,
      'limit': limit,
    });
    // TODO（M2）：换成 freezed/json_serializable 生成的 TrackPage.fromJson，
    // 对应 design.md §15 的完整示例。
  }

  Stream<Map<String, dynamic>> get scanProgress =>
      _core.events.where((e) => e.type == 'scan.progress').map((e) => e.payload);
}
