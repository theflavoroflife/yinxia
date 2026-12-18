// 远程音乐源定时自动扫描的开关文件（design.md §23.4）。
// 原生端按配置在后台定期增量扫描远程文件夹；网页端由电脑服务托管或浏览器侧触发，
// 这里返回 null 占位。
export 'remote_scan_scheduler_provider_stub.dart'
    if (dart.library.io) 'remote_scan_scheduler_provider_io.dart';
