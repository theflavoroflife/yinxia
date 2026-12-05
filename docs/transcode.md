# 转码接口规范（v0.2）

> 本接口只在 **PC 端（Windows / macOS）** 实现，作为 App 内部能力与对外可调用的独立工具。
> 移动端（Android/iOS）不做转码，只播放。

- 日期：2026-11-24（v0.2 修订：2026-11-26，补充命名与文档交叉引用）
- 关联：`requirements.md`（FR-3.11 / FR-3.12 / FR-3.13、D8 命名）、`design.md`（§6.6 转码集成、§9 构建与分发）

---

## 1. 编码选型

只提供三种输出，覆盖 99% 的用途，避免用户面对一堆选项：

| 输出 | 编码器 | 默认参数 | 适用场景 |
|---|---|---|---|
| **FLAC**（默认） | `libFLAC` | 16bit / 保持原采样率 / 压缩级别 8 | 存档、无损下载、Walkman 等 Hi-Fi 设备 |
| **MP3** | `libmp3lame` | 320 kbps CBR（可选 VBR `-q:a 0`） | 兼容性兜底：车机、老设备、分享 |
| **AAC** | `aac` | 256 kbps，封装 `.m4a` | 体积更小的兼容格式（移动端/苹果生态） |

补充规则：

- 源本身是有损格式（mp3/aac/ogg）时，**不默认转 FLAC**——无损包装有损内容没有意义，只做直接复制或转 MP3。
- 采样率高于 48 kHz 且输出为 MP3/AAC 时，自动降到 48 kHz；FLAC 保留原采样率。
- 输出单文件超过 4 GB 时报错（Walkman 等设备的上限），而不是静默生成。
- OGG/Opus 不作为输出格式（兼容性差，且目标设备多不支持）；作为输入可以正常读取。

## 2. 命令行接口

可执行文件名：`yinxia-convert`（随 App 一起安装，也可单独拷走使用）。

```
yinxia-convert [选项] <输入路径...>
```

### 2.1 选项

| 选项 | 取值 | 默认 | 说明 |
|---|---|---|---|
| `-o, --out <dir>` | 目录 | `<输入目录同级>/<目录名>_<format>` | 输出目录 |
| `-f, --format <fmt>` | `flac` \| `mp3` \| `aac` | `flac` | 输出格式 |
| `-q, --quality <q>` | `320k` \| `256k` \| `192k` \| `vbr0` | `320k`（mp3）/ `256k`（aac） | 质量 |
| `--flac-level <n>` | 0–8 | `8` | FLAC 压缩级别 |
| `--sample-rate <hz>` | 整数 | 保持原值 | 重采样 |
| `--bit-depth <n>` | 16 \| 24 | 保持原值 | FLAC 位深 |
| `--structure <s>` | `flat` \| `artist-album` | `flat` | 输出目录结构 |
| `--preset <p>` | `standard` \| `walkman` \| `compat` | `standard` | 参数预设（见 2.2） |
| `--overwrite` | — | 关 | 覆盖已存在输出 |
| `--skip-existing` | — | 开 | 目标存在则跳过 |
| `-j, --jobs <n>` | 整数 | CPU/2 | 并行数 |
| `--dry-run` | — | 关 | 只输出计划，不写文件 |
| `--json` | — | 关 | 机器可读输出（NDJSON，见第 3 节） |
| `--ffmpeg <path>` | 路径 | 自动查找 | 指定 ffmpeg |
| `--version` / `--help` | — | — | 版本 / 帮助 |

输入路径可以是单文件、多个文件或目录（目录递归扫描）。

「自动查找」的顺序：`--ffmpeg` → 环境变量 `YINXIA_FFMPEG` → 当前可执行文件（App 的 `yinxia.exe` / CLI 本身）所在目录 → `PATH`。前两者给了就只认那一个，找不到即退出码 4，不回退——悄悄换成 PATH 里另一个版本的 ffmpeg 比直接报错更难查。`ffprobe` 一律取 ffmpeg 旁边那份；找不到不致命，但会在 stderr 和日志里各警告一次（不探测源格式时「已是目标格式就复制」整个失效，一律重编码）。

### 2.2 预设

| 预设 | 等价参数 | 用途 |
|---|---|---|
| `standard` | `--format flac --flac-level 8` | 默认存档 |
| `walkman` | `--format flac --bit-depth 16 --overwrite --structure artist-album` | 导出到 Sony Walkman（NW-WM1 系列），额外做：内嵌 JPEG 封面、ID3v2.3/Vorbis 标签、单文件 < 4 GB 校验 |
| `compat` | `--format mp3 --quality 320k` | 车机、老设备、分享 |

预设可被显式选项覆盖：`--preset walkman --quality vbr0` 中 `--quality` 生效（仅在有损输出时）。

### 2.3 退出码

