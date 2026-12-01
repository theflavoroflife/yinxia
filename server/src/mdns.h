#pragma once
#include <atomic>
#include <cstdint>
#include <string>
#include <thread>
#include <vector>

namespace yinxia::server {

// mDNS 应答（design.md §6.8「mDNS 广播 _yinxia._tcp」）：让客户端在局域网里自动
// 发现这台 yinxiad，不用手填地址。
//
// 只做能被发现的那一半，不依赖 avahi / Bonjour / 系统 API：
//   · 加入 224.0.0.251:5353，收 DNS 查询；
//   · 问 `_yinxia._tcp.local` 的 PTR（或我们实例 / 主机名的 SRV / TXT / A）就答；
//   · **答给发问的人**（单播、原样带回它的事务 id、回显问题），不往组里广播
//     ——客户端不用加入组也能收到，也不用再查 A 记录。
// 它同时把报文的构造 / 解析做成纯函数（buildResponse / parseQuery），用例不碰
// 套接字就能验格式；套接字那一层只有 run() 一段。
struct MdnsInstance {
  std::string id;          // 实例 id（主机名前缀），比如指纹前 8 位
  std::string name;        // 给人看的名字（TXT name=）
  std::string version;     // TXT version=
  int port = 8720;         // SRV 端口
  bool tls = false;        // TXT tls=
  std::string fingerprint; // TXT fp=（完整指纹，客户端配对前能先对一眼）
};

// 本机所有非回环、已启用的 IPv4（A 记录用）。顺序稳定（按地址排序），用例可断言。
std::vector<std::string> localIPv4Addresses();

// 一条查询里的问题。
struct DnsQuestion {
  std::string name; // 点分小写，结尾不带点：`_yinxia._tcp.local`
  uint16_t type = 0;
  uint16_t dnsClass = 0;
};

struct DnsQuery {
  uint16_t id = 0;
  std::vector<DnsQuestion> questions;
};

// 解析查询报文；不是合法 DNS 查询返回 false。
bool parseQuery(const std::vector<uint8_t>& packet, DnsQuery& out);

// 构造给 [query] 的应答（单播，带回它的 id、回显问题）。按 RFC 6762 的 TTL：
// PTR / TXT 4500s，SRV / A 120s。
std::vector<uint8_t> buildResponse(const DnsQuery& query,
                                   const MdnsInstance& instance,
                                   const std::vector<std::string>& addresses);

// 这个问题我们答不答。
bool isOurQuestion(const DnsQuestion& q, const MdnsInstance& instance);

// 应答器：start() 绑 5353 + 加入组 + 起线程，析构时停线程关套接字。绑定失败
// （别的程序占着且不许共享）start() 返回 false，调用方当作「没有 mDNS」继续跑。
class MdnsResponder {
 public:
  explicit MdnsResponder(MdnsInstance instance);
  ~MdnsResponder();
  MdnsResponder(const MdnsResponder&) = delete;
  MdnsResponder& operator=(const MdnsResponder&) = delete;

  bool start();

  /// 实例 id（实例名 / 主机名的前缀），启动日志用。
  const std::string& id() const { return instance_.id; }

 private:
  void serve();

  MdnsInstance instance_;
  std::atomic<bool> stop_{false};
  std::thread thread_;
  int fd_ = -1;
};

} // namespace yinxia::server
