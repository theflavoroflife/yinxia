// stb 的单头文件库需要恰好一个翻译单元定义 *_IMPLEMENTATION。放在 third_party/
// 下而不是 src/ 下，是为了让它编成独立的 stb target：core 自己的源码将来要开
// -Wall -Wextra，而 60 多万行第三方代码的警告不该混进来。
//
// 只开我们真正会遇到的解码器（design.md §6.2 的封面来源：内嵌图 + 同目录图片）。
// 关掉 PSD/TGA/HDR/PIC/PNM 不是为了省那几 KB，而是缩小攻击面：喂进来的是用户
// 音乐文件里的任意字节，少一个解析器就少一类洞（见 STB_VERSION.txt 的安全提示）。
#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_JPEG
#define STBI_ONLY_PNG
#define STBI_ONLY_BMP
#define STBI_ONLY_GIF
#define STBI_NO_STDIO   // 字节都已经在内存里了，不需要它开文件
#define STBI_NO_FAILURE_STRINGS
#include "stb_image.h"

#define STB_IMAGE_WRITE_IMPLEMENTATION
#define STBI_WRITE_NO_STDIO // 自己控制写盘（临时文件 + rename），见 cover_cache
#include "stb_image_write.h"

#define STB_IMAGE_RESIZE_IMPLEMENTATION
#include "stb_image_resize2.h"
