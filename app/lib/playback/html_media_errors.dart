// `<audio>` 元素的错误码（MediaError.code）怎么变成给用户看的一句话（design.md §23.4
// 「播放后端」）。
//
// 单独成一个纯文件：html_audio_backend.dart 依赖 package:web，原生端编不过，用例
// （test/playback/html_media_errors_test.dart）要能对着这里验。
//
// 浏览器只给四种码，说不出更细的原因：电脑上找不到这个文件（404 / 410）、取数据的
// 中转失败了（502）、这个格式它放不了……都归成同一个「不支持」，所以文案只能往宽里说。
// 码的数值就是 HTML 标准里 MediaError 的那四个常量。

import 'package:yinxia/l10n/yx_l10n.dart';

/// 取音频的中途被打断。多半是我们自己换了 src（换曲），这一种不报。
const kMediaErrAborted = 1;

/// 取到一半网络断了。
const kMediaErrNetwork = 2;

/// 解码出错（文件坏了，或者解到一半碰上不认的数据）。
const kMediaErrDecode = 3;

/// 浏览器放不了这个地址给的东西：格式不支持，或者根本没拿到音频。
const kMediaErrSrcNotSupported = 4;

/// [code] 是 MediaError.code。返回 null = 不用报（取音频被我们自己打断了）。
///
/// 走进 PlayerService 的文案最后是「无法播放 <曲目>（<这句>），已跳到下一首」。
String? htmlMediaErrorMessage(int code) => switch (code) {
      kMediaErrAborted => null,
      kMediaErrNetwork => yxTr('取音频文件时连接断了'),
      kMediaErrDecode => yxTr('浏览器解码这首曲子时出了错'),
      kMediaErrSrcNotSupported => yxTr('浏览器放不了这首歌：多半是它不支持这个格式，在电脑上的音匣里能放'),
      _ => yxTr('浏览器放不了这首歌（错误码 {code}）', {'code': code}),
    };

/// 网页端 Service Worker 明确拿到上游 HTTP 状态码时，把真实原因翻成人话，
/// 避免 Chrome 把 401/403/404/502 一律归进 MEDIA_ERR_SRC_NOT_SUPPORTED 误导为格式不支持。
String htmlHttpAudioErrorMessage(int status) => switch (status) {
      401 => yxTr('Google Drive 登录已失效，请重新登录后再试'),
      403 => yxTr('Google Drive 暂时拒绝访问（权限不足或触发频控），请稍后再试'),
      404 => yxTr('云端音频文件不存在或已被移除'),
      429 => yxTr('Google Drive 请求过于频繁，请稍后再试'),
      >= 500 => yxTr('云端音频暂时连接失败（HTTP {status}），请稍后重试', {'status': status}),
      _ => yxTr('读取音频失败（HTTP {status}）', {'status': status}),
    };
