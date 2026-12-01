// yinxiad 的 mDNS 应答（design.md §6.8）：报文的构造 / 解析是纯函数，直接验
// 格式；套接字那一层用回环地址走一遍——客户端往 127.0.0.1:5353 发查询，应答
// 单播回到客户端的临时端口（不加入组也能收，这是有意的）。5353 被别的程序
// 占着绑不上就跳过套接字那条。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include <catch2/catch_test_macros.hpp>

#include <chrono>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

#include "mdns.h"

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#endif

namespace {

using yinxia::server::DnsQuery;
using yinxia::server::DnsQuestion;
using yinxia::server::MdnsInstance;

// ---- 测试这边的小 DNS 工具（不带压缩）----

void put16(std::vector<uint8_t>& o, uint16_t v) {
  o.push_back(static_cast<uint8_t>(v >> 8));
  o.push_back(static_cast<uint8_t>(v & 0xff));
}

void putName(std::vector<uint8_t>& o, const std::string& n) {
  size_t s = 0;
  while (s < n.size()) {
    size_t d = n.find('.', s);
    if (d == std::string::npos) d = n.size();
    o.push_back(static_cast<uint8_t>(d - s));
    o.insert(o.end(), n.begin() + static_cast<long>(s), n.begin() + static_cast<long>(d));
    s = d + 1;
  }
  o.push_back(0);
}

std::vector<uint8_t> makeQuery(uint16_t id, const std::string& name, uint16_t type) {
  std::vector<uint8_t> o;
  put16(o, id);
  put16(o, 0);
  put16(o, 1);
  put16(o, 0);
  put16(o, 0);
  put16(o, 0);
  putName(o, name);
  put16(o, type);
  put16(o, 1);
  return o;
}

struct Answer {
  std::string name;
  uint16_t type = 0;
  uint32_t ttl = 0;
  std::vector<uint8_t> rdata;
};

struct Message {
  uint16_t id = 0;
  uint16_t flags = 0;
  std::vector<std::pair<std::string, uint16_t>> questions;
  std::vector<Answer> answers;
};

size_t readName(const std::vector<uint8_t>& p, size_t pos, std::string& out) {
  size_t i = pos;
  for (;;) {
    if (i >= p.size()) return 0;
    uint8_t len = p[i];
    if (len == 0) {
      if (!out.empty() && out.back() == '.') out.pop_back();
      return i + 1 - pos;
    }
    if ((len & 0xc0) != 0 || i + 1 + len > p.size()) return 0;
    out.append(reinterpret_cast<const char*>(p.data()) + i + 1, len);
    out += '.';
    i += 1 + len;
  }
}

bool parseMessage(const std::vector<uint8_t>& p, Message& m) {
  if (p.size() < 12) return false;
  m.id = static_cast<uint16_t>(p[0] << 8 | p[1]);
  m.flags = static_cast<uint16_t>(p[2] << 8 | p[3]);
  const uint16_t qd = static_cast<uint16_t>(p[4] << 8 | p[5]);
  const uint16_t an = static_cast<uint16_t>(p[6] << 8 | p[7]);
  size_t pos = 12;
  for (uint16_t k = 0; k < qd; ++k) {
    std::string n;
    size_t u = readName(p, pos, n);
    if (!u || pos + u + 4 > p.size()) return false;
    pos += u;
    m.questions.emplace_back(n, static_cast<uint16_t>(p[pos] << 8 | p[pos + 1]));
    pos += 4;
  }
  for (uint16_t k = 0; k < an; ++k) {
    Answer a;
    size_t u = readName(p, pos, a.name);
    if (!u || pos + u + 10 > p.size()) return false;
    pos += u;
    a.type = static_cast<uint16_t>(p[pos] << 8 | p[pos + 1]);
    pos += 4; // type + class
    a.ttl = (static_cast<uint32_t>(p[pos]) << 24) | (static_cast<uint32_t>(p[pos + 1]) << 16) |
            (static_cast<uint32_t>(p[pos + 2]) << 8) | p[pos + 3];
    pos += 4;
    const uint16_t len = static_cast<uint16_t>(p[pos] << 8 | p[pos + 1]);
    pos += 2;
    if (pos + len > p.size()) return false;
    a.rdata.assign(p.begin() + static_cast<long>(pos), p.begin() + static_cast<long>(pos + len));
    pos += len;
    m.answers.push_back(a);
  }
  return true;
}

MdnsInstance sample() {
  MdnsInstance i;
  i.id = "a1b2c3d4";
  i.name = "客厅 NAS";
  i.version = "9.9.9";
  i.port = 8720;
  i.tls = true;
  i.fingerprint = "AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11";
  return i;
}

std::string txtText(const Answer& a) {
  // TXT RDATA：长度前缀的字符串，拼起来看。
  std::string out;
  size_t i = 0;
  while (i < a.rdata.size()) {
    size_t len = a.rdata[i++];
    if (i + len > a.rdata.size()) break;
    out.append(reinterpret_cast<const char*>(a.rdata.data()) + i, len);
    out += '\n';
    i += len;
  }
  return out;
}

const Answer* findAnswer(const Message& m, uint16_t type) {
  for (const auto& a : m.answers) {
    if (a.type == type) return &a;
  }
  return nullptr;
}

} // namespace

