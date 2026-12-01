#include "pairing_store.h"

#include <algorithm>
#include <filesystem>
#include <fstream>
#include <random>
#include <sstream>

#include "util/json.h"

namespace yinxia::server {
namespace {

std::string randomHex(size_t bytes) {
  static thread_local std::mt19937_64 rng(std::random_device{}());
  std::ostringstream out;
  for (size_t i = 0; i < bytes; ++i) {
    out << std::hex << std::setw(2) << std::setfill('0') << (rng() & 0xff);
  }
  return out.str();
}

} // namespace

PairingStore::PairingStore(std::string filePath) : filePath_(std::move(filePath)) {
  std::lock_guard<std::mutex> lock(mutex_);
  loadLocked();
}

std::string PairingStore::issueCode(int64_t nowMs, int64_t validMs) {
  std::lock_guard<std::mutex> lock(mutex_);
  // 6 位数字，首位不为 0，免得用户对着「012345」纠结要不要输前导零。
  static thread_local std::mt19937 rng(std::random_device{}());
  std::uniform_int_distribution<int> dist(100000, 999999);
  code_ = std::to_string(dist(rng));
  codeExpiresAt_ = nowMs + validMs;
  return code_;
}

bool PairingStore::codeValid(std::string_view code, int64_t nowMs) const {
  std::lock_guard<std::mutex> lock(mutex_);
  return !code_.empty() && code_ == code && nowMs < codeExpiresAt_;
}

std::optional<std::string> PairingStore::confirm(std::string_view code,
                                                 std::string_view deviceName,
                                                 int64_t nowMs) {
  std::lock_guard<std::mutex> lock(mutex_);
  if (code_.empty() || code_ != code || nowMs >= codeExpiresAt_) return std::nullopt;
  code_.clear();
  codeExpiresAt_ = 0;
  PairedDevice d;
  d.token = randomHex(16);
  d.name = std::string(deviceName);
  d.pairedAt = nowMs;
  devices_.push_back(d);
  saveLocked();
  return d.token;
}

bool PairingStore::verify(std::string_view token) const {
  std::lock_guard<std::mutex> lock(mutex_);
  return std::any_of(devices_.begin(), devices_.end(),
                     [&](const PairedDevice& d) { return d.token == token; });
}

std::vector<PairedDevice> PairingStore::devices() const {
  std::lock_guard<std::mutex> lock(mutex_);
  return devices_;
}

bool PairingStore::revoke(std::string_view token) {
  std::lock_guard<std::mutex> lock(mutex_);
  auto it = std::remove_if(devices_.begin(), devices_.end(),
                           [&](const PairedDevice& d) { return d.token == token; });
  bool removed = it != devices_.end();
  devices_.erase(it, devices_.end());
  if (removed) saveLocked();
  return removed;
}

void PairingStore::loadLocked() {
  std::error_code ec;
  if (!std::filesystem::exists(filePath_, ec)) return;
  try {
    std::ifstream in(filePath_);
    if (!in) return;
    Json j = Json::parse(in);
    for (const auto& d : j.value("devices", Json::array())) {
      PairedDevice dev;
      dev.token = d.value("token", std::string());
      dev.name = d.value("name", std::string("未命名"));
      dev.pairedAt = d.value("pairedAt", int64_t{0});
      if (!dev.token.empty()) devices_.push_back(std::move(dev));
    }
  } catch (const std::exception&) {
    // 坏文件当成没配对过任何设备：下次配对成功会把它覆盖掉。
    devices_.clear();
  }
}

void PairingStore::saveLocked() const {
  Json arr = Json::array();
  for (const auto& d : devices_) {
    arr.push_back(Json{{"token", d.token}, {"name", d.name}, {"pairedAt", d.pairedAt}});
  }
  // tmp + rename：写一半断电不留半截 JSON。
  std::filesystem::path target(filePath_);
  std::error_code ec;
  if (target.has_parent_path()) std::filesystem::create_directories(target.parent_path(), ec);
  std::filesystem::path tmp = target;
  tmp += ".tmp";
  {
    std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
    out << Json{{"devices", arr}}.dump(2) << "\n";
  }
  std::filesystem::rename(tmp, target, ec);
  if (ec) std::filesystem::remove(tmp, ec);
}

} // namespace yinxia::server
