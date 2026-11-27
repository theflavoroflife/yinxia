"""convert_to_mp3.py 的测试。用真实 ffmpeg 生成样本文件，端到端验证输出。"""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

import convert_to_mp3 as c


def ff() -> str:
    return c.find_ffmpeg()


def probe(path: Path) -> dict:
    """用 ffmpeg -i 读取流信息（imageio 版不带 ffprobe）。"""
    proc = subprocess.run(
        [ff(), "-hide_banner", "-i", str(path)],
        capture_output=True, text=True, encoding="utf-8", errors="replace",
    )
    return {"stderr": proc.stderr}


def make_tone(path: Path, fmt: str, extra: list[str] | None = None, meta: dict | None = None) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    cmd = [ff(), "-hide_banner", "-loglevel", "error", "-y",
           "-f", "lavfi", "-i", "sine=frequency=440:duration=1:sample_rate=44100"]
    for k, v in (meta or {}).items():
        cmd += ["-metadata", f"{k}={v}"]
    cmd += (extra or [])
    cmd += [str(path)]
    subprocess.run(cmd, check=True, capture_output=True)
    return path


class TestFindFfmpeg(unittest.TestCase):
    def test_finds_binary(self):
        self.assertTrue(Path(ff()).exists())

    def test_missing_explicit_path_raises(self):
        with self.assertRaises(FileNotFoundError):
            c.find_ffmpeg("C:/definitely/not/here/ffmpeg.exe")


