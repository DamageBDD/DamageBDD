"""Version 1 ECAI feature capsules, using UTF-8 JSON and standard padded base64.

The ID is the SHA-256 of the canonical JSON object without its id field.
It detects corruption. It does not authenticate an author or establish that
a supplied before-image belongs to a trusted source snapshot.
"""

from __future__ import annotations

import base64
import hashlib
import json
import re
import unicodedata

MAX_CAPSULE = 64 * 1024 * 1024
MAX_FILE = 4 * 1024 * 1024
_MAX_ITEMS = 4096
_FORMAT = "ecai-feature/1"
_FIELDS = {"format", "project", "target", "feature", "base_root", "changes", "reads", "requires"}
_HEX = re.compile(r"[a-f0-9]{64}")
_REF = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.-]*(?:/[A-Za-z0-9_][A-Za-z0-9_.-]*)*")
_RESERVED = {".git", ".ecai"}


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _hash(value: str) -> None:
    if not isinstance(value, str) or not _HEX.fullmatch(value):
        raise ValueError("expected a lowercase SHA-256 digest")


def _text(value: str, maximum: int) -> None:
    if (not isinstance(value, str) or not value.strip() or len(value) > maximum
            or any(unicodedata.category(c).startswith("C") for c in value)
            or len(value.encode("utf-8")) > maximum):
        raise ValueError("expected bounded printable text")


def safe_path(path: str) -> str:
    """Check a relative path lexically. Callers must also exclude symlinks on disk."""
    _text(path, 4096)
    if (unicodedata.normalize("NFC", path) != path
            or any(c in path for c in '\\:*?"<>|')):
        raise ValueError(f"unsafe capsule path {path!r}")
    for part in path.split("/"):
        if (not part or part.endswith((".", " ")) or part.casefold() in _RESERVED
                or len(part.encode("utf-8")) > 255):
            raise ValueError(f"unsafe capsule path {path!r}")
    return path


def _check_paths(paths: set[str]) -> None:
    # Component-wise order puts a file immediately before any path inside it.
    previous = None
    for parts in sorted(safe_path(path).casefold().split("/") for path in paths):
        if previous is not None and parts[:len(previous)] == previous:
            raise ValueError("paths alias or one file is an ancestor of another")
        previous = parts


def validate_identity(project: str, target: str) -> None:
    """Validate logical repository and target names, not filesystem paths."""
    for name, value in (("project", project), ("target", target)):
        _text(value, 255)
        if not _REF.fullmatch(value) or ".." in value or value.endswith("."):
            raise ValueError(f"invalid {name}")


def _validate(m: dict) -> None:
    validate_identity(m["project"], m["target"])
    _text(m["feature"], 512)
    _hash(m["base_root"])
    changes, reads, requires = m["changes"], m["reads"], m["requires"]
    if not isinstance(changes, dict) or not 1 <= len(changes) <= _MAX_ITEMS:
        raise ValueError("expected a nonempty bounded changes object")
    if not isinstance(reads, dict) or len(reads) > _MAX_ITEMS:
        raise ValueError("invalid reads object")
    if not isinstance(requires, list) or len(requires) > _MAX_ITEMS:
        raise ValueError("invalid requires list")
    _check_paths(changes.keys() | reads.keys())
    for dep in requires:
        _hash(dep)
    if len(set(requires)) != len(requires):
        raise ValueError("duplicate required capsule")
    for path, pair in changes.items():
        if not isinstance(pair, tuple) or len(pair) != 2:
            raise ValueError(f"invalid change for {path!r}")
        for blob in pair:
            if blob is not None and (not isinstance(blob, bytes) or len(blob) > MAX_FILE):
                raise ValueError(f"invalid or oversized blob for {path!r}")
        if pair[0] == pair[1]:
            raise ValueError(f"empty change for {path!r}")
    for path, expected in reads.items():
        if expected is not None:
            _hash(expected)
        if path in changes:
            before = changes[path][0]
            if expected != (None if before is None else digest(before)):
                raise ValueError(f"inconsistent read precondition for {path!r}")


