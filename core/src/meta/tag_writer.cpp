#include "meta/tag_writer.h"

#ifndef YINXIA_NO_TAGLIB
#include <taglib/fileref.h>
#include <taglib/tbytevector.h>
#include <taglib/tfile.h>
#include <taglib/tpropertymap.h>
#include <taglib/tstring.h>
#include <taglib/tstringlist.h>
#include <taglib/tvariant.h>
#endif

#include <string>

#include "util/paths.h"

namespace yinxia::meta {

#ifdef YINXIA_NO_TAGLIB

bool tagWritingAvailable() { return false; }

WriteResult writeTags(const std::filesystem::path&, const TagEdit&) {
  // 和 readTags 一样不抛异常：下载链路要能在没有 TagLib 的构建里跑完，
  // 文件照样落盘、照样入库，只是库里的标题走文件名兜底。
  WriteResult result;
  result.outcome = WriteOutcome::Unsupported;
  result.errorMessage = "这个构建没有链接 TagLib，写不了标签";
  return result;
}

#else

namespace {

// 这一项在文件里已经有内容了。注意"键存在但值是空串"要算作没有——
// 不少写标签的软件会留下一堆空的 ID3 帧。
bool hasValue(const TagLib::PropertyMap& props, const char* key) {
  auto it = props.find(key);
  return it != props.end() && !it->second.isEmpty() && !it->second.front().isEmpty();
}

} // namespace

bool tagWritingAvailable() { return true; }

WriteResult writeTags(const std::filesystem::path& file, const TagEdit& edit) {
  WriteResult result;

  // Windows 上 path::c_str() 是 wchar_t*，TagLib::FileName 有对应的构造，
  // 中文路径不用再转一次 UTF-8（和 tag_reader 一样）。走长路径形式：
  // 下载落盘的 `<艺术家>/<专辑>/<标题>` 三段很容易超 MAX_PATH，而 TagLib 2.x
  // 的文件层是 CreateFileW，`\\?\` 前缀原样通过。错误消息里仍用原始形式。
  TagLib::FileRef ref(util::win32Extended(file).c_str());
  if (ref.isNull() || ref.file() == nullptr) {
    result.outcome = WriteOutcome::Unsupported;
    result.errorMessage = "TagLib 认不出这个文件：" + file.string();
    return result;
  }

  TagLib::PropertyMap props = ref.file()->properties();
  bool textDirty = false;
  bool coverDirty = false;

  auto setText = [&](const char* key, const std::optional<std::string>& value) {
    if (!value) return;                                       // 不动
    if (!edit.overwriteExisting && hasValue(props, key)) return;
    if (value->empty()) {                                     // 明确要求清掉
      if (props.contains(key)) {
        props.erase(key);
        textDirty = true;
      }
      return;
    }
    const TagLib::String next(*value, TagLib::String::UTF8);
    auto it = props.find(key);
    // 已经就是这个值时什么都不做——否则每下一首都会触发一次整文件重写。
    if (it != props.end() && it->second.size() == 1 && it->second.front() == next) return;
    props.replace(key, TagLib::StringList(next));
    textDirty = true;
  };

  auto setNumber = [&](const char* key, const std::optional<int64_t>& value) {
    if (!value) return;
    // 0 = 清掉（手动编辑把音轨号删掉，TagEdit 的注释）。
    if (*value <= 0) {
      setText(key, std::string());
      return;
    }
    setText(key, std::to_string(*value));
  };

  setText("TITLE", edit.title);
  setText("ARTIST", edit.artist);
  setText("ALBUM", edit.album);
  setText("ALBUMARTIST", edit.albumArtist);
  setText("GENRE", edit.genre);
  setNumber("TRACKNUMBER", edit.trackNo);
  setNumber("DISCNUMBER", edit.discNo);
  // readTags 读的是 DATE（年份从中取前四位），所以写也写 DATE。
  setNumber("DATE", edit.year);

  if (!edit.coverBytes.empty()) {
    // 和 cover_extractor 一样走 TagLib 2.x 的 complexProperties("PICTURE")：
    // ID3v2 APIC / FLAC 的 METADATA_BLOCK_PICTURE / MP4 covr 都归一化到这里，
    // 不用按容器分支写五份。
    const bool hasCover = !ref.file()->complexProperties("PICTURE").isEmpty();
    if (edit.overwriteExisting || !hasCover) {
      TagLib::VariantMap picture;
      picture.insert("data",
                     TagLib::ByteVector(edit.coverBytes.data(),
                                        static_cast<unsigned int>(edit.coverBytes.size())));
      picture.insert("mimeType",
                     TagLib::String(edit.coverMime.empty() ? "image/jpeg" : edit.coverMime,
                                    TagLib::String::UTF8));
      picture.insert("pictureType", TagLib::String("Front Cover", TagLib::String::UTF8));
      picture.insert("description", TagLib::String("", TagLib::String::UTF8));
      // 返回 false = 这个容器压根放不下图（比如纯 ID3v1 的文件）。不算失败：
      // 文字标签该写还是要写，封面还有 §6.2 的 sidecar / 目录图兜底。
      if (ref.file()->setComplexProperties("PICTURE", {picture})) coverDirty = true;
    }
  }

  if (!textDirty && !coverDirty) {
    result.outcome = WriteOutcome::Unchanged;
    return result;
  }

  if (textDirty) {
    // 返回的是**没能写进去**的那些键（容器不支持）。不当错误处理：
    // 调用方要的是"尽量把能写的写上"，为一个 ALBUMARTIST 写不进去就把
    // 整次写标签判定为失败，只会让下载页上多出一堆没人看得懂的红字。
    (void)ref.file()->setProperties(props);
  }

  if (!ref.save()) {
    result.outcome = WriteOutcome::Failed;
    result.errorMessage = "标签写回失败（文件被占用或只读？）：" + file.string();
    return result;
  }

  result.outcome = WriteOutcome::Written;
  return result;
}

#endif // YINXIA_NO_TAGLIB

} // namespace yinxia::meta