| 码 | 含义 |
|---|---|
| 0 | 全部成功（或被跳过） |
| 1 | 部分失败（有文件转换失败，其余已完成） |
| 2 | 参数错误 |
| 3 | 输入路径不存在或不可读 |
| 4 | ffmpeg 未找到 |

## 3. 机器可读输出

`--json` 时输出 NDJSON（每行一个 JSON 对象），便于 App 或其他程序实时解析：

```json
{"type":"job","total":120,"out":"D:\\Music_mp3","format":"mp3","quality":"320k"}
{"type":"progress","done":37,"total":120,"file":"Artist/Album/01.flac"}
{"type":"done","file":"Artist/Album/01.flac","out":"Artist/Album/01.mp3","bytes":9876543,"ms":1420}
{"type":"skip","file":"b.flac","reason":"target_exists"}
{"type":"error","file":"c.flac","code":"decode_failed","message":"ffmpeg: Invalid data found"}
{"type":"summary","done":118,"skipped":1,"failed":1,"total":120,"elapsed_ms":184300}
```

字段约定：

- `type`：`job` / `progress` / `done` / `skip` / `error` / `summary`
- `file` 一律使用相对输入根目录的路径，便于 UI 直接显示
- `error.code` 取固定枚举：`decode_failed` / `unsupported_format` / `write_failed` / `too_large` / `drm_protected` / `internal`
- 进程结束前必须输出且仅输出一条 `summary`

## 4. 作为 App 内部接口

App 的"转换为 MP3"按钮与"导出到 Walkman"按钮不直接调用 ffmpeg，而是调用本 CLI（`--json` 模式），解析 NDJSON 驱动进度条和失败列表。这样：

- 转码逻辑只有一份，CLI 与 GUI 行为一致
- 用户也可以在终端里批量跑，或在脚本里调用
- 后续换实现（例如核心 C++ 库直接调用 libavcodec）不影响 UI 契约

内部调用示例（Dart 侧伪代码）：

```dart
final p = await Process.start('yinxia-convert', [
  '--json', '--preset', 'walkman',
  '-o', targetDir, ...selectedPaths,
]);
p.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(handleEvent);
```

> **落地注（2026-11-30）**：App 侧实际没走「拉起 CLI 子进程」这条路，改成了**进程内 FFI 调用**（`transcode.start` / `cancel` / `list`，取舍见 design.md §6.6/§15.6）——同一份核心转码代码，少一层进程监管；本节描述的 CLI 仍是独立工具与行为基准，第 2–5 节的契约对两条路径同样成立。App 对话框（design.md §7）的持久化细节：上次选的格式/质量写回 config.json §8.2（`transcode.format` / `transcode.quality`，下次打开对话框作为默认值）；ffmpeg 路径由 config.json `transcode.ffmpeg` + `transcodeFfmpegPathProvider` 注入，没配就走 §2.1 的自动查找。

## 5. 行为细节

- **递归保留目录结构**（`--structure flat` 时只保留文件名，冲突时自动加 ` (2)` 后缀）
- **元数据与封面原样保留**；封面不存在时不生成。例外：`walkman` 预设下非 JPEG 封面（PNG 等）重编为 JPEG——Walkman 只显示 JPEG 封面
- **目标已存在默认跳过**，可安全中断后重跑
- **单文件失败不影响其他文件**，最终退出码反映是否有失败
- **加密容器（`.mflac` / `.mgg` / `.qmc*`）** 在本规范的常规转码链路中判为 `drm_protected` 并跳过。Windows 音匣另有「设置 → 转码 → 导入 MFLAC…」，使用 x64 发布包自带的 Unlock Music CLI 和配套组件离线输出 FLAC。操作与默认值见 [设计 §6.6](design.md#66-转码集成)。
- **已是目标格式且参数一致**时直接复制，不重编码
- 所有路径支持中文与空格；Windows 下长路径（>260 字符）使用 `\\?\` 前缀处理

## 6. 与现有实现的关系

仓库里已有的 `convert_to_mp3.py` 是本接口的参考实现（18 个测试覆盖：递归、增量跳过、元数据、封面、失败隔离、dry-run）。C++ 版本按第 2–5 节的契约重写，测试用例直接迁移，保证行为等价。

## 7. 验收标准

1. `yinxia-convert --preset walkman -o X "D:\Music\Album"` 产出的文件能在 NW-WM1AM2 上播放，显示封面与正确标签，文件名与目录结构为 `artist-album`。
2. 120 首混合格式（flac/mp3/wav/m4a）一次转换，成功数与 `summary.done` 一致，失败项有明确 `error.code`。
3. 中断后重跑，只处理未完成的文件。
4. `--json` 输出可被逐行解析，不出现非 JSON 行。
5. 对 `.mflac` 文件返回 `drm_protected`，不产生输出文件。
