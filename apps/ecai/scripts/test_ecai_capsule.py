"""Run with python3 -m unittest discover -s apps/ecai/scripts -p test_ecai_capsule.py"""
import base64
import hashlib
import json
import unittest
from unittest import mock

import ecai_capsule as codec


def make(**overrides):
    args = dict(project="DamageBDD", target="feature/billing", feature="Migrate café billing",
                base_root="a" * 64,
                changes={"src/module.erl": (b"old", b"new"), "empty": (None, b""),
                         "binary": (bytes(range(256)), None)},
                reads={"config": None, "src/module.erl": codec.digest(b"old")},
                requires=["c" * 64, "b" * 64])
    return codec.encode(**{**args, **overrides})


def rehash(data):
    """Construct a capsule that passes the digest check but has arbitrary contents."""
    data.pop("id", None)
    canonical = json.dumps(data, sort_keys=True, ensure_ascii=False, separators=(",", ":"))
    data["id"] = hashlib.sha256(canonical.encode()).hexdigest()
    return json.dumps(data).encode()


class CapsuleTests(unittest.TestCase):
    def test_roundtrip_and_identity(self):
        wire = make()
        capsule = codec.decode(wire)
        self.assertEqual(capsule["changes"]["binary"], (bytes(range(256)), None))
        self.assertEqual(capsule["changes"]["empty"], (None, b""))
        self.assertEqual(capsule["changes"]["src/module.erl"], (b"old", b"new"))
        self.assertEqual(capsule["feature"], "Migrate café billing")
        self.assertEqual(capsule["requires"], ["b" * 64, "c" * 64])
        self.assertEqual(capsule.pop("id"), json.loads(rehash(json.loads(wire)))["id"])
        capsule["changes"] = dict(reversed(list(capsule["changes"].items())))
        capsule["reads"] = dict(reversed(list(capsule["reads"].items())))
        self.assertEqual(codec.encode(**capsule), wire)
        self.assertNotEqual(make(target="other"), wire)
        self.assertEqual(codec.decode(wire + b"\n"), codec.decode(wire))

    def test_minimal(self):
        capsule = codec.decode(codec.encode("p", "main", "q", "f" * 64, {"README": (None, b"x")}))
        self.assertEqual(capsule["reads"], {})
        self.assertEqual(capsule["requires"], [])

    def test_identity_and_structural_limits(self):
        codec.validate_identity("DamageInc/DamageBDD", "main")
        with self.assertRaises(ValueError):
            codec.validate_identity("../outside", "develop")
        with mock.patch.object(codec, "_MAX_ITEMS", 1):
            data = make(changes={"one": (None, b"x")}, reads={}, requires=[],
                        feature='Name "" with ' + "," * 30)
            self.assertEqual(codec.decode(data)["changes"]["one"], (None, b"x"))
            with self.assertRaisesRegex(ValueError, "too many JSON entries"):
                codec.decode(b"[" + b"{}," * 50 + b"{}]")

    def test_path_policy(self):
        for path in ("apps/ecai/src/m.erl", "apps/one two", ".github/file", "config.sample",
                     "a/b/c.js", "ü"):
            self.assertEqual(codec.safe_path(path), path)
        for path in ("", ".", "..", "../outside", "a/./b", "a/../b", "a//b", "a/",
                     "a\\b", "/etc/passwd", "c:/dest", "C:x", "a/.GiT/config",
                     ".ecai", "src/.ECAI/target", "a\x00b", "a\nb", "a\u202eb",
                     "a./b", "foo /bar", ".git /HEAD", "a" * 256, "u\u0308", None, 42):
            with self.subTest(path=path), self.assertRaises(ValueError):
                codec.safe_path(path)

    def test_reject_invalid_encode(self):
        change = (None, b"x")
        for bad in (dict(changes={}), dict(changes={"a": (None, None)}),
                    dict(changes={"a": (b"", b"")}), dict(changes={"a": (b"a",)}),
                    dict(changes={"a": change, "a/b": change}),
                    dict(changes={"a": change, "A": change}),
                    dict(changes={"a": change}, reads={"A": None}),
                    dict(changes={"a": change}, reads={"a": codec.digest(b"")}),
                    dict(changes={"a": ("not bytes", b"b")}), dict(reads={"../a": None}),
                    dict(reads={"a": "bad"}), dict(requires=["a" * 64, "a" * 64]),
                    dict(requires=["a" * 63]), dict(requires=[False]), dict(reads=[]),
                    dict(base_root="A" * 64), dict(project=""), dict(target="../../a"),
                    dict(feature="\rhi"), dict(feature="  "), dict(project="p\n")):
            with self.subTest(fields=bad), self.assertRaises(ValueError):
                make(**bad)

    def test_strict_schema(self):
        original = json.loads(make())
        for updates in ({"changes": {"x": [None, None]}}, {"changes": {".git/X": [None, ""]}},
                        {"changes": {"x": [None, "!!!!"]}}, {"changes": {"x": [None, "Zh=="]}},
                        {"changes": {"x": [None, True]}}, {"changes": {"x": [None]}},
                        {"changes": {"x": "ab"}}, {"changes": []}, {"changes": {}},
                        {"format": "ecai-feature/2"}, {"target": "-oops"}, {"unknown": "extra"},
                        {"project": None}, {"requires": ["a" * 64] * 2},
                        {"requires": ["c" * 64, "a" * 64]}, {"feature": []},
                        {"reads": {"a": True}}, {"base_root": "not a hash"}):
            with self.subTest(fields=updates), self.assertRaises(ValueError):
                codec.decode(rehash({**original, **updates}))

    def test_corrupt_data(self):
        raw = make()
        for bad in (raw.replace(b"DamageBDD", b"DamageABC"), raw[:-1],
                    raw.replace(b'"empty":', b'"empty": [null,""], "empty":'),
                    raw.replace(b'"target":', b'"target":"other", "target":'),
                    b'\xff', b'{"v":NaN}', b'{"v":42}', b'null', b'[]', b'',
                    b'[' * 3000 + b']' * 3000, b'{}', "not bytes"):
            with self.subTest(sample=bad[:40]), self.assertRaises(ValueError):
                codec.decode(bad)

    def test_limits(self):
        tiny = make(changes={"x": (None, b"x")}, reads={})
        with mock.patch.object(codec, "MAX_CAPSULE", len(tiny)):
            codec.decode(tiny)
            with self.assertRaises(ValueError):
                codec.decode(tiny + b" ")
            with self.assertRaises(ValueError):
                make()
        with mock.patch.object(codec, "MAX_FILE", 1):
            codec.decode(tiny)
            with self.assertRaises(ValueError):
                make()
            # Same encoded length as a 1-byte file, larger decoded payload.
            manifest = json.loads(tiny)
            manifest["changes"]["x"] = [None, base64.b64encode(b"xx").decode()]
            with self.assertRaises(ValueError):
                codec.decode(rehash(manifest))


if __name__ == "__main__":
    unittest.main()
