#pragma once

#include "util/json.h"
#include "yx/context.h"

namespace yinxia::core::ffi {
Json handleCachePut(CoreContext&, const Json&);
Json handleCacheTouch(CoreContext&, const Json&);
Json handleCacheRemove(CoreContext&, const Json&);
Json handleCacheList(CoreContext&, const Json&);
Json handleCacheStats(CoreContext&, const Json&);
Json handleCachePin(CoreContext&, const Json&);
Json handleCacheClearUnpinned(CoreContext&, const Json&);
Json handleCacheTrim(CoreContext&, const Json&);
}
