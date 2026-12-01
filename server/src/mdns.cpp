#include "mdns.h"

#include <algorithm>

#include <cstring>
#include <thread>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
// IP_ADAPTER_ADDRESSES（LH 版）/ GAA_FLAG_* 要 Vista+ 的头文件；MinGW 缺省按老
// 版本编，_WIN32_WINNT / NTDDI_VERSION 一起钉到 Win7。先 winsock2 再 iphlpapi。
#undef _WIN32_WINNT
#undef NTDDI_VERSION
#define _WIN32_WINNT 0x0601
#define NTDDI_VERSION 0x06010000
#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#else
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>
#endif

namespace yinxia::server {
namespace {

constexpr const char* kService = "_yinxia._tcp.local";
constexpr uint16_t kTypeA = 1;
constexpr uint16_t kTypePTR = 12;
constexpr uint16_t kTypeTXT = 16;
constexpr uint16_t kTypeSRV = 33;
constexpr uint32_t kMdnsGroup = 0xE00000FB; // 224.0.0.251
constexpr uint16_t kMdnsPort = 5353;

std::string hostnameOf(const MdnsInstance& i) { return "yinxiad-" + i.id + ".local"; }
std::string instanceFqdn(const MdnsInstance& i) { return "yinxiad-" + i.id + "." + kService; }

std::string lower(std::string s) {
  for (auto& c : s) c = static_cast<char>(::tolower(static_cast<unsigned char>(c)));
  return s;
}

// ---- 编码 ----

void putU16(std::vector<uint8_t>& out, uint16_t v) {
  out.push_back(static_cast<uint8_t>(v >> 8));
  out.push_back(static_cast<uint8_t>(v & 0xff));
}

void putName(std::vector<uint8_t>& out, const std::string& name) {
  // 不用压缩指针：应答里名字就几个，全写全的，省得算偏移。
  size_t start = 0;
  while (start < name.size()) {
    size_t dot = name.find('.', start);
    if (dot == std::string::npos) dot = name.size();
    const size_t len = dot - start;
    if (len == 0 || len > 63) return; // 坏名字：写到这儿为止
    out.push_back(static_cast<uint8_t>(len));
    out.insert(out.end(), name.begin() + static_cast<long>(start), name.begin() + static_cast<long>(dot));
    start = dot + 1;
  }
  out.push_back(0);
}

// 一条记录：名字 / 类型 / 类 / TTL / RDATA。
void putRecord(std::vector<uint8_t>& out,
               const std::string& name,
               uint16_t type,
               uint32_t ttl,
               const std::vector<uint8_t>& rdata) {
  putName(out, name);
  putU16(out, type);
  putU16(out, 1); // IN
  out.push_back(static_cast<uint8_t>(ttl >> 24));
  out.push_back(static_cast<uint8_t>((ttl >> 16) & 0xff));
  out.push_back(static_cast<uint8_t>((ttl >> 8) & 0xff));
  out.push_back(static_cast<uint8_t>(ttl & 0xff));
  putU16(out, static_cast<uint16_t>(rdata.size()));
  out.insert(out.end(), rdata.begin(), rdata.end());
}

std::vector<uint8_t> txtRdata(const MdnsInstance& i) {
  std::vector<uint8_t> out;
  auto add = [&](const std::string& kv) {
    if (kv.size() > 255) return;
    out.push_back(static_cast<uint8_t>(kv.size()));
    out.insert(out.end(), kv.begin(), kv.end());
  };
  add("name=" + i.name);
  add("version=" + i.version);
  add("port=" + std::to_string(i.port));
  add("tls=" + std::string(i.tls ? "yes" : "no"));
  add("fp=" + i.fingerprint);
  return out;
}

std::vector<uint8_t> srvRdata(const MdnsInstance& i) {
  std::vector<uint8_t> out;
  putU16(out, 0); // priority
  putU16(out, 0); // weight
  putU16(out, static_cast<uint16_t>(i.port));
  putName(out, hostnameOf(i));
  return out;
}

bool parseIPv4(const std::string& s, uint32_t& out) {
  in_addr addr{};
  if (::inet_pton(AF_INET, s.c_str(), &addr) != 1) return false;
  std::memcpy(&out, &addr, 4);
  return true;
}

// ---- 解析 ----

// 读一个名字（跟着压缩指针走），返回读到的字节数（含末尾 0 / 指针）。坏名字返回 0。
size_t readName(const std::vector<uint8_t>& p, size_t pos, std::string& out, int depth = 0) {
  if (depth > 8) return 0;
  size_t i = pos;
  bool jumped = false;
  size_t end = 0;
  for (;;) {
    if (i >= p.size()) return 0;
    const uint8_t len = p[i];
    if (len == 0) {
      if (!jumped) end = i + 1;
      if (!out.empty() && out.back() == '.') out.pop_back();
      return end - pos; // 字节数，不是绝对位置
    }
    if ((len & 0xc0) == 0xc0) {
      if (i + 1 >= p.size()) return 0;
      const size_t target = ((len & 0x3f) << 8) | p[i + 1];
      if (!jumped) end = i + 2;
      if (target >= i) return 0; // 只许往前指
      std::string tail;
      if (readName(p, target, tail, depth + 1) == 0) return 0;
      out += tail;
      return end - pos;
    }
    if ((len & 0xc0) != 0) return 0;
    if (i + 1 + len > p.size()) return 0;
    out.append(reinterpret_cast<const char*>(p.data()) + i + 1, len);
    out += '.';
    i += 1 + len;
  }
}

std::vector<std::string> sortedUnique(std::vector<std::string> v) {
  std::sort(v.begin(), v.end());
  v.erase(std::unique(v.begin(), v.end()), v.end());
  return v;
}

} // namespace

std::vector<std::string> localIPv4Addresses() {
  std::vector<std::string> out;
#ifdef _WIN32
  ULONG size = 16 * 1024;
  std::vector<uint8_t> buf(size);
  auto* addrs = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(buf.data());
  if (::GetAdaptersAddresses(AF_INET,
                             GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST |
                                 GAA_FLAG_SKIP_DNS_SERVER,
                             nullptr, addrs, &size) == ERROR_BUFFER_OVERFLOW) {
    buf.resize(size);
    addrs = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(buf.data());
  }
  if (::GetAdaptersAddresses(AF_INET,
                             GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST |
                                 GAA_FLAG_SKIP_DNS_SERVER,
                             nullptr, addrs, &size) != NO_ERROR) {
    return out;
  }
  for (auto* a = addrs; a != nullptr; a = a->Next) {
    if (a->OperStatus != IfOperStatusUp) continue;
    if (a->IfType == IF_TYPE_SOFTWARE_LOOPBACK) continue;
    for (auto* u = a->FirstUnicastAddress; u != nullptr; u = u->Next) {
      if (u->Address.lpSockaddr != nullptr && u->Address.lpSockaddr->sa_family == AF_INET) {
        auto* sin = reinterpret_cast<sockaddr_in*>(u->Address.lpSockaddr);
        char text[INET_ADDRSTRLEN] = {0};
        if (::inet_ntop(AF_INET, &sin->sin_addr, text, sizeof(text))) out.emplace_back(text);
      }
    }
  }
#else
  struct ifaddrs* list = nullptr;
  if (::getifaddrs(&list) != 0) return out;
  for (auto* it = list; it != nullptr; it = it->ifa_next) {
    if (it->ifa_addr == nullptr || it->ifa_addr->sa_family != AF_INET) continue;
    if (it->ifa_flags & IFF_LOOPBACK) continue;
    if (!(it->ifa_flags & IFF_UP)) continue;
    auto* sin = reinterpret_cast<sockaddr_in*>(it->ifa_addr);
    char text[INET_ADDRSTRLEN] = {0};
    if (::inet_ntop(AF_INET, &sin->sin_addr, text, sizeof(text))) out.emplace_back(text);
  }
  ::freeifaddrs(list);
#endif
  return sortedUnique(out);
}

bool parseQuery(const std::vector<uint8_t>& packet, DnsQuery& out) {
  if (packet.size() < 12) return false;
  const uint16_t flags = static_cast<uint16_t>(packet[2] << 8 | packet[3]);
  if (flags & 0x8000) return false; // 这是个应答
  out.id = static_cast<uint16_t>(packet[0] << 8 | packet[1]);
  const uint16_t qd = static_cast<uint16_t>(packet[4] << 8 | packet[5]);
  if (qd == 0 || qd > 16) return false;
  size_t pos = 12;
  out.questions.clear();
  for (uint16_t k = 0; k < qd; ++k) {
    std::string name;
    const size_t used = readName(packet, pos, name);
    if (used == 0 || pos + used + 4 > packet.size()) return false;
    pos += used;
    DnsQuestion q;
    q.name = lower(name);
    q.type = static_cast<uint16_t>(packet[pos] << 8 | packet[pos + 1]);
    q.dnsClass = static_cast<uint16_t>(packet[pos + 2] << 8 | packet[pos + 3]);
    pos += 4;
    out.questions.push_back(q);
  }
  return true;
}

bool isOurQuestion(const DnsQuestion& q, const MdnsInstance& instance) {
  const std::string n = lower(q.name);
  if (n == kService) return q.type == kTypePTR || q.type == 255;
  if (n == instanceFqdn(instance)) return q.type == kTypeSRV || q.type == kTypeTXT || q.type == 255;
  if (n == hostnameOf(instance)) return q.type == kTypeA || q.type == 255;
  return false;
}

std::vector<uint8_t> buildResponse(const DnsQuery& query,
                                   const MdnsInstance& instance,
                                   const std::vector<std::string>& addresses) {
  std::vector<uint8_t> out;
  putU16(out, query.id);
  putU16(out, 0x8400); // QR=1（应答）AA=1
  putU16(out, static_cast<uint16_t>(query.questions.size())); // 回显问题
  // 先数答案。
  std::vector<std::pair<std::string, uint16_t>> answers;
  for (const auto& q : query.questions) {
    if (!isOurQuestion(q, instance)) continue;
    const std::string n = lower(q.name);
    if (n == kService) {
      answers.emplace_back(kService, kTypePTR);
      answers.emplace_back(instanceFqdn(instance), kTypeSRV);
      answers.emplace_back(instanceFqdn(instance), kTypeTXT);
      for (const auto& a : addresses) answers.emplace_back(hostnameOf(instance), kTypeA);
    } else if (n == instanceFqdn(instance)) {
      answers.emplace_back(instanceFqdn(instance), kTypeSRV);
      answers.emplace_back(instanceFqdn(instance), kTypeTXT);
      for (const auto& a : addresses) answers.emplace_back(hostnameOf(instance), kTypeA);
    } else {
      for (const auto& a : addresses) answers.emplace_back(hostnameOf(instance), kTypeA);
    }
  }
  // 同一条记录只发一次（两个问题都命中时）。
  std::sort(answers.begin(), answers.end());
  answers.erase(std::unique(answers.begin(), answers.end()), answers.end());
  // A 记录是「每个地址一条」：去重表里只占一个位，数答案时按地址数展开。
  size_t answerCount = 0;
  for (const auto& [name, type] : answers) answerCount += (type == kTypeA) ? addresses.size() : 1;
  putU16(out, static_cast<uint16_t>(answerCount));
  putU16(out, 0); // NSCOUNT
  putU16(out, 0); // ARCOUNT
  for (const auto& q : query.questions) {
    putName(out, q.name);
    putU16(out, q.type);
    putU16(out, q.dnsClass & 0x7fff);
  }
  for (const auto& [name, type] : answers) {
    if (type == kTypePTR) {
      std::vector<uint8_t> rdata;
      putName(rdata, instanceFqdn(instance));
      putRecord(out, kService, kTypePTR, 4500, rdata);
    } else if (type == kTypeSRV) {
      putRecord(out, instanceFqdn(instance), kTypeSRV, 120, srvRdata(instance));
    } else if (type == kTypeTXT) {
      putRecord(out, instanceFqdn(instance), kTypeTXT, 4500, txtRdata(instance));
    } else if (type == kTypeA) {
      for (const auto& a : addresses) {
        uint32_t ip = 0;
        if (!parseIPv4(a, ip)) continue;
        const uint8_t* b = reinterpret_cast<const uint8_t*>(&ip);
        putRecord(out, hostnameOf(instance), kTypeA, 120, {b[0], b[1], b[2], b[3]});
      }
    }
  }
  return out;
}

MdnsResponder::MdnsResponder(MdnsInstance instance) : instance_(std::move(instance)) {}

MdnsResponder::~MdnsResponder() {
  stop_ = true;
  if (thread_.joinable()) thread_.join();
#ifdef _WIN32
  if (fd_ >= 0) {
    ::closesocket(fd_);
    ::WSACleanup();
  }
#else
  if (fd_ >= 0) ::close(fd_);
#endif
}

bool MdnsResponder::start() {
#ifdef _WIN32
  WSADATA wsa{};
  if (::WSAStartup(MAKEWORD(2, 2), &wsa) != 0) return false;
#endif
  fd_ = static_cast<int>(::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP));
  if (fd_ < 0) {
#ifdef _WIN32
    ::WSACleanup();
#endif
    return false;
  }
  const int one = 1;
#ifdef _WIN32
  // Windows 上 SO_REUSEADDR 就是「多个套接字绑同一个端口都行」——mDNS 要这个。
  ::setsockopt(fd_, SOL_SOCKET, SO_REUSEADDR, reinterpret_cast<const char*>(&one), sizeof(one));
#else
  ::setsockopt(fd_, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
#ifdef SO_REUSEPORT
  ::setsockopt(fd_, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));
#endif
#endif
  sockaddr_in local{};
  local.sin_family = AF_INET;
  local.sin_addr.s_addr = htonl(INADDR_ANY);
  local.sin_port = htons(kMdnsPort);
  if (::bind(fd_, reinterpret_cast<sockaddr*>(&local), sizeof(local)) != 0) {
#ifdef _WIN32
    ::closesocket(fd_);
    ::WSACleanup();
#else
    ::close(fd_);
#endif
    fd_ = -1;
    return false;
  }
  // 每张非回环网卡都加入组：INADDR_ANY 只加「默认接口」，多网卡（VPN + 局域网）
  // 机器上会漏掉局域网那边的查询。加入组的套接字各收一份多播，和别的 mDNS
  // 程序（Windows 自带的、ChatGPT 之类）绑着同一个 5353 互不抢。
  for (const auto& addr : localIPv4Addresses()) {
    ip_mreq mreq{};
    mreq.imr_multiaddr.s_addr = htonl(kMdnsGroup);
    mreq.imr_interface.s_addr = ::inet_addr(addr.c_str());
    ::setsockopt(fd_, IPPROTO_IP, IP_ADD_MEMBERSHIP, reinterpret_cast<const char*>(&mreq), sizeof(mreq));
  }
  // 多播发出的 TTL = 255（RFC 6762 的建议）；我们答单播，这条只是保险。
  const int ttl = 255;
  ::setsockopt(fd_, IPPROTO_IP, IP_MULTICAST_TTL, reinterpret_cast<const char*>(&ttl), sizeof(ttl));
  thread_ = std::thread([this] { serve(); });
  return true;
}

