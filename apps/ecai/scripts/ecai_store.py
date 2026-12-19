"""Local immutable source trees, a persistent integration inbox and one target head."""
from __future__ import annotations

import json
import os
import sqlite3
import stat
from pathlib import Path

from ecai_capsule import digest, safe_path, validate_identity

EXCLUDED = {".git", ".ecai", "_build", "node_modules", "__pycache__", ".venv"}
SCHEMA = """
CREATE TABLE meta (project TEXT, target TEXT, head TEXT);
CREATE TABLE objects (id TEXT PRIMARY KEY, data BLOB NOT NULL);
CREATE TABLE history (
  seq INTEGER PRIMARY KEY, id TEXT UNIQUE, parent TEXT, root TEXT,
  feature TEXT, capsule TEXT UNIQUE, receipt TEXT
);
CREATE TABLE inbox (
  seq INTEGER PRIMARY KEY, id TEXT UNIQUE, feature TEXT, data BLOB, problem TEXT
);
"""


def canonical(obj):
    return json.dumps(obj, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()


def file_path(path):
    safe_path(path)
    if EXCLUDED.intersection(path.split("/")):
        raise ValueError(f"reserved build or metadata path: {path}")
    return path


def regular(root, path, limit=None):
    """Open each component relative to a pinned parent descriptor, without links."""
    parts = path.split("/")
    flags = os.O_RDONLY | os.O_NOFOLLOW
    parent = os.open(root, flags | os.O_DIRECTORY)
    try:
        for part in parts[:-1]:
            child = os.open(part, flags | os.O_DIRECTORY, dir_fd=parent)
            os.close(parent)
            parent = child
        with os.fdopen(os.open(parts[-1], flags | os.O_NONBLOCK, dir_fd=parent), "rb") as fd:
            info = os.fstat(fd.fileno())
            if not stat.S_ISREG(info.st_mode) or (limit and info.st_size > limit):
                raise ValueError(f"unsupported or oversized source: {path}")
            content = fd.read() if limit is None else fd.read(limit + 1)
            if limit and len(content) > limit:
                raise ValueError(f"oversized source: {path}")
            if (info.st_size, info.st_mtime_ns) != (len(content), os.fstat(fd.fileno()).st_mtime_ns):
                raise ValueError(f"source changed while reading: {path}")
            return content, info.st_mode & 0o777
    finally:
        os.close(parent)


def source_file(root, path, *, limit=None):
    try:
        return regular(root, file_path(path), limit)[0]
    except FileNotFoundError:
        return None


def scan(root, visitor=None, state=None):
    root = root.resolve(strict=True)
    if not root.is_dir():
        raise ValueError("expected a source directory")
    tree = {}

    def fail(error):
        raise error

    for here, dirs, files in os.walk(root, onerror=fail):
        here = Path(here)
        dirs[:] = sorted(name for name in dirs
                         if name not in EXCLUDED and here / name != state)
        for name in dirs:
            if (here / name).is_symlink():
                raise ValueError(f"symlink unsupported: {here / name}")
        for name in sorted(files):
            if name in EXCLUDED:
                continue
            full = here / name
            path = full.relative_to(root).as_posix()
            data, mode = regular(root, file_path(path))
            key = digest(data)
            tree[path] = [key, mode]
            if visitor:
                visitor(key, data)
    return tree


def check_layout(tree):
    # A later feature may introduce a file above another feature's path.
    for path in tree:
        file_path(path)
        parts = path.split("/")
        if any("/".join(parts[:i]) in tree for i in range(1, len(parts))):
            raise ValueError(f"directory/file conflict: {path}")


def tree_id(tree):
    return digest(b"ecai-tree-v1\0" + canonical(tree))


def revision_id(parent, root, capsule, receipt):
    return digest(b"ecai-revision-v1\0" + canonical([parent, root, capsule, receipt]))


class Store:
    def __init__(self, directory, init=False):
        self.directory = Path(directory).resolve()
        path = self.directory / "source.sqlite"
        if init:
            if not self.directory.exists():
                self.directory.mkdir(mode=0o700, parents=True, exist_ok=False)
                with (self.directory / ".gitignore").open("x") as fd:
                    fd.write("source.sqlite*\n")
            with path.open("xb"):
                pass
        elif not path.is_file():
            raise ValueError("missing state, first run capture")
        self.db = sqlite3.connect(path, timeout=20)
        self.db.row_factory = sqlite3.Row
        if init:
            self.db.executescript(SCHEMA)
        else:
            row = self.db.execute("SELECT * FROM meta").fetchone()
            if not row:
                raise ValueError("incomplete initial capture, use a new state directory")
            self.project, self.target, self.head = tuple(row)

    def put(self, key, data):
        self.db.execute("INSERT OR IGNORE INTO objects VALUES (?,?)", (key, data))

    def capture(self, source, project, target):
        validate_identity(project, target)
        if source.resolve().is_relative_to(self.directory):
            raise ValueError("source must be outside the state directory")
        with self.db:
            tree = scan(source, self.put, self.directory)
            if not tree:
                raise ValueError("empty source")
            root = tree_id(tree)
            self.put(root, canonical(tree))
            meta = {"project": project, "target": target}
            self.head = revision_id(None, root, None, meta)
            self.db.execute("INSERT INTO history(id,parent,root,feature,capsule,receipt) "
                            "VALUES (?,NULL,?,'initial',NULL,?)",
                            (self.head, root, canonical(meta)))
            self.db.execute("INSERT INTO meta VALUES (?,?,?)", (project, target, self.head))
            return {"revision": self.head, "root": root, "files": len(tree), **meta}

    def revision(self, ref="HEAD"):
        if ref == "initial":
            sql, args = "SELECT * FROM history WHERE seq=1", ()
        else:
            sql, args = "SELECT * FROM history WHERE id=?", (self.head if ref == "HEAD" else ref,)
        row = self.db.execute(sql, args).fetchone()
        if not row:
            raise ValueError(f"unknown revision: {ref}")
        return row

    def _object(self, key):
        row = self.db.execute("SELECT data FROM objects WHERE id=?", (key,)).fetchone()
        if row is None:
            raise ValueError(f"missing object: {key}")
        return row[0]

    def tree(self, root):
        if not self.db.execute("SELECT 1 FROM history WHERE root=?", (root,)).fetchone():
            raise ValueError(f"base root outside target history: {root}")
        tree = json.loads(self._object(root))
        if tree_id(tree) != root:
            raise ValueError("corrupt tree")
        return tree

    def content(self, tree, path, overlay=None):
        if path not in tree:
            return None
        key = tree[path][0]
        data = overlay[key] if overlay is not None and key in overlay else self._object(key)
        if digest(data) != key:
            raise ValueError(f"corrupt source: {path}")
        return data

    def checkout(self, tree, destination, overlay=None):
        check_layout(tree)
        destination.mkdir(mode=0o700, parents=True, exist_ok=False)
        for path, (_, mode) in tree.items():
            out = destination / path
            out.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            with out.open("xb") as fd:
                fd.write(self.content(tree, path, overlay))
            out.chmod(mode & 0o777)

    def refresh(self):
        self.head = self.db.execute("SELECT head FROM meta").fetchone()[0]
        return self.tree(self.revision()["root"])

    def accepted(self):
        return {row[0] for row in self.db.execute(
            "SELECT capsule FROM history WHERE capsule IS NOT NULL "
            "AND seq <= (SELECT seq FROM history WHERE id=?)", (self.head,))}

    def enqueue(self, cap, data):
        with self.db:
            self.db.execute("INSERT OR IGNORE INTO inbox(id,feature,data,problem) "
                            "SELECT ?,?,?,? WHERE NOT EXISTS "
                            "(SELECT 1 FROM history WHERE capsule=?)",
                            (cap["id"], cap["feature"], data, "pending", cap["id"]))

    def pending(self):
        return self.db.execute("SELECT id,feature,problem FROM inbox ORDER BY seq").fetchall()

    def defer(self, key, reason):
        with self.db:
            self.db.execute("UPDATE inbox SET problem=? WHERE id=?", (reason, key))

    def dismiss(self, key):
        with self.db:
            if not self.db.execute("DELETE FROM inbox WHERE id=?", (key,)).rowcount:
                raise ValueError("unknown pending ID")

    def promote(self, cap, tree, new_objects, receipt):
        # The verifier ran on this particular candidate and parent. Never
        # publish it against another revision, even if its files look the same.
        root = tree_id(tree)
        if receipt["root"] != root or receipt["parent"] != self.head:
            raise ValueError("verification receipt mismatch")
        rev = revision_id(self.head, root, cap["id"], receipt)
        with self.db:
            changed = self.db.execute("UPDATE meta SET head=? WHERE head=?", (rev, self.head))
            if changed.rowcount != 1:
                raise ValueError("target advanced during verification, rerun integration")
            if not self.db.execute("SELECT id FROM inbox WHERE id=?", (cap["id"],)).fetchone():
                raise ValueError("candidate was removed from the queue")
            for key, data in new_objects.items():
                self.put(key, data)
            self.put(root, canonical(tree))
            self.db.execute("INSERT INTO history(id,parent,root,feature,capsule,receipt) "
                            "VALUES (?,?,?,?,?,?)", (rev, self.head, root, cap["feature"],
                                                     cap["id"], canonical(receipt)))
            self.db.execute("DELETE FROM inbox WHERE id=?", (cap["id"],))
        self.head = rev
        return rev
