#pragma once
#include <cstdint>
#include <filesystem>
#include <optional>
#include <string>

namespace yinxia::meta {

// design.md §6.5 "完成后：TagLib 写入完整标签 + 内嵌封面" 的那一半。
//
// 和 `tag_reader` 对称：上层（download_manager）只认下面这个结构，不 include
// 任何 TagLib 头文件，所以 TagLib 没 vendor 的构建里下载链路照样编得过、跑得
// 通，只是写标签这一步变成空操作。
//
// 为什么下载完还要写一遍标签：曲源 API 返回的元数据才是用户在搜索结果里看到
// 的那一行，而服务器上那个 mp3 的 ID3 经常是空的、或者带着上传者自己的一套
// 写法。不写的话，入库之后库里显示的名字和用户刚才点的那首对不上——"我下的
// 歌去哪了"。

/// 要写进文件的内容。
///
/// optional 的三种状态都有意义：
///   - 为空（nullopt）= 这一项不动；
///   - 有值且非空串 = 写成这个值；
///   - 有值但是空串 = 把文件里这一项**删掉**（曲源明确说"没有专辑"时用）。
///   数字项（音轨 / 碟号 / 年份）的「删掉」是 0——optional<int64> 表达不出第四种
///   状态，而 0 本来就不是合法的音轨号（FR-1.9 手动编辑用到）。
struct TagEdit {
  std::optional<std::string> title;
  std::optional<std::string> artist;
  std::optional<std::string> album;
  std::optional<std::string> albumArtist;
  std::optional<std::string> genre;
  std::optional<int64_t> trackNo;
  std::optional<int64_t> discNo;
  std::optional<int64_t> year;

  /// 内嵌封面的原始图片字节。空 = 不动现有封面。
  std::string coverBytes;
  /// `image/jpeg` 之类。空时按 `image/jpeg` 写——这个字段只是给读图的软件
  /// 的提示，真正决定格式的是 [coverBytes] 自己的魔数。
  std::string coverMime;

  /// false（默认）= **只补缺的**：文件里已经有非空值的项原样留着。
  /// true = 曲源说了算，统统覆盖。
  ///
  /// 默认取 false 是因为服务器上那个文件的标签来自上传者本人，通常比 API 的
  /// 摘要字段更细（比如带了作曲、录音年份）；API 只在文件里什么都没有时才
  /// 更可信。
  bool overwriteExisting = false;
};

/// TagLib 是否已经编进来。false 时 [writeTags] 永远返回 Unsupported。
bool tagWritingAvailable();

enum class WriteOutcome {
  Written,      ///< 文件被改写了
  Unchanged,    ///< 没有一项需要动（已经是想要的样子），文件没被碰过
  Unsupported,  ///< 这个构建没有 TagLib，或者这个容器不认标签
  Failed,       ///< 打不开 / 存盘失败，原因在 [WriteResult::errorMessage]
};

struct WriteResult {
  WriteOutcome outcome = WriteOutcome::Failed;
  std::string errorMessage;

  /// "文件现在是我们想要的样子"。注意 Unsupported **不**算——调用方得自己
  /// 决定那算不算问题（对下载器来说不算：文件本身是好的）。
  bool ok() const {
    return outcome == WriteOutcome::Written || outcome == WriteOutcome::Unchanged;
  }
};

/// 把 [edit] 写进 [file]。
///
/// 原地改写，**不做备份**：调用点是刚下完的新文件，写坏了重下即可；真要给
/// 用户的音乐库批量改标签时再考虑先复制一份。
///
/// 文件没被实际修改时返回 Unchanged 而不是 Written——TagLib 的 save() 会重写
/// 整个文件，能不写就不写（机械硬盘上一张专辑十几次无谓的重写是看得见的）。
WriteResult writeTags(const std::filesystem::path& file, const TagEdit& edit);

} // namespace yinxia::meta