TEST_CASE("mdns: parseQuery reads a standard PTR query", "[server][mdns]") {
  DnsQuery q;
  REQUIRE(yinxia::server::parseQuery(makeQuery(0x1234, "_yinxia._tcp.local", 12), q));
  CHECK(q.id == 0x1234);
  REQUIRE(q.questions.size() == 1);
  CHECK(q.questions[0].name == "_yinxia._tcp.local");
  CHECK(q.questions[0].type == 12);
  // 应答、空问题、截断的都不是查询。
  std::vector<uint8_t> resp = makeQuery(1, "_yinxia._tcp.local", 12);
  resp[2] = 0x80;
  CHECK_FALSE(yinxia::server::parseQuery(resp, q));
  CHECK_FALSE(yinxia::server::parseQuery({}, q));
  CHECK_FALSE(yinxia::server::parseQuery({0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}, q));
  auto truncated = makeQuery(1, "_yinxia._tcp.local", 12);
  truncated.resize(truncated.size() - 2);
  CHECK_FALSE(yinxia::server::parseQuery(truncated, q));
}

TEST_CASE("mdns: a PTR question gets PTR + SRV + TXT + A back with the querier's id",
          "[server][mdns]") {
  const auto inst = sample();
  DnsQuery q;
  REQUIRE(yinxia::server::parseQuery(makeQuery(0xBEEF, "_yinxia._tcp.local", 12), q));
  auto wire = yinxia::server::buildResponse(q, inst, {"192.168.1.20", "10.0.0.5"});

  Message m;
  REQUIRE(parseMessage(wire, m));
  CHECK(m.id == 0xBEEF);
  CHECK((m.flags & 0x8000) != 0); // QR
  CHECK((m.flags & 0x0400) != 0); // AA
  REQUIRE(m.questions.size() == 1); // 回显问题
  CHECK(m.questions[0].first == "_yinxia._tcp.local");

  const auto* ptr = findAnswer(m, 12);
  REQUIRE(ptr != nullptr);
  CHECK(ptr->name == "_yinxia._tcp.local");
  CHECK(ptr->ttl == 4500);
  std::string ptrName;
  REQUIRE(readName(ptr->rdata, 0, ptrName) == ptr->rdata.size());
  CHECK(ptrName == "yinxiad-a1b2c3d4._yinxia._tcp.local");

  const auto* srv = findAnswer(m, 33);
  REQUIRE(srv != nullptr);
  CHECK(srv->name == "yinxiad-a1b2c3d4._yinxia._tcp.local");
  CHECK(srv->ttl == 120);
  REQUIRE(srv->rdata.size() >= 7);
  CHECK(((srv->rdata[4] << 8) | srv->rdata[5]) == 8720);
  std::string target;
  readName(srv->rdata, 6, target);
  CHECK(target == "yinxiad-a1b2c3d4.local");

  const auto* txt = findAnswer(m, 16);
  REQUIRE(txt != nullptr);
  const auto text = txtText(*txt);
  CHECK(text.find("name=客厅 NAS\n") != std::string::npos);
  CHECK(text.find("version=9.9.9\n") != std::string::npos);
  CHECK(text.find("port=8720\n") != std::string::npos);
  CHECK(text.find("tls=yes\n") != std::string::npos);
  CHECK(text.find("fp=" + inst.fingerprint + "\n") != std::string::npos);

  // 两张网卡两个 A 记录。
  size_t aCount = 0;
  for (const auto& a : m.answers) {
    if (a.type != 1) continue;
    ++aCount;
    CHECK(a.name == "yinxiad-a1b2c3d4.local");
    REQUIRE(a.rdata.size() == 4);
    CHECK(a.rdata[0] != 127);
  }
  CHECK(aCount == 2);
}

TEST_CASE("mdns: SRV / TXT / A questions about our instance are answered; others ignored",
          "[server][mdns]") {
  const auto inst = sample();
  DnsQuestion q;
  q.name = "yinxiad-a1b2c3d4._yinxia._tcp.local";
  q.type = 33;
  CHECK(yinxia::server::isOurQuestion(q, inst));
  q.name = "YINXIAD-A1B2C3D4._Yinxia._TCP.local"; // 大小写不敏感
  CHECK(yinxia::server::isOurQuestion(q, inst));
  q.name = "yinxiad-a1b2c3d4.local";
  q.type = 1;
  CHECK(yinxia::server::isOurQuestion(q, inst));
  q.name = "_other._tcp.local";
  CHECK_FALSE(yinxia::server::isOurQuestion(q, inst));
  q.name = "_yinxia._tcp.local";
  q.type = 1; // 问服务名的 A 记录：不答
  CHECK_FALSE(yinxia::server::isOurQuestion(q, inst));

  DnsQuery query;
  query.id = 7;
  DnsQuestion srvQ;
  srvQ.name = "yinxiad-a1b2c3d4._yinxia._tcp.local";
  srvQ.type = 33;
  query.questions.push_back(srvQ);
  Message m;
  REQUIRE(parseMessage(yinxia::server::buildResponse(query, inst, {"192.168.1.20"}), m));
  CHECK(findAnswer(m, 12) == nullptr); // 问 SRV 不带 PTR
  CHECK(findAnswer(m, 33) != nullptr);
  CHECK(findAnswer(m, 16) != nullptr);
  CHECK(findAnswer(m, 1) != nullptr);
}

