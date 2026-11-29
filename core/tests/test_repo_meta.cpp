#include <catch2/catch_test_macros.hpp>

#include "db/migrations.h"
#include "db/repo_meta.h"

using namespace yinxia::db;

namespace {

Database makeDb() {
  Database db = Database::open(":memory:");
  migrate(db);
  return db;
}

} // namespace

TEST_CASE("repo_meta: getMeta returns nullopt for an unknown key", "[repo_meta]") {
  auto db = makeDb();
  CHECK_FALSE(getMeta(db, "nope").has_value());
}

TEST_CASE("repo_meta: setMeta inserts then overwrites", "[repo_meta]") {
  auto db = makeDb();
  auto txn = db.begin();
  setMeta(db, "k", "v1");
  CHECK(getMeta(db, "k") == "v1");
  setMeta(db, "k", "v2");
  CHECK(getMeta(db, "k") == "v2");
  txn.commit();
}

TEST_CASE("repo_meta: ensureDeviceId is stable across calls", "[repo_meta]") {
  auto db = makeDb();
  auto txn = db.begin();
  auto first = ensureDeviceId(db);
  CHECK(first.size() == 36);
  CHECK(ensureDeviceId(db) == first);
  CHECK(getMeta(db, kMetaDeviceId) == first);
  txn.commit();
}

TEST_CASE("repo_meta: ensureDeviceId keeps a pre-seeded value", "[repo_meta]") {
  auto db = makeDb();
  auto txn = db.begin();
  setMeta(db, kMetaDeviceId, "seeded-device");
  CHECK(ensureDeviceId(db) == "seeded-device");
  txn.commit();
}
