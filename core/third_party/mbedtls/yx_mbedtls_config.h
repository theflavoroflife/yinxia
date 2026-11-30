/* 音匣对 Mbed TLS 默认配置的增补（MBEDTLS_USER_CONFIG_FILE，见
 * core/CMakeLists.txt 的 yx_mbedtls 段）。
 *
 * 下载队列 3 条并发（design.md §4.5），每条一个 curl easy handle，各自在
 * 自己的线程上握手——PSA 的全局密钥槽和 RNG 是共享的，不开线程支持就是
 * 数据竞争。curl 的 mbedtls 后端自己也只在 MBEDTLS_THREADING_C 下加锁。
 */
#define MBEDTLS_THREADING_C
#define MBEDTLS_THREADING_PTHREAD
