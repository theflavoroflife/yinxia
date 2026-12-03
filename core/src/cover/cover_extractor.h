#pragma once
#include <cstddef>
#include <filesystem>
#include <optional>
#include <string>
#include <string_view>
namespace TagLib { class FileRef; }

namespace yinxia::cover {

// design.md §14.5 `cover_extractor` / §6.2 的封面优先级：
//   内嵌（front cover）→ 同目录 cover.* / folder.* / album.* → 同专辑其他曲目 → 占位图
// 这个文件只负责前两级。后两级要查库、要知道"同专辑"是谁，属于 scan/ 和 handler 的
// 职责，放这里会把一个纯函数模块变成要连数据库的东西。

// 识别得出来的图片格式。这里只认**真的能当封面用**的几种：
// 上层要把它们交给 stb_image 解码缩略图，不在这个列表里的（tiff/svg/…）
// 与其存进缓存再在缩略图那一步失败，不如这一步就当没有封面。
enum class ImageFormat { Jpeg, Png, Webp, Gif, Bmp };

// 缓存文件名用的扩展名（不带点）与标准 MIME。
std::string_view extensionFor(ImageFormat fmt);
std::string_view mimeFor(ImageFormat fmt);

// 按魔数判断格式。**故意不看标签里声明的 mimeType**：真实世界的 ID3v2 APIC 里
// "image/jpg"、"JPG"、空字符串、甚至写着 png 实际是 jpeg 的都有，而魔数不会骗人。
// 声明值只在日志里有参考价值。
std::optional<ImageFormat> sniffImageFormat(std::string_view bytes);

enum class CoverSource { Embedded, Sidecar };

struct CoverImage {
  std::string bytes; // 原始图片字节，原样保存（缓存层负责去重和缩图）
  ImageFormat format = ImageFormat::Jpeg;
  CoverSource source = CoverSource::Embedded;
  // source == Sidecar 时是那个图片文件的路径；内嵌图为空。留着是为了日志
  // 和"为什么这首歌是这张封面"的排查。
  std::filesystem::path sidecarPath;
};

// 单张图片的字节数上限。超过就当没有封面：封面要全量读进内存、算 sha1、再解码成
// 位图（4000×4000 的 RGBA 就是 64MB），而扫描是多线程的，几个 worker 同时撞上
// 一张巨图就能把手机的内存打爆。32MB 对任何正常封面都绰绰有余。
inline constexpr std::size_t kMaxCoverBytes = 32u * 1024u * 1024u;

// TagLib 是否编进来了。false 时 extractEmbedded 恒返回 nullopt，但 findSidecar
// 照常工作——同目录找图片根本不需要 TagLib。
bool embeddedExtractionAvailable();

// 从音频文件里取内嵌封面。多张图时优先 "Front Cover"，没有就取第一张。
std::optional<CoverImage> extractEmbedded(const std::filesystem::path& audioFile);
std::optional<CoverImage> coverFromFileRef(const TagLib::FileRef& ref);

// 在音频文件所在目录找 cover.* / folder.* / album.*（大小写不敏感）。
// 同名不同扩展时按 jpg > jpeg > png > webp 的顺序挑，基名之间 cover > folder > album。
std::optional<CoverImage> findSidecar(const std::filesystem::path& audioFile);

// 按 §6.2 的前两级依次尝试。
std::optional<CoverImage> extract(const std::filesystem::path& audioFile);

} // namespace yinxia::cover
