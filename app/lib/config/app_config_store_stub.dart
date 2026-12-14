// 配置的网页那一支——还没有（design.md §23.4：一份放在浏览器存储里的配置，
// §23.8 第 6 步）。先占着名字，让开关文件两边一致、共用的代码在网页上编得过。
import 'app_config.dart';

Future<AppConfig> loadAppConfig(String dataDir) async =>
    throw UnsupportedError('网页上的配置还没有接（design.md §23.8 第 6 步）');