void MdnsResponder::serve() {
  std::vector<uint8_t> buf(1500);
  while (!stop_) {
    fd_set set;
    FD_ZERO(&set);
    FD_SET(fd_, &set);
    timeval tv{};
    tv.tv_sec = 0;
    tv.tv_usec = 200 * 1000;
#ifdef _WIN32
    const int ready = ::select(0, &set, nullptr, nullptr, &tv);
#else
    const int ready = ::select(fd_ + 1, &set, nullptr, nullptr, &tv);
#endif
    if (ready <= 0) continue;
    sockaddr_in from{};
    socklen_t fromLen = sizeof(from);
    const ssize_t n = ::recvfrom(fd_, reinterpret_cast<char*>(buf.data()),
                                 static_cast<int>(buf.size()), 0,
                                 reinterpret_cast<sockaddr*>(&from), &fromLen);
    if (n <= 0) continue;
    DnsQuery q;
    if (!parseQuery(std::vector<uint8_t>(buf.begin(), buf.begin() + n), q)) continue;
    if (std::none_of(q.questions.begin(), q.questions.end(),
                     [&](const DnsQuestion& dq) { return isOurQuestion(dq, instance_); })) {
      continue;
    }
    const auto response = buildResponse(q, instance_, localIPv4Addresses());
    // 答给发问的人：源端口不是 5353 的是「传统单播查询」，必须单播回；是 5353 的
    // 也单播回（省得别人收一堆）。客户端那边不加入组也能收到。
    const int sent = ::sendto(fd_, reinterpret_cast<const char*>(response.data()),
                              static_cast<int>(response.size()), 0,
                              reinterpret_cast<sockaddr*>(&from), fromLen);
  }
}

} // namespace yinxia::server
