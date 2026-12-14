// 定时同步（design.md §6.7 补遗）的开关。电脑 / 手机上是 sync/providers.dart 里那
// 一个（按 sync.mode 选引擎，开着就起计时器）；网页上没有调度器——同步由电脑上的
// 音匣自己做。壳只是「读一次让它活到退出」，不关心它是什么。
export 'sync_scheduler_provider_stub.dart'
    if (dart.library.io) 'sync_scheduler_provider_io.dart';
