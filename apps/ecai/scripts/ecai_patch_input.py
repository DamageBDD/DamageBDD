"""Strict unified-diff intake against an explicitly chosen immutable snapshot.

Accept plain ---/+++ or unquoted diff --git sections, LF control records, UTF-8
paths and exact source bytes (including CRLF). A paired a/... b/... or a single
a/... or b/... opposite /dev/null uses Git's path prefix convention. Supply
unprefixed identical names for other paths. No mail envelopes, binary patches,
renames, mode changes, quoted names, fuzz, offset search or partial results.

The caller must supply a read-only pinned regular-file lookup. Without a Git
index line only the touched lines and their positions can be checked. This
adapter cannot infer which archive the author intended or authenticate them.
"""
from __future__ import annotations

import hashlib
import io
import re
from collections.abc import Callable

from ecai_capsule import MAX_CAPSULE, MAX_FILE, safe_path


_HUNK = re.compile(rb"@@ -([0-9]{1,9})(?:,([0-9]{1,9}))? "
                   rb"\+([0-9]{1,9})(?:,([0-9]{1,9}))? @@(?: [^\n]*)?\n")
_INDEX = re.compile(rb"index ([0-9a-f]{4,64})\.\.([0-9a-f]{4,64})(?: (100644|100755))?\n")
_STAMP = re.compile(rb"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d(?:\.\d+)?(?: [+-]\d{4})?")
_EOF = b"\\ No newline at end of file\n"
_GIT = b"diff --git "


class _Lines:
    """One record of lookahead. Do not split an untrusted payload into a list."""
    def __init__(self, data: bytes):
        self.stream = io.BytesIO(data)
        self.line = self.stream.readline(MAX_FILE + 3)

    def pop(self, limit: int = 8192) -> bytes:
        line = self.line
        if len(line) > limit or not line.endswith(b"\n"):
            raise ValueError("Missing, oversized or unterminated diff record")
        self.line = self.stream.readline(MAX_FILE + 3)
        return line


def _path(raw: bytes) -> str:
    if not raw or raw.startswith(b'"') or raw.strip() != raw or b"\t" in raw or b"\r" in raw:
        raise ValueError("Empty, quoted or ambiguous patch path")
    return safe_path(raw.decode("utf-8"))


def _filename(lines: _Lines, prefix: bytes) -> bytes | None:
    line = lines.pop()
    if not line.startswith(prefix):
        raise ValueError("Expected a unified diff file header")
    raw, _, stamp = line[len(prefix):-1].partition(b"\t")
    if stamp and not _STAMP.fullmatch(stamp):
        raise ValueError("Unsupported timestamp or tab in path")
    return None if raw == b"/dev/null" else raw


