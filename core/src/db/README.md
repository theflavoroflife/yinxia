按 docs/design.md §14.2 实现：connection.h/.cpp（SQLite 连接/迁移/WAL）、migrations/*.sql、fractional_index.h/.cpp（分数索引）、repo_tracks/repo_playlists/repo_favorites/repo_history/repo_downloads/repo_changelog。

约定：每个写操作必须在同一事务里同时写业务表和 change_log（§14.2 原文）。