TEST_CASE("mdns: the responder answers a multicast querier on this host", "[server][mdns]") {
  // 真实路径：客户端把查询发到 224.0.0.251:5353，应答器因为加入了组而收到一份，
  // 再单播答回客户端的临时端口。同一台机器上验证：发送方把出口接口设成第一张
  // 网卡并开多播回环。直接往 127.0.0.1:5353 发单播**不行**——Windows 上别的
  // mDNS 程序绑着同一个端口时单播只送其中一家（ChatGPT 就在抢）。
  auto inst = sample();
  inst.port = 8721;
  yinxia::server::MdnsResponder responder(inst);
  if (!responder.start()) {
    SKIP("UDP 5353 is taken on this machine; cannot exercise the socket path");
  }
  CHECK(responder.id() == "a1b2c3d4");
  const auto addrs = yinxia::server::localIPv4Addresses();
  if (addrs.empty()) {
    SKIP("no non-loopback IPv4 interface to send multicast from");
  }

#ifdef _WIN32
  WSADATA wsa{};
  REQUIRE(::WSAStartup(MAKEWORD(2, 2), &wsa) == 0);
#endif
  const int fd = static_cast<int>(::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP));
  REQUIRE(fd >= 0);
  const int loop = 1;
  ::setsockopt(fd, IPPROTO_IP, IP_MULTICAST_LOOP, reinterpret_cast<const char*>(&loop), sizeof(loop));
  in_addr outIf{};
  ::inet_pton(AF_INET, addrs.front().c_str(), &outIf);
  ::setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, reinterpret_cast<const char*>(&outIf), sizeof(outIf));
  timeval tv{};
  ::setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char*>(&tv), sizeof(tv));
  sockaddr_in dst{};
  dst.sin_family = AF_INET;
  dst.sin_addr.s_addr = htonl(0xE00000FB); // 224.0.0.251
  dst.sin_port = htons(5353);
  const auto query = makeQuery(0x4242, "_yinxia._tcp.local", 12);

  Message m;
  bool got = false;
  // 应答器的线程刚起、CI 机器又忙：按总时限重发（每 200ms 一发），而不是数次数；
  // recv 的错误（Windows 上偶发的 WSAECONNRESET）当作没收到继续等。
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
  auto nextSend = std::chrono::steady_clock::now();
  while (!got && std::chrono::steady_clock::now() < deadline) {
    if (std::chrono::steady_clock::now() >= nextSend) {
      REQUIRE(::sendto(fd, reinterpret_cast<const char*>(query.data()),
                       static_cast<int>(query.size()), 0, reinterpret_cast<sockaddr*>(&dst),
                       sizeof(dst)) == static_cast<int>(query.size()));
      nextSend = std::chrono::steady_clock::now() + std::chrono::milliseconds(200);
    }
    fd_set set;
    FD_ZERO(&set);
    FD_SET(fd, &set);
    timeval tv{};
    tv.tv_usec = 200 * 1000;
#ifdef _WIN32
    const int ready = ::select(0, &set, nullptr, nullptr, &tv);
#else
    const int ready = ::select(fd + 1, &set, nullptr, nullptr, &tv);
#endif
    if (ready <= 0) continue;
    std::vector<uint8_t> buf(1500);
    const ssize_t n =
        ::recvfrom(fd, reinterpret_cast<char*>(buf.data()), static_cast<int>(buf.size()), 0,
                   nullptr, nullptr);
    if (n <= 0) continue;
    buf.resize(static_cast<size_t>(n));
    got = parseMessage(buf, m) && m.id == 0x4242;
  }
#ifdef _WIN32
  ::closesocket(fd);
  ::WSACleanup();
#else
  ::close(fd);
#endif
  REQUIRE(got);
  CHECK(findAnswer(m, 12) != nullptr);
  const auto* srv = findAnswer(m, 33);
  REQUIRE(srv != nullptr);
  CHECK(((srv->rdata[4] << 8) | srv->rdata[5]) == 8721);
}

TEST_CASE("mdns: localIPv4Addresses skips loopback and yields dotted quads", "[server][mdns]") {
  const auto addrs = yinxia::server::localIPv4Addresses();
  for (const auto& a : addrs) {
    CHECK(a != "127.0.0.1");
    CHECK(a.rfind("127.") != 0);
    in_addr parsed{};
    CHECK(::inet_pton(AF_INET, a.c_str(), &parsed) == 1);
  }
  // CI / 开发机至少有一张网卡；真没有也不算错，只记一下。
  if (addrs.empty()) WARN("no non-loopback IPv4 addresses on this machine");
}
