// design.md §14.8 util/sha256。
// 期望值取自 FIPS 180-2 的测试向量和公开的标准结果——拿实现自己的输出当期望
// 值等于什么都没测。这个摘要是用来**校验下载内容**的（§6.5），算错一位的后果
// 是把好文件判成坏的，所以边界条件要钉死。
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <string>

#include "util/sha256.h"

using yinxia::util::Sha256;
using yinxia::util::sha256Hex;

TEST_CASE("sha256 matches the FIPS 180-2 test vectors", "[util][sha256]") {
  CHECK(sha256Hex("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
  CHECK(sha256Hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq") ==
        "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1");
}

TEST_CASE("sha256 of the empty string is the well known constant", "[util][sha256]") {
  CHECK(sha256Hex("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
}

TEST_CASE("sha256 handles the padding block boundaries", "[util][sha256]") {
  // 55 / 56 / 64 字节：长度字段刚好塞得下、必须再补一个块、正好整块。
  // 填充写错的实现在这三个点上露馅，而别的长度全都正确。
  CHECK(sha256Hex(std::string(55, 'a')) ==
        "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318");
  CHECK(sha256Hex(std::string(56, 'a')) ==
        "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a");
  CHECK(sha256Hex(std::string(64, 'a')) ==
        "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb");
  CHECK(sha256Hex(std::string(1000000, 'a')) ==
        "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0");
}

TEST_CASE("the streaming interface agrees with the one shot one", "[util][sha256]") {
  // 下载是一边写盘一边算的，块边界由网络决定，不可能对齐 64 字节。
  // 切成任意大小都该得到同一个结果，否则续传回来的摘要永远对不上。
  const std::string data(10000, 'z');
  for (size_t chunk : {1u, 7u, 63u, 64u, 65u, 4096u}) {
    Sha256 h;
    for (size_t i = 0; i < data.size(); i += chunk) {
      h.update(data.data() + i, std::min(chunk, data.size() - i));
    }
    INFO("chunk = " << chunk);
    CHECK(h.finishHex() == sha256Hex(data));
  }
}

TEST_CASE("sha256 is sensitive to embedded nul bytes", "[util][sha256]") {
  const std::string a("\x00\x01", 2);
  const std::string b("\x00\x02", 2);
  CHECK(sha256Hex(a) != sha256Hex(b));
  CHECK(sha256Hex(a).size() == 64);
}
