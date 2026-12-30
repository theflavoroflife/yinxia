#include "dispatch.h"

#include <functional>
#include <mutex>
#include <stdexcept>
#include <unordered_map>

#include "handlers_backup.h"
#include "handlers_cache.h"
#include "handlers_download.h"
#include "handlers_library.h"
#include "handlers_mailbox.h"
#include "handlers_playback.h"
#include "handlers_playlist.h"
#include "handlers_relay.h"
#include "handlers_sync.h"
#include "handlers_sources.h"
#include "scan/remote_scan.h"
#include "handlers_transcode.h"
#include "yx/ffi.h"

namespace yinxia::core::ffi {

namespace {

// M1 验收标准（design.md §13.3）：app.info 返回正确信息。
// 后续每新增一个方法，按 design.md §4.2 的方法表（library.*、playlist.*、
// favorite.*、history.*、playstate.*、download.*、transcode.*、sync.*）
// 逐条加进 methodTable()，具体实现落在对应子模块（§14.2–§14.9），
// dispatch.cpp 本身只做"名字 -> handler"的转发，不写业务逻辑。
Json handleAppInfo(CoreContext& ctx, const Json& /*args*/) {
  return Json{
      {"name", "yinxia"},
      {"abiVersion", YX_ABI_VERSION},
      {"dataDir", ctx.paths.dataDir},
      {"dbPath", ctx.paths.dbPath},
  };
}

using Handler = std::function<Json(CoreContext&, const Json&)>;

const std::unordered_map<std::string, Handler>& methodTable() {
  static const std::unordered_map<std::string, Handler> table = {
      {"app.info", handleAppInfo},
      {"account.list", handleAccounts},
      {"account.upsert", handleAccountUpsert},
      {"account.remove", handleAccountRemove},
      {"library.updateRoot", handleRootUpdate},
      {"library.addRoot", handleAddRoot},
      {"library.removeRoot", handleRemoveRoot},
      {"library.rebasePaths", handleRootRebasePaths},
      {"library.roots", handleRoots},
      {"library.stats", handleStats},
      {"library.tracks.get", handleTracksGet},
      {"library.tracks.getMany", handleTracksGetMany},
      {"library.tracks.alternates", handleTracksAlternates},
      {"cache.put", handleCachePut},
      {"cache.touch", handleCacheTouch},
      {"cache.remove", handleCacheRemove},
      {"cache.list", handleCacheList},
      {"cache.stats", handleCacheStats},
      {"cache.pin", handleCachePin},
      {"cache.clearUnpinned", handleCacheClearUnpinned},
      {"cache.trim", handleCacheTrim},
      {"library.tracks.updateTags", handleTracksUpdateTags},
      {"library.tracks.query", handleTracksQuery},
      {"library.albums.query", handleAlbumsQuery},
      {"library.artists.query", handleArtistsQuery},
      {"library.folders.query", handleFoldersQuery},
      {"library.scan.start", handleScanStart},
      {"library.scan.extensions", [](CoreContext&, const Json&) {
        return Json{{"extensions", scan::audioExtensions()}};
      }},
      {"library.scan.remote.begin", [](CoreContext& c, const Json& a) { return c.remoteScan().begin(a); }},
      {"library.scan.remote.diff", [](CoreContext& c, const Json& a) { return c.remoteScan().diff(a); }},
      {"library.scan.remote.parse", [](CoreContext& c, const Json& a) { return c.remoteScan().parse(a); }},
      {"library.scan.remote.folderCover", [](CoreContext& c, const Json& a) { return c.remoteScan().folderCover(a); }},
      {"library.scan.remote.finish", [](CoreContext& c, const Json& a) { return c.remoteScan().finish(a); }},
      {"library.remote.importCatalog", handleRemoteImportCatalog},
      {"library.scan.cancel", handleScanCancel},
      {"library.scan.status", handleScanStatus},
      {"cover.get", handleCoverGet},
      {"lyrics.get", handleLyricsGet},
      {"lyrics.parse", handleLyricsParse},
      {"playlist.list", handlePlaylistList},
      {"playlist.create", handlePlaylistCreate},
      {"playlist.rename", handlePlaylistRename},
      {"playlist.delete", handlePlaylistDelete},
      {"playlist.setLocalOnly", handlePlaylistSetLocalOnly},
      {"playlist.items", handlePlaylistItems},
      {"playlist.addItems", handlePlaylistAddItems},
      {"playlist.removeItems", handlePlaylistRemoveItems},
      {"playlist.moveItem", handlePlaylistMoveItem},
      {"favorite.set", handleFavoriteSet},
      {"favorite.list", handleFavoriteList},
      {"history.record", handleHistoryRecord},
      {"history.list", handleHistoryList},
      {"history.clear", handleHistoryClear},
      {"playstate.get", handlePlayStateGet},
      {"playstate.set", handlePlayStateSet},
      // design.md §21.3：跨设备播放接力（随设备卡片走，不进 change_log）。
      {"nowplaying.set", handleNowPlayingSet},
      {"nowplaying.own", handleNowPlayingOwn},
      {"nowplaying.merge", handleNowPlayingMerge},
      {"nowplaying.list", handleNowPlayingList},
      {"nowplaying.resolve", handleNowPlayingResolve},
      {"download.enqueue", handleDownloadEnqueue},
      {"download.pause", handleDownloadPause},
      {"download.resume", handleDownloadResume},
      {"download.cancel", handleDownloadCancel},
      {"download.remove", handleDownloadRemove},
      {"download.removeAlbum", handleDownloadRemoveAlbum},
      {"download.list", handleDownloadList},
      {"download.configure", handleDownloadConfigure},
      {"transcode.start", handleTranscodeStart},
      {"transcode.cancel", handleTranscodeCancel},
      {"transcode.list", handleTranscodeList},
      {"sync.changes", handleSyncChanges},
      {"sync.apply", handleSyncApply},
      {"sync.markPushed", handleSyncMarkPushed},
      {"sync.status", handleSyncStatus},
      {"sync.retryPending", handleSyncRetryPending},
      {"sync.reset", handleSyncReset},
      // design.md §19.12：投递箱同步（阶段 4）。
      {"sync.library.create", handleSyncLibraryCreate},
      {"sync.library.unlock", handleSyncLibraryUnlock},
      {"sync.key.set", handleSyncKeySet},
      {"sync.key.clear", handleSyncKeyClear},
      {"sync.mailbox.build", handleSyncMailboxBuild},
      {"sync.mailbox.snapshot", handleSyncMailboxSnapshot},
      {"sync.mailbox.ingest", handleSyncMailboxIngest},
      {"sync.mailbox.sealMeta", handleSyncMailboxSealMeta},
      {"sync.mailbox.openMeta", handleSyncMailboxOpenMeta},
      {"sync.pubCursor", handleSyncPubCursor},
      {"sync.pubCursor.set", handleSyncPubCursorSet},
      {"sync.pubCursor.clear", handleSyncPubCursorClear},
      {"sync.peers.list", handleSyncPeersList},
      {"sync.peers.touch", handleSyncPeersTouch},
      {"sync.peers.hide", handleSyncPeersHide},
      {"sync.peers.remove", handleSyncPeersRemove},
      {"sync.rotateDeviceId", handleSyncRotateDeviceId},
      {"backup.export", handleBackupExport},
      {"backup.import", handleBackupImport},
  };
  return table;
}

} // namespace

Json dispatch(CoreContext& ctx, std::string_view method, const Json& args) {
  const auto& table = methodTable();
  auto it = table.find(std::string(method));
  if (it == table.end()) {
    // 前缀 "method_not_found:" 供 ffi_api.cpp 的 extractErrorCode 解析成
    // error.code；真正的错误码枚举随各模块落地在本文件和 design.md §4.4
    // 的错误码表之间保持同步。
    throw std::runtime_error("method_not_found: " + std::string(method));
  }
  // §4.5：写事务串行。db-writer/db-reader 线程池落地前，这里先用 context 上的
  // 一把锁把所有 handler 串起来——yx_call 可能被多个 isolate 并发调到，而
  // CoreContext 目前只有一条 sqlite 连接，sqlite3_stmt 不能跨线程同时用。
  // 锁粒度粗（连 app.info 这种不碰库的也要排队），但每次调用都是微秒级，
  // 等连接池落地后再按读/写分开。
  std::lock_guard<std::mutex> lock(ctx.dbMutex());
  return it->second(ctx, args);
}

} // namespace yinxia::core::ffi
