"""Regression cases for Git-free patch intake. No checkout is read or altered."""
import difflib
import hashlib
import unittest
from unittest.mock import Mock, patch

from ecai_patch_input import parse_patch

_EDIT = b"""diff --git a/apps/ecai/x b/apps/ecai/x
index 7898192..6178079 100644
--- a/apps/ecai/x
+++ b/apps/ecai/x
@@ -1 +1 @@
-a
+b
"""
_PLAIN = b"--- x\n+++ x\n@@ -1 +1 @@\n-a\n+b\n"
_MARK = b"\\ No newline at end of file\n"


class PatchInputTests(unittest.TestCase):
    def test_git_modify_add_delete(self):
        data = _EDIT + b"""diff --git a/y b/y
new file mode 100644
index 0000000..6178079
--- /dev/null
+++ b/y
@@ -0,0 +1 @@
+b
diff --git a/z b/z
deleted file mode 100644
index 7898192..0000000
--- a/z
+++ /dev/null
@@ -1 +0,0 @@
-a
"""
        base = {"apps/ecai/x": b"a\n", "z": b"a\n"}
        self.assertEqual(parse_patch(data, base.get), {
            "apps/ecai/x": (b"a\n", b"b\n"), "y": (None, b"b\n"), "z": (b"a\n", None)})

    def test_git_empty_add_and_delete(self):
        data = b"""diff --git a/y b/y
new file mode 100644
index 0000000..e69de29
diff --git a/z b/z
deleted file mode 100644
index e69de29..0000000
"""
        self.assertEqual(parse_patch(data, {"z": b""}.get), {"y": (None, b""), "z": (b"", None)})
        with self.assertRaises(ValueError):
            parse_patch(data, {"z": b"nonempty\n"}.get)

    def test_plain_paths_timestamp_and_crlf(self):
        data = (b"--- src/with space.erl\t2026-09-10 00:00:00.000 +1100\n"
                b"+++ src/with space.erl\t2026-10-10 00:00:00.000 +1100\n"
                b"@@ -1,2 +1,2 @@ hello() ->\n foo\r\n-a\r\n+b\r\n")
        base = {"src/with space.erl": b"foo\r\na\r\n"}
        self.assertEqual(parse_patch(data, base.get)["src/with space.erl"][1], b"foo\r\nb\r\n")

    def test_eof_markers(self):
        for old in (b"a", b"a\n"):
            for new in (b"b", b"b\n"):
                data = (_PLAIN.partition(b"-a\n")[0] + b"-a\n" + (_MARK if old == b"a" else b"")
                        + b"+b\n" + (_MARK if new == b"b" else b""))
                self.assertEqual(parse_patch(data, {"x": old}.get), {"x": (old, new)})
        data = b"--- a/x\n+++ b/x\n@@ -1,2 +1,2 @@\n-a\n+b\n last\n" + _MARK
        self.assertEqual(parse_patch(data, {"x": b"a\nlast"}.get)["x"][1], b"b\nlast")

    def test_erl_several_hunks(self):
        old = b"-module(x).\n-export([a/0]).\na() -> ok.\nb() -> ok.\nc() -> ok.\n"
        new = b"-module(x).\n-export([a/0, b/0]).\na() -> ok.\nb() -> ok.\nd() -> changed.\ne() -> ok.\n"
        for n in (0, 1, 3):
            data = b"".join(difflib.diff_bytes(difflib.unified_diff, old.splitlines(True),
                            new.splitlines(True), b"a/x.erl", b"b/x.erl", n=n))
            self.assertEqual(parse_patch(data, {"x.erl": old}.get), {"x.erl": (old, new)})

    def test_zero_width_before_middle_after(self):
        data = (b"--- x\n+++ x\n@@ -0,0 +1 @@\n+first\n@@ -2 +2,0 @@\n-b\n"
                b"@@ -3,0 +4 @@\n+last\n")
        old = b"a\nb\nc\n"
        self.assertEqual(parse_patch(data, {"x": old}.get)["x"][1], b"first\na\nc\nlast\n")

    def test_sha256_and_stale_unmentioned_bytes(self):
        def oid(blob):
            return hashlib.sha256(b"blob %d\x00" % len(blob) + blob).hexdigest().encode()
        old = b"a\ntail\n"
        new = b"b\ntail\n"
        data = _EDIT.replace(b"7898192..6178079", oid(old) + b".." + oid(new))
        self.assertEqual(parse_patch(data, {"apps/ecai/x": old}.get)["apps/ecai/x"][1], new)
        with self.assertRaisesRegex(ValueError, "blob IDs"):
            parse_patch(data, {"apps/ecai/x": b"a\nstale\n"}.get)

    def test_paths_checked_before_lookup(self):
        for path in (b"../bad", b"a/../bad", b".git/config", b".ecai/HEAD", b"/tmp/file",
                     b"dir//name", b"bad\tname", b"x\\bad", b'"x"', b"bad\xff"):
            with self.subTest(path=path):
                reader = Mock()
                with self.assertRaises(ValueError):
                    parse_patch(_PLAIN.replace(b"x\n", path + b"\n"), reader)
                reader.assert_not_called()

    def test_unsupported_metadata_rejected(self):
        for data in (_EDIT.replace(b"index ", b"old mode 100644\nnew mode 100755\nindex "),
                     _EDIT.replace(b"100644", b"120000"), _EDIT.replace(b"100644", b"160000"),
                     _EDIT.replace(b"+++ b/apps/ecai/x", b"+++ b/other"),
                     _EDIT.replace(b"--- a/", b"--- c/"),
                     b"diff --git a/x b/y\nrename from x\nrename to y\n",
                     b"diff --git a/x b/x\nnew file mode 100755\nindex 0000000..e69de29\n",
                     b"diff --git a/x b/x\nGIT binary patch\n",
                     _EDIT + b"diff --git a/x b/x\nBinary files a/x and b/x differ\n",
                     _PLAIN + _PLAIN, _PLAIN + _EDIT, _PLAIN + b"garbage\n", _EDIT + b"-- \n2.46\n"):
            with self.subTest(data=data), self.assertRaises(ValueError):
                parse_patch(data, lambda path: b"a\n")

    def test_stale_or_ambiguous_hunks(self):
        for data in (_PLAIN.replace(b"-a", b"-changed"), _PLAIN.replace(b"+1 ", b"+2 "),
                     _PLAIN.replace(b"-1 ", b"-0 "), _PLAIN.replace(b"+1 ", b"+1,2 "),
                     _PLAIN.replace(b"-1 ", b"-2 "), _PLAIN.replace(b"+b", b"+a"),
                     _PLAIN.replace(b"-a", b"-a\n" + _MARK.rstrip(b"\n")),
                     _PLAIN.replace(b"-a\n+b", b" a"), _PLAIN + b"@@ -1 +1 @@\n-a\n+c\n",
                     _PLAIN + _MARK + b"+c\n", _PLAIN + b"\x00", _PLAIN[:-1],
                     b"--- x\n+++ /dev/null\n@@ -1 +0,0 @@\n-a\n",
                     b"--- /dev/null\n+++ x\n@@ -0,0 +1 @@\n+oops\n",
                     b"--- x\n+++ x\n@@ -1,0 +2 @@\n+c\n" + _MARK):
            with self.subTest(data=data), self.assertRaises(ValueError):
                parse_patch(data, lambda path: b"a\nb\n")
        with self.assertRaises(ValueError):
            parse_patch(b"--- x\n+++ x\n@@ -1,0 +2 @@\n+c\n", {"x": b"a"}.get)
        with self.assertRaises(ValueError):
            parse_patch(_PLAIN, {}.get)

    def test_limits(self):
        with patch("ecai_patch_input.MAX_FILE", 2):
            with self.assertRaises(ValueError):
                parse_patch(_PLAIN.replace(b"+b", b"+bb"), {"x": b"a\n"}.get)
        with patch("ecai_patch_input.MAX_CAPSULE", 2):
            with self.assertRaises(ValueError):
                parse_patch(_PLAIN, {"x": b"a\n"}.get)


if __name__ == "__main__":
    unittest.main()
