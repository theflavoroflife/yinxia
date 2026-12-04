// history.* / playstate.* 的 Repository（§4.2 M3）。
//
// 这两组落在 play_history / play_state 两张**不参与同步**的本机表上
// （理由见 core/src/db/repo_history.h），所以这里没有 rev，也没有冲突处理。
import '../../../core/ffi/core_client.dart';
import '../../../core/ffi/core_methods.dart';
import '../../../core/models/json.dart';
import '../../../core/models/playlist.dart';

class PlaybackRepository {
  PlaybackRepository(this._core, {this.onLocalChange});
  final CoreClient _core;

  /// 记了一次播放之后调（同步触发用，design.md §19.2 #12）。进度不调——它每
  /// 几秒就写一次，跟着下一轮定时同步走就行。
  final void Function()? onLocalChange;

  /// 记一次播放，返回这条记录的 id。[playedAt] 省略就是现在——只有离线补记
  /// 才需要显式传。曲目不存在时抛 `CoreException(not_found)`。
  ///
  /// 返回的是 int 而不是 String：play_history 用的是自增 rowid，
  /// 理由见 [HistoryEntry] 的注释。
  Future<int> recordPlay(
    String trackId, {
    int? playedAt,
    int positionMs = 0,
  }) async {
    final data = await _core.call(CoreMethods.historyRecord, {
      'trackId': trackId,
      if (playedAt != null) 'playedAt': playedAt,
      'positionMs': positionMs,
    });
    onLocalChange?.call();
    return asInt(data['id']);
  }

  /// 播放历史，新的在前。
  Future<List<HistoryEntry>> history({int offset = 0, int limit = 200}) async {
    final data = await _core.call(CoreMethods.historyList, {
      'offset': offset,
      'limit': limit,
    });
    return [
      for (final e in (data['items'] as List? ?? const []))
        if (e is Map<String, dynamic>) HistoryEntry.fromJson(e),
    ];
  }

  /// 清历史，返回删掉的条数。[before] 给了就只删这个时间点之前的。
  Future<int> clearHistory({int? before}) async {
    final data = await _core.call(CoreMethods.historyClear, {
      if (before != null) 'before': before,
    });
    return asInt(data['removed']);
  }

  // —— 断点续播 ——

  Future<PlayState> playState(String trackId) async {
    final data =
        await _core.call(CoreMethods.playstateGet, {'trackId': trackId});
    return PlayState.fromJson(data);
  }

  /// 记下播放位置。调用频率该由上层控制——每秒写一次数据库是浪费，
  /// 通常在暂停/切歌/退出时写就够了。
  Future<void> setPlayState(String trackId, int positionMs) async {
    await _core.call(CoreMethods.playstateSet, {
      'trackId': trackId,
      'positionMs': positionMs,
    });
  }
}
