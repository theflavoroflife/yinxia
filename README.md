# 本地音频批量转 MP3

把**本地已有的普通音频文件**（FLAC / WAV / APE / OGG / Opus / M4A / AAC / WMA / AIFF / WV / TTA / MP3）批量转成 MP3，保留目录结构、元数据和内嵌封面。

> 不处理加密容器（`.mflac` / `.mgg` / `.qmc*` 等），遇到会跳过并提示。

## 依赖

ffmpeg。当前机器已通过 pip 装好自带二进制：

```bash
pip install imageio-ffmpeg
```

脚本查找顺序：`--ffmpeg 参数` → 环境变量 `FFMPEG_BINARY` → `PATH` → `imageio-ffmpeg` 自带。

## 用法

```bash
# 默认：输出到同级 <源目录名>_mp3，320k CBR
python convert_to_mp3.py "D:\Music\待转换"

# 指定输出目录
python convert_to_mp3.py "D:\Music\待转换" -o "D:\Music\mp3"

# 先看会处理哪些文件
python convert_to_mp3.py "D:\Music\待转换" -o "D:\Music\mp3" --dry-run

# 256k 码率，8 线程
python convert_to_mp3.py "D:\Music" -o "D:\Music_mp3" -b 256k -j 8

# VBR 最高质量（≈320k，文件更小）
python convert_to_mp3.py "D:\Music" -o "D:\Music_mp3" --vbr

# 覆盖已存在的输出
python convert_to_mp3.py "D:\Music" -o "D:\Music_mp3" --overwrite
```

## 参数

| 参数 | 说明 | 默认 |
|---|---|---|
| `src` | 源目录，递归扫描 | 必填 |
| `-o, --out` | 输出目录 | `<源目录同级>/<源目录名>_mp3` |
| `-b, --bitrate` | CBR 码率 | `320k` |
| `--vbr` | VBR `-q:a 0`，优先于 `-b` | 关 |
| `-j, --jobs` | 并行数 | CPU 核数 / 2 |
| `--overwrite` | 覆盖已有输出 | 关 |
| `--reencode-mp3` | MP3 源也重编码（默认直接复制，避免二次损失） | 关 |
| `--ffmpeg` | 指定 ffmpeg 路径 | 自动查找 |
| `--dry-run` | 只列清单不转换 | 关 |

## 行为细节

- 递归保留相对目录结构：`Artist/Album/01.flac` → `Artist/Album/01.mp3`
- 元数据（标题/艺术家/专辑/音轨号）与内嵌封面原样带过去
- 目标已存在默认跳过，可安全中断后重跑
- 单个文件失败不影响其它文件，失败文件会打印 ffmpeg 错误，退出码为 1
- 已是 MP3 的源默认字节级复制，不重编码

## 测试

```bash
PYTHONIOENCODING=utf-8 python -m unittest tests.test_convert -v
```
