#pragma once
// 造一张**真的能被解码器读懂**的 PNG。
//
// 为什么不直接用几个魔数字节充数：sniffImageFormat 确实只看头几个字节就够了，
// 但 cover_cache 的缩略图那一步要把图真解码出来，假字节到那里就穿帮了。于是干脆
// 在这里手写一个最小 PNG 编码器——PNG 允许 deflate 用"存储"块（完全不压缩），
// 所以不依赖 zlib 也能生成合法文件，仓库里也就不用放二进制 fixture。
#include <cstdint>
#include <algorithm>
#include <filesystem>
#include <fstream>
#include <string>
#include <vector>

namespace yxtest {

namespace detail {

inline uint32_t crc32Of(const std::string& data, uint32_t crc = 0xFFFFFFFFu) {
  static uint32_t table[256];
  static bool ready = false;
  if (!ready) {
    for (uint32_t i = 0; i < 256; ++i) {
      uint32_t c = i;
      for (int k = 0; k < 8; ++k) c = (c & 1) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
      table[i] = c;
    }
    ready = true;
  }
  for (unsigned char b : data) crc = table[(crc ^ b) & 0xFF] ^ (crc >> 8);
  return crc;
}

inline void appendBe32(std::string& out, uint32_t v) {
  out.push_back(static_cast<char>((v >> 24) & 0xFF));
  out.push_back(static_cast<char>((v >> 16) & 0xFF));
  out.push_back(static_cast<char>((v >> 8) & 0xFF));
  out.push_back(static_cast<char>(v & 0xFF));
}

inline void appendChunk(std::string& out, const char type[4], const std::string& payload) {
  appendBe32(out, static_cast<uint32_t>(payload.size()));
  std::string typed(type, 4);
  out += typed;
  out += payload;
  appendBe32(out, crc32Of(typed + payload) ^ 0xFFFFFFFFu);
}

// deflate 的"存储"块：BFINAL+BTYPE=00 一个字节，再 LEN / ~LEN（都是小端），然后原样拷贝。
inline std::string storedDeflate(const std::string& raw) {
  std::string out;
  size_t offset = 0;
  do {
    const size_t chunk = std::min<size_t>(raw.size() - offset, 65535);
    const bool last = offset + chunk >= raw.size();
    out.push_back(last ? '\x01' : '\x00');
    auto len = static_cast<uint16_t>(chunk);
    out.push_back(static_cast<char>(len & 0xFF));
    out.push_back(static_cast<char>((len >> 8) & 0xFF));
    out.push_back(static_cast<char>(~len & 0xFF));
    out.push_back(static_cast<char>((~len >> 8) & 0xFF));
    out.append(raw, offset, chunk);
    offset += chunk;
  } while (offset < raw.size());
  return out;
}

inline uint32_t adler32Of(const std::string& data) {
  uint32_t a = 1, b = 0;
  for (unsigned char c : data) {
    a = (a + c) % 65521;
    b = (b + a) % 65521;
  }
  return (b << 16) | a;
}

} // namespace detail

// width × height 的 8bit RGB PNG。像素按 (x+y) 取色，于是不同尺寸的图内容必然不同
// ——缓存去重的用例要的正是"两张图 sha1 不一样"。
inline std::string makePng(int width, int height) {
  std::string raw;
  raw.reserve(static_cast<size_t>(height) * (1 + static_cast<size_t>(width) * 3));
  for (int y = 0; y < height; ++y) {
    raw.push_back('\0'); // 每行的 filter 字节：0 = None
    for (int x = 0; x < width; ++x) {
      raw.push_back(static_cast<char>((x * 7 + y * 13) & 0xFF));
      raw.push_back(static_cast<char>((x * 3 + y * 5) & 0xFF));
      raw.push_back(static_cast<char>((x + y) & 0xFF));
    }
  }

  std::string ihdr;
  detail::appendBe32(ihdr, static_cast<uint32_t>(width));
  detail::appendBe32(ihdr, static_cast<uint32_t>(height));
  ihdr.push_back('\x08'); // bit depth
  ihdr.push_back('\x02'); // color type 2 = truecolor RGB
  ihdr.push_back('\x00'); // compression = deflate
  ihdr.push_back('\x00'); // filter method
  ihdr.push_back('\x00'); // interlace = none

  std::string idat;
  idat.push_back('\x78'); // zlib CMF：deflate，32K 窗口
  idat.push_back('\x01'); // FLG：无字典，最快压缩级别
  idat += detail::storedDeflate(raw);
  detail::appendBe32(idat, detail::adler32Of(raw));

  std::string png("\x89PNG\r\n\x1A\n", 8);
  detail::appendChunk(png, "IHDR", ihdr);
  detail::appendChunk(png, "IDAT", idat);
  detail::appendChunk(png, "IEND", "");
  return png;
}

inline void writeBytes(const std::filesystem::path& path, const std::string& bytes) {
  std::filesystem::create_directories(path.parent_path());
  std::ofstream out(path, std::ios::binary);
  out.write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
}

} // namespace yxtest
