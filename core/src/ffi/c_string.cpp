#include "c_string.h"

#include <cstdlib>
#include <cstring>

namespace yinxia::core::ffi {

char* dupCString(const std::string& s) {
  char* buf = static_cast<char*>(std::malloc(s.size() + 1));
  if (buf) std::memcpy(buf, s.c_str(), s.size() + 1);
  return buf;
}

} // namespace yinxia::core::ffi