class TestCollectJobs(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.src = self.tmp / "src"
        self.dst = self.tmp / "out"
        (self.src / "sub").mkdir(parents=True)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_recursive_scan_and_suffix(self):
        (self.src / "a.flac").write_bytes(b"x")
        (self.src / "sub" / "b.wav").write_bytes(b"x")
        (self.src / "note.txt").write_bytes(b"x")
        jobs, enc = c.collect_jobs(self.src, self.dst, overwrite=False)
        self.assertEqual(enc, [])
        self.assertEqual(len(jobs), 2)
        pairs = {(j.src.name, j.dst.relative_to(self.dst).as_posix()) for j in jobs}
        self.assertEqual(pairs, {("a.flac", "a.mp3"), ("b.wav", "sub/b.mp3")})

    def test_encrypted_files_flagged_not_converted(self):
        (self.src / "song.mflac").write_bytes(b"x")
        (self.src / "song2.mgg").write_bytes(b"x")
        jobs, enc = c.collect_jobs(self.src, self.dst, overwrite=False)
        self.assertEqual(len(jobs), 0)
        self.assertEqual(len(enc), 2)

    def test_existing_output_skipped(self):
        (self.src / "a.flac").write_bytes(b"x")
        self.dst.mkdir()
        (self.dst / "a.mp3").write_bytes(b"x")
        jobs, _ = c.collect_jobs(self.src, self.dst, overwrite=False)
        self.assertEqual(jobs[0].status, "skipped")

        jobs, _ = c.collect_jobs(self.src, self.dst, overwrite=True)
        self.assertEqual(jobs[0].status, "pending")

    def test_src_equal_dst_ignored(self):
        self.src.mkdir(parents=True, exist_ok=True)
        (self.src / "a.mp3").write_bytes(b"x")
        jobs, _ = c.collect_jobs(self.src, self.src, overwrite=True)
        self.assertEqual(jobs, [])


class TestEndToEnd(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.src = self.tmp / "src"
        self.src.mkdir()
        self.out = self.tmp / "out"

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_flac_to_mp3_with_metadata(self):
        f = make_tone(self.src / "song.flac", "flac",
                      meta={"title": "测试歌曲", "artist": "某歌手", "album": "某专辑"})
        rc = c.main([str(self.src), "-o", str(self.out), "-b", "320k"])
        self.assertEqual(rc, 0)
        dst = self.out / "song.mp3"
        self.assertTrue(dst.exists())
        info = probe(dst)["stderr"]
        self.assertIn("Audio: mp3", info)
        self.assertIn("320 kb/s", info)

        md = subprocess.run([ff(), "-hide_banner", "-i", str(dst), "-f", "ffmetadata", "-"],
                            capture_output=True, text=True, encoding="utf-8", errors="replace").stdout
        self.assertIn("title=测试歌曲", md)
        self.assertIn("artist=某歌手", md)

    def test_vbr_mode(self):
        make_tone(self.src / "v.flac", "flac")
        rc = c.main([str(self.src), "-o", str(self.out), "--vbr"])
        self.assertEqual(rc, 0)
        self.assertIn("Audio: mp3", probe(self.out / "v.mp3")["stderr"])

    def test_mp3_source_copied_not_reencoded(self):
        f = make_tone(self.src / "orig.mp3", "mp3")
        rc = c.main([str(self.src), "-o", str(self.out)])
        self.assertEqual(rc, 0)
        self.assertEqual((self.out / "orig.mp3").read_bytes(), f.read_bytes())

    def test_mp3_reencode_flag(self):
        make_tone(self.src / "orig.mp3", "mp3")
        rc = c.main([str(self.src), "-o", str(self.out), "--reencode-mp3", "-b", "128k"])
        self.assertEqual(rc, 0)
        self.assertIn("128 kb/s", probe(self.out / "orig.mp3")["stderr"])

    def test_nested_structure_preserved(self):
        make_tone(self.src / "Artist" / "Album" / "01.flac", "flac")
        rc = c.main([str(self.src), "-o", str(self.out)])
        self.assertEqual(rc, 0)
        self.assertTrue((self.out / "Artist" / "Album" / "01.mp3").exists())

    def test_corrupt_file_reports_failure(self):
        (self.src / "bad.flac").write_bytes(b"not audio at all")
        make_tone(self.src / "good.flac", "flac")
        rc = c.main([str(self.src), "-o", str(self.out)])
        self.assertEqual(rc, 1)
        self.assertTrue((self.out / "good.mp3").exists())
        self.assertFalse((self.out / "bad.mp3").exists())

    def test_dry_run_creates_nothing(self):
        make_tone(self.src / "a.flac", "flac")
        rc = c.main([str(self.src), "-o", str(self.out), "--dry-run"])
        self.assertEqual(rc, 0)
        self.assertFalse(self.out.exists())

    def test_cover_art_preserved(self):
        cover = self.tmp / "cover.jpg"
        subprocess.run([ff(), "-hide_banner", "-loglevel", "error", "-y",
                        "-f", "lavfi", "-i", "color=c=red:s=200x200:d=1",
                        "-frames:v", "1", str(cover)], check=True)
        src = make_tone(self.src / "withcover.flac", "flac")
        tagged = self.tmp / "withcover_tagged.flac"
        subprocess.run([ff(), "-hide_banner", "-loglevel", "error", "-y",
                        "-i", str(src), "-i", str(cover),
                        "-map", "0:a", "-map", "1:v", "-c", "copy",
                        "-disposition:v", "attached_pic", str(tagged)], check=True)
        shutil.move(str(tagged), str(src))

        rc = c.main([str(self.src), "-o", str(self.out)])
        self.assertEqual(rc, 0)
        info = probe(self.out / "withcover.mp3")["stderr"]
        self.assertIn("Video:", info)
        self.assertIn("attached pic", info)

    def test_no_audio_files_exit_zero(self):
        (self.src / "readme.txt").write_text("hi")
        self.assertEqual(c.main([str(self.src), "-o", str(self.out)]), 0)

    def test_missing_src_exit_two(self):
        self.assertEqual(c.main([str(self.tmp / "nope"), "-o", str(self.out)]), 2)


class TestBuildCmd(unittest.TestCase):
    def test_cbr_flags(self):
        job = c.Job(Path("a.flac"), Path("a.mp3"))
        cmd = c.build_cmd("ffmpeg", job, "256k", False, False)
        self.assertIn("libmp3lame", cmd)
        self.assertIn("256k", cmd)
        self.assertNotIn("-q:a", cmd)

    def test_vbr_flags(self):
        job = c.Job(Path("a.flac"), Path("a.mp3"))
        cmd = c.build_cmd("ffmpeg", job, "256k", True, False)
        self.assertIn("-q:a", cmd)
        self.assertIn("0", cmd)

    def test_optional_cover_map(self):
        job = c.Job(Path("a.flac"), Path("a.mp3"))
        cmd = c.build_cmd("ffmpeg", job, "320k", False, False)
        self.assertIn("0:v?", cmd)
        self.assertIn("attached_pic", cmd)


if __name__ == "__main__":
    unittest.main(verbosity=2)
