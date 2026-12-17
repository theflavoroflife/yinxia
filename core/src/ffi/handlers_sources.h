#pragma once

#include "util/json.h"
#include "yx/context.h"

namespace yinxia::core::ffi {
Json handleAccounts(CoreContext&, const Json&);
Json handleAccountUpsert(CoreContext&, const Json&);
Json handleAccountRemove(CoreContext&, const Json&);
Json addRemoteRoot(CoreContext&, const Json&);
Json handleRootUpdate(CoreContext&, const Json&);
Json handleRemoteImportCatalog(CoreContext&, const Json&);
}