def _canonical(obj: dict) -> bytes:
    return json.dumps(obj, ensure_ascii=False, allow_nan=False, sort_keys=True,
                      separators=(",", ":")).encode("utf-8")


def _to_wire(blob: bytes | None) -> str | None:
    return None if blob is None else base64.b64encode(blob).decode("ascii")


def _from_wire(value: str | None) -> bytes | None:
    if value is None:
        return None
    if not isinstance(value, str) or len(value) > 4 * ((MAX_FILE + 2) // 3):
        raise ValueError("invalid or oversized base64 blob")
    blob = base64.b64decode(value, validate=True)
    if _to_wire(blob) != value:
        raise ValueError("noncanonical base64")
    return blob


def encode(project: str, target: str, feature: str, base_root: str,
           changes: dict[str, tuple[bytes | None, bytes | None]],
           reads: dict[str, str | None] | None = None,
           requires: list[str] | None = None) -> bytes:
    m = {"format": _FORMAT, "project": project, "target": target, "feature": feature,
         "base_root": base_root, "changes": changes,
         "reads": {} if reads is None else reads, "requires": [] if requires is None else requires}
    _validate(m)
    # Bound the sum before allocating the base64 strings, even for repeated inputs.
    if sum(4 * ((len(b) + 2) // 3) for pair in changes.values() for b in pair if b) > MAX_CAPSULE:
        raise ValueError("capsule too large")
    m["requires"] = sorted(m["requires"])
    m["changes"] = {path: [_to_wire(b) for b in pair] for path, pair in changes.items()}
    m["id"] = digest(_canonical(m))
    data = _canonical(m)
    if len(data) > MAX_CAPSULE:
        raise ValueError("capsule too large")
    return data


def _object(pairs: list) -> dict:
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate JSON key")
    return result


def _invalid_number(_: str) -> None:
    raise ValueError("no numeric fields in a feature capsule")


def _bound_json(data: bytes) -> None:
    # Reject huge arrays of tiny objects before json.loads allocates them.
    # At most two commas per change and one per read and prerequisite, plus
    # the top-level fields. File paths and feature text can contain commas.
    remaining = 4 * _MAX_ITEMS + len(_FIELDS)
    if data.count(b",") <= remaining:
        return
    quoted = False
    for token in re.finditer(rb'\\.|"|,+', data):
        if data[token.start()] == ord('"'):
            quoted = not quoted
        elif not quoted and data[token.start()] == ord(","):
            remaining -= token.end() - token.start()
            if remaining < 0:
                raise ValueError("too many JSON entries")


def decode(data: bytes) -> dict:
    """Decode a capsule to the encode arguments plus its stable id."""
    if not isinstance(data, bytes) or not 0 < len(data) <= MAX_CAPSULE:
        raise ValueError("invalid capsule size")
    _bound_json(data)
    try:
        m = json.loads(data.decode("utf-8"), object_pairs_hook=_object,
                       parse_int=_invalid_number, parse_float=_invalid_number,
                       parse_constant=_invalid_number)
    except RecursionError as err:
        raise ValueError("excessive JSON nesting") from err
    if not isinstance(m, dict) or set(m) != _FIELDS | {"id"} or m["format"] != _FORMAT:
        raise ValueError("unknown or malformed capsule schema")
    capsule_id = m.pop("id")
    _hash(capsule_id)
    if not isinstance(m["changes"], dict) or len(m["changes"]) > _MAX_ITEMS:
        raise ValueError("invalid changes object")
    changes = {}
    for path, pair in m["changes"].items():
        if not isinstance(pair, list) or len(pair) != 2:
            raise ValueError("invalid before/after pair")
        changes[path] = (_from_wire(pair[0]), _from_wire(pair[1]))
    _validate({**m, "changes": changes})
    if m["requires"] != sorted(m["requires"]) or capsule_id != digest(_canonical(m)):
        raise ValueError("capsule id mismatch or unsorted dependencies")
    del m["format"]
    return {**m, "changes": changes, "id": capsule_id}