def _headers(lines: _Lines, git: bool) -> tuple[str, str, re.Match | None]:
    declared = mode = index = None
    if git:
        header = lines.pop()
        if not header.startswith(_GIT + b"a/"):
            raise ValueError("Expected unquoted diff --git a/path b/path")
        names = header[len(_GIT) + 2:-1]
        name = names[:(len(names) - 3) // 2]
        if names != name + b" b/" + name:
            raise ValueError("Mismatched Git paths or unsupported rename")
        declared = _path(name)
        if lines.line in (b"new file mode 100644\n", b"deleted file mode 100644\n"):
            mode = "add" if lines.pop().startswith(b"new") else "delete"
        if lines.line.startswith(b"index "):
            index = _INDEX.fullmatch(lines.pop())
            if not index or (mode and index[3]):
                raise ValueError("Invalid Git index or unsupported file mode")
        # Git emits no hunks or ---/+++ for empty regular-file creation/deletion.
        if mode and index and (not lines.line or lines.line.startswith(_GIT)):
            return declared, mode, index

    old, new = _filename(lines, b"--- "), _filename(lines, b"+++ ")
    if old is None and new is None:
        raise ValueError("Both patch paths are /dev/null")
    op = "add" if old is None else "delete" if new is None else "edit"
    if (mode and mode != op) or (op != "edit" and index and index[3]):
        raise ValueError("File mode header contradicts file operation")
    if ((old is None or old.startswith(b"a/")) and
            (new is None or new.startswith(b"b/"))):
        old, new = old and old[2:], new and new[2:]
    elif git:
        raise ValueError("Missing a/ or b/ path prefix")
    if old is not None and new is not None and old != new:
        raise ValueError("Renames are unsupported")
    path = _path(old if old is not None else new)
    if declared is not None and path != declared:
        raise ValueError("Inconsistent Git and unified diff paths")
    if not lines.line.startswith(b"@@ "):
        raise ValueError(f"{path}: expected at least one hunk")
    return path, op, index


def _matches(oid: bytes, data: bytes | None, algorithm: str) -> bool:
    if data is None:
        return oid == b"0" * len(oid)
    h = hashlib.new(algorithm, usedforsecurity=False)
    h.update(b"blob %d\x00" % len(data))
    h.update(data)
    return h.hexdigest().encode().startswith(oid)


def _range(start: bytes, count: bytes | None) -> tuple[int, int]:
    n = 1 if count is None else int(count)
    return int(start) - int(n != 0), n


def _apply(lines: _Lines, before: bytes) -> bytes:
    out = bytearray()
    pos = old = new = 0

    def emit(data: bytes):
        if data and out and out[-1] != 10:
            raise ValueError("Data follows a line marked as final without LF")
        if len(out) + len(data) > MAX_FILE:
            raise ValueError("Patched file exceeds size limit")
        out.extend(data)

    def advance():
        nonlocal pos
        if pos >= len(before):
            raise ValueError("Hunk extends past the pinned file")
        end = before.find(b"\n", pos)
        pos = len(before) if end == -1 else end + 1

    while lines.line.startswith(b"@@ "):
        h = _HUNK.fullmatch(lines.pop())
        if not h:
            raise ValueError("Malformed hunk header")
        old_start, left = _range(h[1], h[2])
        new_start, right = _range(h[3], h[4])
        gap = old_start - old
        if gap < 0 or new_start != new + gap:
            raise ValueError("Overlapping or inconsistent hunk coordinates")
        if gap > len(before) - pos:
            raise ValueError("Hunk starts past the pinned file")
        start = pos
        for _ in range(gap):
            advance()
        emit(before[start:pos])
        old, new = old_start + left, new_start + right
        changed = False
        while left or right:
            row = lines.pop(MAX_FILE + 2)
            tag, text = row[:1], row[1:]
            if tag not in (b" ", b"-", b"+"):
                raise ValueError("Unknown hunk operation or missing lines")
            if lines.line == _EOF:
                lines.pop()
                text = text[:-1]
                if not text:
                    raise ValueError("An unterminated line cannot be empty")
            if tag != b"+":
                left -= 1
                start = pos
                advance()
                if left < 0 or before[start:pos] != text:
                    raise ValueError("Pinned bytes differ from hunk at line %d" % (old - left))
            if tag != b"-":
                right -= 1
                if right < 0:
                    raise ValueError("Hunk exceeds declared output count")
                emit(text)
            changed |= tag != b" "
        if not changed:
            raise ValueError("Empty or context-only hunk")
    emit(before[pos:])
    return bytes(out)


def parse_patch(data: bytes, read_base: Callable[[str], bytes | None]
                ) -> dict[str, tuple[bytes | None, bytes | None]]:
    """Return all before/after pairs or raise ValueError. Never write to disk."""
    if not isinstance(data, bytes) or not data or len(data) > MAX_CAPSULE or b"\0" in data:
        raise ValueError("Empty, binary or oversized patch")
    lines = _Lines(data)
    git = lines.line.startswith(_GIT)
    changes = {}
    total = 0
    while lines.line:
        if len(changes) >= 4096:
            raise ValueError("Too many files for one capsule")
        path, op, index = _headers(lines, git)
        if path in changes:
            raise ValueError(f"{path}: duplicate patch section")
        before = read_base(path)
        if (before is None) != (op == "add"):
            raise ValueError(f"{path}: pinned file existence does not match patch")
        if before is not None and (not isinstance(before, bytes) or
                                   len(before) > MAX_FILE or b"\0" in before):
            raise ValueError(f"{path}: expected a small regular text file")
        try:
            result = _apply(lines, before or b"")
        except ValueError as exc:
            raise ValueError(f"{path}: {exc}") from exc
        if op == "delete" and result:
            raise ValueError(f"{path}: deletion leaves content")
        after = None if op == "delete" else result
        if before == after:
            raise ValueError(f"{path}: no change")
        if index and not any(_matches(index[1], before, alg) and _matches(index[2], after, alg)
                             for alg in ("sha1", "sha256")):
            raise ValueError(f"{path}: Git blob IDs differ from pinned input or result")
        total += len(before or b"") + len(result)
        if total > MAX_CAPSULE:
            raise ValueError("Combined changed files exceed capsule size limit")
        changes[path] = before, after
    return changes
