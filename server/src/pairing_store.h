#pragma once
#include <cstdint>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace yinxia::server {

// requirements.md §8.5 / design.md §6.7：设备配对。不做账号，只有两样东西：
//   · 配对码：6 位数字，5 分钟有效，同一时刻只有一个（issueCode 会顶掉旧的）；
//   · 设备 token：配对成功时签发的 32 位 hex，明文落盘——它只是局域网里的
//     门禁，不是密码学意义上的秘密；泄露了到 NAS 上吊销就行。
// 已配对设备列表持久化在一个 JSON 文件里（<dataDir>/paired-devices.json），
// 重启不丢。所有时间由调用方传（nowMs），用例能喂固定值。
struct PairedDevice {
  std::string token;
  std::string name;
  int64_t pairedAt = 0;
};

class PairingStore {
 public:
  explicit PairingStore(std::string filePath);

  // 生成并记住一个新配对码，[validMs] 毫秒内有效。
  std::string issueCode(int64_t nowMs, int64_t validMs = 5 * 60 * 1000);

  // 配对码对不对（没签发过 / 过期都算不对）。
  bool codeValid(std::string_view code, int64_t nowMs) const;

  // 用配对码换 token；码不对返回 nullopt。成功后配对码作废（一次性）。
  std::optional<std::string> confirm(std::string_view code,
                                     std::string_view deviceName,
                                     int64_t nowMs);

  bool verify(std::string_view token) const;

  std::vector<PairedDevice> devices() const;

  // 吊销；返回是否真的删了一个。
  bool revoke(std::string_view token);

  // 文件路径（启动日志用）。
  const std::string& filePath() const { return filePath_; }

 private:
  void loadLocked();
  void saveLocked() const;

  std::string filePath_;
  mutable std::mutex mutex_;
  std::string code_;
  int64_t codeExpiresAt_ = 0;
  std::vector<PairedDevice> devices_;
};

} // namespace yinxia::server
