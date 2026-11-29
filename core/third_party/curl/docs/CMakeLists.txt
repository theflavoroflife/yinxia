# Vendored snapshot：上游的文档/手册页子树已整体裁掉（见 ../CURL_VERSION.txt）。
# 这个空壳只是让根 CMakeLists 的 add_subdirectory(docs) 在装了 Perl 的机器上
# 仍然成立——真正的开关（BUILD_LIBCURL_DOCS / BUILD_MISC_DOCS / BUILD_CURL_EXE）
# 都由 core/CMakeLists.txt 关掉了，这里什么都不做。
