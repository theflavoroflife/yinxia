#!/usr/bin/env python3
"""批量把本地音频文件转成 MP3。

用法:
    python convert_to_mp3.py <源目录> [-o <输出目录>] [选项]

只处理未加密的普通音频文件（flac/wav/ape/ogg/opus/m4a/aac/wma/aiff/mp3）。
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path

# 参与转换的输入格式
INPUT_EXTS = {
    ".flac", ".wav", ".ape", ".ogg", ".opus", ".m4a", ".aac",
    ".wma", ".aiff", ".aif", ".wv", ".tta", ".mp3",
}

# QQ音乐等流媒体客户端的加密容器，明确拒绝处理
ENCRYPTED_EXTS = {".mflac", ".mflac0", ".mgg", ".mgg1", ".mgg0", ".qmc0", ".qmc2", ".qmc3", ".qmcflac", ".qmcogg", ".tkm"}


@dataclass
class Job:
    src: Path
    dst: Path
    status: str = "pending"  # done | skipped | copied | failed
    detail: str = ""


@dataclass
class Report:
    jobs: list[Job] = field(default_factory=list)

    def counts(self) -> dict[str, int]:
        out: dict[str, int] = {}
        for j in self.jobs:
            out[j.status] = out.get(j.status, 0) + 1
        return out


def find_ffmpeg(explicit: str | None = None) -> str:
    """定位 ffmpeg 可执行文件：显式参数 > 环境变量 > PATH > imageio-ffmpeg 自带。"""
    if explicit:
        p = Path(explicit)
        if not p.exists():
            raise FileNotFoundError(f"指定的 ffmpeg 不存在: {explicit}")
        return str(p)

    env = os.environ.get("FFMPEG_BINARY")
    if env and Path(env).exists():
        return env

    found = shutil.which("ffmpeg")
    if found:
        return found

    try:
        import imageio_ffmpeg
        return imageio_ffmpeg.get_ffmpeg_exe()
    except Exception:
        pass

    raise FileNotFoundError(
        "找不到 ffmpeg。安装方式: pip install imageio-ffmpeg，"
        "或用 --ffmpeg 指定路径。"
    )


def collect_jobs(src_dir: Path, dst_dir: Path, overwrite: bool) -> tuple[list[Job], list[str]]:
    """扫描源目录，生成转换任务列表。返回 (任务, 被忽略的加密文件)。"""
    jobs: list[Job] = []
    encrypted: list[str] = []

    for path in sorted(src_dir.rglob("*")):
        if not path.is_file():
            continue
        ext = path.suffix.lower()
        if ext in ENCRYPTED_EXTS:
            encrypted.append(str(path))
            continue
        if ext not in INPUT_EXTS:
            continue

        rel = path.relative_to(src_dir).with_suffix(".mp3")
        dst = dst_dir / rel
        # 源文件本身就在输出目录里，跳过以免自我覆盖
        if path.resolve() == dst.resolve():
            continue
        if dst.exists() and not overwrite:
            jobs.append(Job(path, dst, status="skipped", detail="目标已存在"))
            continue
        jobs.append(Job(path, dst))

    return jobs, encrypted


def build_cmd(ffmpeg: str, job: Job, bitrate: str, vbr: bool, reencode_mp3: bool) -> list[str]:
    cmd = [ffmpeg, "-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-i", str(job.src)]

    copy_only = job.src.suffix.lower() == ".mp3" and not reencode_mp3
    if copy_only:
        cmd += ["-c", "copy"]
    else:
        cmd += ["-c:a", "libmp3lame"]
        cmd += ["-q:a", "0"] if vbr else ["-b:a", bitrate]

    # 保留元数据与内嵌封面
    cmd += [
        "-map", "0:a:0",
        "-map", "0:v?",
        "-c:v", "copy",
        "-disposition:v", "attached_pic",
        "-map_metadata", "0",
        "-id3v2_version", "3",
        "-write_xing", "0",
        str(job.dst),
    ]
    return cmd


def run_job(ffmpeg: str, job: Job, bitrate: str, vbr: bool, reencode_mp3: bool) -> Job:
    job.dst.parent.mkdir(parents=True, exist_ok=True)
    if job.src.suffix.lower() == ".mp3" and not reencode_mp3:
        # 无损拷贝，避免二次编码损失
        try:
            shutil.copy2(job.src, job.dst)
            job.status, job.detail = "copied", "已是 MP3，直接复制"
        except OSError as e:
            job.status, job.detail = "failed", str(e)
        return job

    cmd = build_cmd(ffmpeg, job, bitrate, vbr, reencode_mp3)
    proc = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
    if proc.returncode == 0 and job.dst.exists():
        job.status = "done"
    else:
        job.status = "failed"
        job.detail = (proc.stderr or "ffmpeg 失败").strip()[:500]
        if job.dst.exists():
            job.dst.unlink(missing_ok=True)
    return job


def human(path: Path) -> str:
    return str(path)


def _ensure_utf8_console() -> None:
    """Windows 中文控制台在重定向/GBK 下可能编码失败，尽量切到 UTF-8。"""
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, ValueError):
            pass


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="批量把本地音频转成 MP3")
    ap.add_argument("src", help="源目录（递归扫描）")
    ap.add_argument("-o", "--out", help="输出目录，默认与源目录同级: <src>_mp3")
    ap.add_argument("-b", "--bitrate", default="320k", help="CBR 码率，默认 320k")
    ap.add_argument("--vbr", action="store_true", help="使用 VBR (libmp3lame -q:a 0)，优先于 --bitrate")
    ap.add_argument("-j", "--jobs", type=int, default=max(1, (os.cpu_count() or 2) // 2), help="并行任务数")
    ap.add_argument("--overwrite", action="store_true", help="覆盖已存在的输出文件")
    ap.add_argument("--reencode-mp3", action="store_true", help="对 MP3 源文件也重新编码（默认直接复制）")
    ap.add_argument("--ffmpeg", help="ffmpeg 可执行文件路径")
    ap.add_argument("--dry-run", action="store_true", help="只列出将要处理的文件，不实际转换")
    args = ap.parse_args(argv)

    _ensure_utf8_console()

    src_dir = Path(args.src).expanduser()
    if not src_dir.is_dir():
        print(f"源目录不存在: {src_dir}", file=sys.stderr)
        return 2

    dst_dir = Path(args.out).expanduser() if args.out else src_dir.parent / f"{src_dir.name}_mp3"

    jobs, encrypted = collect_jobs(src_dir, dst_dir, args.overwrite)

    if encrypted:
        print(f"[提示] 发现 {len(encrypted)} 个加密文件（QQ音乐等 DRM 容器），不会处理。", file=sys.stderr)

    if not jobs:
        print("没有找到可转换的音频文件。")
        return 0

    if args.dry_run:
        for j in jobs:
            print(f"{j.status:8} {human(j.src)} -> {human(j.dst)}")
        print(f"\n共 {len(jobs)} 个文件。")
        return 0

    ffmpeg = find_ffmpeg(args.ffmpeg)
    todo = [j for j in jobs if j.status == "pending"]

    print(f"源目录  : {src_dir}")
    print(f"输出目录: {dst_dir}")
    print(f"待处理  : {len(todo)} 个（跳过已存在: {len(jobs) - len(todo)} 个）")

    report = Report([j for j in jobs if j.status != "pending"])
    with ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
        futures = [pool.submit(run_job, ffmpeg, j, args.bitrate, args.vbr, args.reencode_mp3) for j in todo]
        for i, fut in enumerate(futures, 1):
            j = fut.result()
            report.jobs.append(j)
            if j.status == "failed":
                print(f"[{i}/{len(todo)}] 失败: {human(j.src)}")
                print(f"    {j.detail}")
            else:
                print(f"[{i}/{len(todo)}] {j.status}: {human(j.src)}")

    c = report.counts()
    print("\n完成")
    for k in ("done", "copied", "skipped", "failed"):
        if k in c:
            print(f"  {k}: {c[k]}")
    print(f"  输出: {dst_dir}")
    return 1 if c.get("failed") else 0


if __name__ == "__main__":
    sys.exit(main())
