// export_snackbar.dart：导出结果的报账句子。
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/downloads/album_export.dart';
import 'package:yinxia/ui/common/export_snackbar.dart';

void main() {
  ExportResult result(int exported, int skipped, int failed, [String? error]) =>
      ExportResult(
          exported: exported,
          skipped: skipped,
          failed: failed,
          firstError: error);

  test('按账报数：导出、已在目标里、失败及首条原因', () {
    expect(exportResultText(result(2, 1, 1, '源文件不在了'), 'D:\\出'),
        '已导出 2 首到 D:\\出，1 首已在目标里，1 首失败（源文件不在了）');
    expect(exportResultText(result(0, 0, 2), '系统「音乐/Yinxia」'), '2 首失败（未知原因）');
  });

  test('一个文件都没轮到时用调用方给的那句', () {
    expect(exportResultText(result(0, 0, 0), 'x'), '这个专辑还没有下好的文件');
    expect(exportResultText(result(0, 0, 0), 'x', emptyHint: '没有可导出的文件'),
        '没有可导出的文件');
  });
}
