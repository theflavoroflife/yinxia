// 「本机资料变了」的同步触发器（design.md §19.2 #12）的开关。电脑 / 手机上是
// sync/providers.dart 里那一个（调度器建出来时把 tick 接上去）；网页上是一个没人
// 接的 SyncTrigger——同步在电脑上做，浏览器这边 bump / kick 空转。Repository、
// 播放记录、接力、壳都经这里拿，不直接 import sync/providers.dart（那个文件在
// 网页上编不了）。
export 'sync_trigger_provider_stub.dart'
    if (dart.library.io) 'sync_trigger_provider_io.dart';
