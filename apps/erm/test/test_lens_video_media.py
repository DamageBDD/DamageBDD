"""Offline video media tests; generated local clips, no relay/network access."""
import hashlib
import errno
import importlib.util
import io
import os
import array
import math
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

MODULE_PATH = Path(__file__).resolve().parents[1] / "priv" / "lens_media.py"
spec = importlib.util.spec_from_file_location("lens_video_media", MODULE_PATH)
media = importlib.util.module_from_spec(spec)
spec.loader.exec_module(media)


class VideoHTTPTests(unittest.TestCase):
    def response(self, body=b"abc", headers=None, status=200, limit=100):
        headers = {"Content-Type": "video/mp4", **(headers or {})}
        class Response:
            def __init__(self):
                self.status = status
                self.stream = io.BytesIO(body)
            def getheader(self, name, default=None): return headers.get(name, default)
            def read(self, n): return self.stream.read(n)
        class Connection:
            closed = False
            def request(self, *args, **kwargs): pass
            def getresponse(self): return Response()
            def close(self): self.closed = True
        connection = Connection()
        with patch.object(media, "PinnedHTTPS", return_value=connection), \
             patch.object(media, "public_addresses", return_value=[None]):
            try:
                return media.fetch("https://example.com/clip.mp4", [],
                                   video_mime="video/mp4", max_bytes=limit)
            finally:
                self.assertTrue(connection.closed)

    def test_video_bytes(self): self.assertEqual(b"abc", self.response())
    def test_generic_binary_mime(self):
        self.assertEqual(b"abc", self.response(headers={"Content-Type": "application/octet-stream"}))
    def test_video_redirect_denied(self):
        with self.assertRaisesRegex(ValueError, "video_http_status_302"):
            self.response(status=302)
    def test_playlist_denied(self):
        with self.assertRaisesRegex(ValueError, "unsupported_media_type"):
            self.response(headers={"Content-Type": "application/vnd.apple.mpegurl"})
    def test_wrong_video_mime_denied(self):
        with self.assertRaisesRegex(ValueError, "unsupported_media_type"):
            self.response(headers={"Content-Type": "video/webm"})
    def test_declared_size_limit(self):
        with self.assertRaisesRegex(ValueError, "video_too_large"):
            self.response(headers={"Content-Length": "101"})
    def test_streamed_size_limit(self):
        with self.assertRaisesRegex(ValueError, "video_too_large"):
            self.response(body=b"a" * 101)
    def test_truncated(self):
        with self.assertRaisesRegex(ValueError, "truncated_video_body"):
            self.response(headers={"Content-Length": "10"})

    def test_storage_failures_have_a_private_systemic_code(self):
        for code in (errno.ENOSPC, errno.EACCES, errno.EROFS):
            with self.subTest(errno=code):
                exc = OSError(code, "cache failure with private details", "/private/cache/clip.mp4")
                self.assertEqual("local_storage_unavailable", media.public_error(exc))

    def test_connection_failure_is_not_a_storage_failure(self):
        exc = OSError(errno.ECONNRESET, "remote host with private URL token")
        self.assertEqual("image_decode_or_io_failed", media.public_error(exc))


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "ffmpeg/ffprobe required")
class VideoCacheTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.fixtures = tempfile.TemporaryDirectory()
        cls.data = {}
        cls.audio_data = {}
        for mime, extension, codec in (("video/mp4", "mp4", "libx264"),
                                        ("video/webm", "webm", "libvpx")):
            path = Path(cls.fixtures.name) / ("clip." + extension)
            subprocess.run([shutil.which("ffmpeg"), "-hide_banner", "-loglevel", "error",
                "-f", "lavfi", "-i", "color=c=blue:s=64x96:r=10:d=2", "-an",
                "-c:v", codec, "-threads", "1", "-metadata", "comment=private metadata",
                "-y", str(path)], check=True, timeout=15)
            cls.data[mime] = path.read_bytes()
            audio_path = Path(cls.fixtures.name) / ("audio-clip." + extension)
            subprocess.run([shutil.which("ffmpeg"), "-hide_banner", "-loglevel", "error",
                "-f", "lavfi", "-i", "color=c=blue:s=64x96:r=10:d=2",
                "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=2",
                "-c:v", codec, "-threads", "1", "-c:a",
                "aac" if mime == "video/mp4" else "libopus", "-shortest",
                "-y", str(audio_path)], check=True, timeout=15)
            cls.audio_data[mime] = audio_path.read_bytes()
        # Preserve the MP4 index, timestamps, codec headers and NAL lengths,
        # but damage H.264 slice payloads. Metadata probing and stream copying
        # still succeed; actual decoding must reject it.
        broken = bytearray(cls.data["video/mp4"])
        mdat = broken.index(b"mdat")
        end = mdat - 4 + int.from_bytes(broken[mdat - 4:mdat], "big")
        pos = mdat + 4
        while pos + 4 < end:
            size = int.from_bytes(broken[pos:pos + 4], "big")
            assert size > 0 and pos + 4 + size <= end
            if broken[pos + 4] & 31 in (1, 5):
                start = min(pos + 8, pos + 4 + size)
                broken[start:pos + 4 + size] = b"\xff" * (pos + 4 + size - start)
            pos += 4 + size
        cls.corrupt_data = bytes(broken)

    @classmethod
    def tearDownClass(cls): cls.fixtures.cleanup()

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name) / "cache"
        self.url = "https://example.com/clip.mp4"
        self.key = hashlib.sha256((self.url + "\0").encode()).hexdigest()

    def tearDown(self): self.temp.cleanup()

    def cached(self, mime="video/mp4", **kwargs):
        return media.cached_video(self.url, self.root, "", [], mime, **kwargs)

    def test_mp4_remux_and_cache_hit(self):
        with patch.object(media, "fetch", return_value=self.data["video/mp4"]) as fetch:
            first = self.cached()
            second = self.cached()
        self.assertEqual(first, second)
        self.assertEqual(1, fetch.call_count)
        self.assertEqual(self.key + ".mp4", first.name)
        self.assertEqual(0o600, first.stat().st_mode & 0o777)
        self.assertEqual(0o700, self.root.stat().st_mode & 0o777)
        self.assertNotIn(b"private metadata", first.read_bytes())
        self.assertFalse(list(self.root.glob(".lens-*")))

    def test_webm_remux(self):
        with patch.object(media, "fetch", return_value=self.data["video/webm"]):
            result = self.cached("video/webm")
        self.assertEqual(".webm", result.suffix)
        media.inspect_video(result, "video/webm", 180)
        self.assertNotIn(b"private metadata", result.read_bytes())

    def test_audio_survives_remux_and_cache_hit(self):
        # A video-only fixture cannot catch accidental audio removal. Decode
        # the resulting local files and measure real non-silent PCM samples.
        for mime in ("video/mp4", "video/webm"):
            with self.subTest(mime=mime), \
                 patch.object(media, "fetch", return_value=self.audio_data[mime]) as fetch:
                first = self.cached(mime)
                second = self.cached(mime)
                self.assertEqual(first, second)
                self.assertEqual(1, fetch.call_count)
                decoded = subprocess.run([shutil.which("ffmpeg"), "-nostdin",
                    "-hide_banner", "-loglevel", "error", "-i", str(second),
                    "-map", "0:a:0", "-ac", "1", "-ar", "16000",
                    "-f", "s16le", "pipe:1"],
                    capture_output=True, check=True, timeout=5)
                samples = array.array("h", decoded.stdout)
                if os.sys.byteorder != "little":
                    samples.byteswap()
                self.assertGreater(len(samples), 16000)
                rms = math.sqrt(sum(sample * sample for sample in samples) / len(samples))
                self.assertGreater(rms, 100, "cached clip must contain audible PCM")

    def test_duration_enforced_on_download(self):
        with patch.object(media, "fetch", return_value=self.data["video/mp4"]), \
             self.assertRaisesRegex(ValueError, "video_duration_limit"):
            self.cached(max_seconds=1)
        self.assertFalse(list(self.root.iterdir()))

    def test_duration_enforced_after_config_changes(self):
        with patch.object(media, "fetch", return_value=self.data["video/mp4"]) as fetch:
            self.cached()
            with self.assertRaisesRegex(ValueError, "video_duration_limit"):
                self.cached(max_seconds=1)
            self.assertEqual(2, fetch.call_count)

    def test_mismatched_container_rejected(self):
        with patch.object(media, "fetch", return_value=self.data["video/webm"]), \
             self.assertRaisesRegex(ValueError, "invalid_video"):
            self.cached()

    def test_playlist_disguised_as_video_rejected(self):
        with patch.object(media, "fetch", return_value=b"#EXTM3U\nhttp://127.0.0.1/secret"), \
             self.assertRaisesRegex(ValueError, "invalid_video"):
            self.cached()

    def test_corrupt_cache_refetched(self):
        self.root.mkdir()
        (self.root / (self.key + ".mp4")).write_bytes(b"bad")
        with patch.object(media, "fetch", return_value=self.data["video/mp4"]) as fetch:
            result = self.cached()
        fetch.assert_called_once()
        media.inspect_video(result, "video/mp4", 180)

    def test_header_valid_corrupt_payload_does_not_enter_cache(self):
        source = Path(self.temp.name) / "corrupt.mp4"
        source.write_bytes(self.corrupt_data)
        # Proves this is not the existing malformed-container rejection.
        media.inspect_video(source, "video/mp4", 180)
        with self.assertRaisesRegex(ValueError, "video_decode_failed"):
            media.preflight_video(source, "video/mp4")
        with patch.object(media, "fetch", return_value=self.corrupt_data), \
             self.assertRaisesRegex(ValueError, "video_decode_failed"):
            self.cached()
        self.assertFalse(list(self.root.iterdir()))

    def test_cache_hit_rechecks_actual_decoding(self):
        with patch.object(media, "fetch", return_value=self.data["video/mp4"]) as fetch:
            cached = self.cached()
            cached.write_bytes(self.corrupt_data)
            media.inspect_video(cached, "video/mp4", 180)
            restored = self.cached()
            self.assertEqual(2, fetch.call_count)
        self.assertEqual(cached, restored)
        media.preflight_video(restored, "video/mp4")

    def test_cache_local_validation_failure_preserves_bytes_without_refetch(self):
        with patch.object(media, "fetch", return_value=self.data["video/mp4"]):
            cached = self.cached()
        before = cached.read_bytes()
        for validation, code in (("preflight_video", "video_decode_timeout"),
                                 ("preflight_video", "ffmpeg_unavailable"),
                                 ("inspect_video", "ffprobe_unavailable")):
            with self.subTest(code=code), \
                 patch.object(media, validation, side_effect=ValueError(code)), \
                 patch.object(media, "fetch") as fetch, \
                 self.assertRaisesRegex(ValueError, code):
                self.cached()
            fetch.assert_not_called()
            self.assertEqual(before, cached.read_bytes())
            self.assertEqual([cached], list(self.root.iterdir()))

    def test_preflight_timeout_has_a_fixed_public_reason(self):
        with patch.object(media.subprocess, "run", side_effect=subprocess.TimeoutExpired(
                ["ffmpeg", "/private/path?token=secret"], 4)), \
             self.assertRaisesRegex(ValueError, "^video_decode_timeout$") as caught:
            media.preflight_video(Path("unused.mp4"), "video/mp4")
        self.assertEqual("video_decode_timeout", media.public_error(caught.exception))

    def test_hash_checked_before_remux(self):
        data = self.data["video/mp4"]
        with patch.object(media, "fetch", return_value=data):
            result = media.cached_video(self.url, self.root, hashlib.sha256(data).hexdigest(),
                                        [], "video/mp4")
        self.assertTrue(result.exists())
        with patch.object(media, "fetch", return_value=data), \
             self.assertRaisesRegex(ValueError, "image_hash_mismatch"):
            media.cached_video(self.url, self.root, "0" * 64, [], "video/mp4")

    def test_size_enforced_even_if_fetch_misbehaves(self):
        with patch.object(media, "fetch", return_value=b"a" * (1024 * 1024 + 1)), \
             self.assertRaisesRegex(ValueError, "video_too_large"):
            self.cached(max_bytes=1024 * 1024)

    def test_symlink_cache_denied(self):
        self.root.mkdir()
        source = Path(self.temp.name) / "outside.mp4"
        source.write_bytes(self.data["video/mp4"])
        (self.root / (self.key + ".mp4")).symlink_to(source)
        with self.assertRaisesRegex(ValueError, "unsafe_cache_entry"):
            self.cached()
        self.assertTrue(source.exists())

    def test_missing_tool_fails_before_download(self):
        with patch.object(media.shutil, "which", return_value=None), \
             patch.object(media, "fetch") as fetch, \
             self.assertRaisesRegex(ValueError, "ffprobe_unavailable"):
            self.cached()
        fetch.assert_not_called()

    def test_cache_budget_includes_video_and_images(self):
        self.root.mkdir()
        for n, ext in enumerate(("mp4", "webm", "png")):
            p = self.root / (f"{n:064x}." + ext)
            p.write_bytes(b"test"); os.utime(p, (n, n))
        keep = self.root / ("2".zfill(64) + ".png")
        unrelated = self.root / "saved.mp4"
        unrelated.write_bytes(b"preserve")
        with patch.object(media, "MAX_CACHE_FILES", 1):
            media.trim_cache(self.root, keep)
        self.assertEqual({keep, unrelated}, set(self.root.iterdir()))

    def test_child_budget_still_allows_video_probe(self):
        # Verify the subprocess limits used by the actual CLI, not just the
        # unrestricted unittest process. No media download is made here.
        source = Path(self.fixtures.name) / "clip.mp4"
        script = """import importlib.util, pathlib, sys
s = importlib.util.spec_from_file_location('media', sys.argv[1])
m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
m.set_resource_limits(m.MAX_VIDEO_BYTES, True)
m.inspect_video(pathlib.Path(sys.argv[2]), 'video/mp4', 180)
"""
        result = subprocess.run([os.sys.executable, "-c", script, str(MODULE_PATH), str(source)],
                                capture_output=True, timeout=10)
        self.assertEqual(0, result.returncode, result.stderr.decode())

    def test_cli_video_flow_under_process_budgets(self):
        # Exercise the same argument parsing, limits and output envelope as
        # Erlang's port. Only the HTTPS transport is replaced with local bytes.
        source = Path(self.fixtures.name) / "audio-clip.webm"
        script = """import importlib.util, pathlib, sys
s = importlib.util.spec_from_file_location('media', sys.argv[1])
m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
data = pathlib.Path(sys.argv[2]).read_bytes()
m.fetch = lambda *a, **kw: data
sys.argv = ['lens_media.py', 'https://example.com/clip.webm', '--cache', sys.argv[3],
            '--video', '--mime', 'video/webm', '--max-video-seconds', '180',
            '--max-video-bytes', '33554432']
sys.exit(m.main())
"""
        result = subprocess.run([os.sys.executable, "-c", script, str(MODULE_PATH),
                                 str(source), str(self.root)],
                                capture_output=True, timeout=15)
        self.assertEqual(0, result.returncode, result.stdout.decode() + result.stderr.decode())
        self.assertIn(b'"ok":', result.stdout)
        self.assertEqual(1, len(list(self.root.glob("*.webm"))))


if __name__ == "__main__": unittest.main()
