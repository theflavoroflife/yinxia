// GB18030 双字节区（也就是 GBK）解码表的生成器。产物是
// core/src/meta/gb18030_table.inc，**生成一次、提交进仓库**，核心运行时不依赖
// 任何平台编码 API。
//
// 为什么要自带一张表（design.md §14.4 encoding_fix）：
//   - Windows 有 MultiByteToWideChar(54936)，Linux/macOS 有 iconv，但 Android NDK
//     两样都没有，而核心是要原样编进 Android 共享库的；
//   - 更重要的是**一致性**：同一个乱码标签在三个平台上必须修成同样的结果，
//     否则同一个库在不同设备上扫出来的曲名都不一样。
//
// 为什么生成器只能在 Windows 上跑：它就是拿 MultiByteToWideChar 当真值源，把
// 0x8140–0xFEFE 全枚举一遍。生成物是确定的，换平台的人不需要重跑——只有升级
// 映射表（基本不会发生）才需要。
//
// 编译与运行（MinGW）：
//   g++ -std=c++20 tools/gen_gb18030_table/main.cpp -o gen.exe
//   ./gen.exe > core/src/meta/gb18030_table.inc
#ifndef _WIN32
#error "这个生成器只在 Windows 上跑；产物已提交，正常开发不需要重新生成。"
#endif

#include <windows.h>

#include <cstdint>
#include <cstdio>
#include <vector>

namespace {

constexpr int kLeadCount = 0xFE - 0x81 + 1; // 126
constexpr int kTrailCount = 190;            // 0x40–0x7E (63) + 0x80–0xFE (127)

// 把尾字节映射到 [0,190)；0x7F 不是合法尾字节。
int trailIndex(int trail) {
  if (trail >= 0x40 && trail <= 0x7E) return trail - 0x40;
  if (trail >= 0x80 && trail <= 0xFE) return trail - 0x41;
  return -1;
}

} // namespace

int main() {
  std::vector<uint16_t> table(static_cast<size_t>(kLeadCount) * kTrailCount, 0);
  int mapped = 0;

  for (int lead = 0x81; lead <= 0xFE; ++lead) {
    for (int trail = 0x40; trail <= 0xFE; ++trail) {
      int ti = trailIndex(trail);
      if (ti < 0) continue;

      const char bytes[2] = {static_cast<char>(lead), static_cast<char>(trail)};
      wchar_t wide[4] = {0};
      // MB_ERR_INVALID_CHARS：没有映射的位置必须失败，不能悄悄给个替换字符。
      int n = MultiByteToWideChar(54936, MB_ERR_INVALID_CHARS, bytes, 2, wide, 4);
      if (n != 1) continue; // 要么无映射，要么落在 BMP 之外（双字节区不会有）
      if (wide[0] == 0) continue;

      table[static_cast<size_t>(lead - 0x81) * kTrailCount + ti] = static_cast<uint16_t>(wide[0]);
      ++mapped;
    }
  }

  std::printf("// 由 tools/gen_gb18030_table 生成，不要手改。\n");
  std::printf("// 源：Windows 代码页 54936 (GB18030)，枚举 0x8140-0xFEFE 的全部合法双字节序列。\n");
  std::printf("// 布局：index = (lead - 0x81) * %d + trailIndex(trail)，0 表示该位置无映射。\n",
              kTrailCount);
  std::printf("// 共 %d 个槽位，其中 %d 个有映射。\n", kLeadCount * kTrailCount, mapped);
  std::printf("{\n");
  for (size_t i = 0; i < table.size(); ++i) {
    if (i % 12 == 0) std::printf("    ");
    std::printf("0x%04x,", table[i]);
    std::printf((i % 12 == 11 || i + 1 == table.size()) ? "\n" : " ");
  }
  std::printf("}\n");
  return 0;
}
