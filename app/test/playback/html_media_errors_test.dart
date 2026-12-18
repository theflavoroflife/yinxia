// `<audio>` 的错误码怎么变成一句话（design.md §23.4「播放后端」）。文案本身是给
// 用户看的，这里盯的是三件事：被打断的不报、格式放不了的那句带着「在电脑上能放」、
// 不认识的码也不丢。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/playback/html_media_errors.dart';

void main() {
  test('被打断的那一种不报', () {
    expect(htmlMediaErrorMessage(kMediaErrAborted), isNull);
  });

  test('放不了的几种各有一句话，格式不支持的那句说得到电脑上放', () {
    final unsupported = htmlMediaErrorMessage(kMediaErrSrcNotSupported)!;
    expect(unsupported, contains('在电脑上的音匣里能放'));

    expect(htmlMediaErrorMessage(kMediaErrNetwork), isNotNull);
    expect(htmlMediaErrorMessage(kMediaErrDecode), isNotNull);
  });

  test('码的数值就是 HTML 标准里 MediaError 的那四个', () {
    expect(htmlMediaErrorMessage(1), isNull);
    expect(htmlMediaErrorMessage(2), htmlMediaErrorMessage(kMediaErrNetwork));
    expect(htmlMediaErrorMessage(3), htmlMediaErrorMessage(kMediaErrDecode));
    expect(htmlMediaErrorMessage(4),
        htmlMediaErrorMessage(kMediaErrSrcNotSupported));
    expect(htmlMediaErrorMessage(99), contains('99'));
  });

  test('SW 上游 HTTP 状态码转成明确人话，不再误报格式不支持', () {
    expect(htmlHttpAudioErrorMessage(401), contains('登录已失效'));
    expect(htmlHttpAudioErrorMessage(403), contains('拒绝访问'));
    expect(htmlHttpAudioErrorMessage(404), contains('不存在'));
    expect(htmlHttpAudioErrorMessage(429), contains('频繁'));
    expect(htmlHttpAudioErrorMessage(502), contains('502'));
    expect(htmlHttpAudioErrorMessage(418), contains('418'));
  });
}
