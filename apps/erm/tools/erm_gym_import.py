#!/usr/bin/env python3
"""Convert a local GymApp training workbook to ERM JSON using only Python 3.9+."""

import argparse
import collections
import datetime
import hashlib
import json
import os
from pathlib import Path
import posixpath
import re
import tempfile
import xml.etree.ElementTree as ET
import zipfile

FIELDS = ("sets", "reps", "load", "result", "rpe")
REL_ID = "{http://schemas.openxmlformats.org/officeDocument/2006/relationships}id"


def col_name(i):
    name = ""
    while i:
        i, digit = divmod(i - 1, 26)
        name = chr(65 + digit) + name
    return name


def rich_text(node):
    return "".join(t.text or "" for t in node.iterfind(".//{*}t")).strip()


def read_rows(xml, strings):
    """Keep sparse row and column numbers. Never execute a workbook formula."""
    rows = {}
    for r in xml.findall("{*}sheetData/{*}row"):
        row = {}
        for cell in r.findall("{*}c"):
            column = 0
            coordinate = re.fullmatch(r"([A-Z]+)[1-9]\d*", cell.attrib["r"])
            if not coordinate:
                raise ValueError("Missing cell reference")
            for letter in coordinate[1]:
                column = 26 * column + ord(letter) - 64
            kind = cell.get("t", "n")
            v = cell.findtext("{*}v")
            if kind == "inlineStr":
                value = rich_text(cell)
            elif kind == "e" or (not v and cell.find("{*}f") is not None):
                raise ValueError(f"Recalculate the workbook and check {cell.get('r')}")
            elif not v:
                continue
            elif kind == "s":
                value = strings[int(v)]
            elif kind == "n":
                value = float(v)
            else:
                value = v.strip()
            row[column] = value
        if row:
            rows[int(r.attrib["r"])] = row
    return rows


def sheets(path):
    with zipfile.ZipFile(path) as z:
        if len(z.infolist()) > 10000 or sum(i.file_size for i in z.infolist()) > 30_000_000:
            raise ValueError("Workbook is too large")

        def xml(part):
            data = z.read(part)
            if b"<!DOCTYPE" in data:
                raise ValueError("Unsupported XML document type")
            return ET.fromstring(data)

        strings = []
        if "xl/sharedStrings.xml" in z.namelist():
            strings = [rich_text(si) for si in xml("xl/sharedStrings.xml").findall("{*}si")]
        targets = {r.attrib["Id"]: r.attrib["Target"]
                   for r in xml("xl/_rels/workbook.xml.rels") if r.get("TargetMode") != "External"}
        book = xml("xl/workbook.xml")
        props = book.find("{*}workbookPr")
        epoch = datetime.date(1899, 12, 30)
        if props is not None and props.get("date1904") in ("true", "1"):
            epoch = datetime.date(1904, 1, 1)
        for sheet in book.findall("{*}sheets/{*}sheet"):
            part = posixpath.normpath(posixpath.join("xl", targets[sheet.attrib[REL_ID]]))
            yield sheet.attrib["name"], read_rows(xml(part.lstrip("/")), strings), epoch


def render(value):
    if isinstance(value, float):
        return format(value, ".12g")
    text = str(value).strip()
    return "" if text == "-" else text


def exercise(name, row, column, sheet, n, epoch):
    source = f"{sheet}!{col_name(column)}{n}"
    item = {"name": name, "source": source}
    warnings = []
    for offset, key in enumerate(FIELDS):
        raw = row.get(column + offset, "")
        text = render(raw)
        # Excel turns ranges into dates. The template displays m-d for reps
        # and RPE, and m, d in the Result column. Never convert a load to a date.
        if isinstance(raw, float) and 40000 <= raw < 60000 and key in ("reps", "rpe", "result"):
            date = epoch + datetime.timedelta(days=int(raw))
            sep = "," if key == "result" else "-"
            text = f"{date.month}{sep}{date.day}"
        # Some spreadsheets coerce comma-separated loads to huge numbers,
        # or a range formula to a fraction. Omit the target until verified.
        if key == "load" and (re.search(r"[0-9]{4}|['/]", text) or text.endswith(",")):
            warnings.append(f"load in {sheet}!{col_name(column + offset)}{n}")
            text = ""
        if key == "reps" and isinstance(raw, float) and 0 < raw < 1:
            warnings.append(f"reps in {sheet}!{col_name(column + offset)}{n}")
            text = ""
        item[key] = text
    if not any(item[k] for k in FIELDS) and not warnings:
        return None
    item["warning"] = ("Check " + " and ".join(warnings)) if warnings else ""
    return item


def cycles(sheet, rows, epoch, first):
    starts = [n for n, row in rows.items() if render(row.get(2, "")).lower() == "exercises"]
    for part, start in enumerate(starts, 1):
        stop = starts[part] if part < len(starts) else max(rows) + 1
        columns = [(col, int(m[1])) for col, v in sorted(rows[start].items())
                   if (m := re.fullmatch(r"week\s+([1-9]\d*)", render(v), re.I))]
        if not columns:
            raise ValueError(f"No weeks in {sheet} row {start}")
        counts = collections.Counter(w for _, w in columns)
        seen = collections.Counter()
        workouts = []
        for col, week in columns:
            seen[week] += 1
            # Distinguish repeated week headers without renumbering them.
            variant = col_name(seen[week]) if counts[week] > 1 else ""
            workout = None
            for n, row in rows.items():
                if not start < n < stop:
                    continue
                name = render(row.get(2, ""))
                if day := re.fullmatch(r"day\s+([1-9]\d*)", name, re.I):
                    headers = tuple(render(row.get(col + i, "")).lower() for i in range(5))
                    if headers != FIELDS:
                        raise ValueError(f"Check column order in {sheet}!{col_name(col)}{n}")
                    workout = dict(week=week, day=int(day[1]), variant=variant, exercises=[])
                    workouts.append(workout)
                elif name and workout is not None:
                    item = exercise(name, row, col, sheet, n, epoch)
                    if item:
                        workout["exercises"].append(item)
        workouts = [w for w in workouts if w["exercises"]]
        if workouts:
            label = sheet if len(starts) == 1 else f"{sheet} · Part {part}"
            if first and part == 1:
                label = "Current cycle"
            # Stable sorting retains GymApp's original workout and movement order.
            workouts.sort(key=lambda w: (w["week"], w["day"]))
            yield dict(label=label, sheet=sheet, workouts=workouts)


def check_limits(program):
    """Reject oversized data before replacing a working local program."""
    labels = [program["label"]]
    if not program["label"] or len(program["cycles"]) > 256:
        raise ValueError("Check the program name and cycle count")
    for key in ("strength", "aerobic"):
        if len(program[key]) > 50:
            raise ValueError("Too many RPE guide rows")
        labels.extend(text for pair in program[key] for text in pair)
    for cycle in program["cycles"]:
        labels.append(cycle["label"])
        if len(cycle["workouts"]) > 512:
            raise ValueError("Too many workouts in a cycle")
        for w in cycle["workouts"]:
            if w["week"] > 999 or w["day"] > 99 or len(w["exercises"]) > 128:
                raise ValueError("Check week, day and workout size")
            labels.extend(text for row in w["exercises"] for text in row.values())
    if any(len(text.encode()) > 256 for text in labels):
        raise ValueError("Gym fields are limited to 256 UTF-8 bytes")


def convert(path):
    if path.stat().st_size > 20_000_000:
        raise ValueError("Workbook is too large")
    program = dict(version=1, label=path.stem.strip(), cycles=[], strength=[], aerobic=[],
                   source_sha256=hashlib.sha256(path.read_bytes()).hexdigest())
    for sheet, rows, epoch in sheets(path):
        if sheet.upper() == "INFO":
            group = None
            for row in rows.values():
                note, rpe = render(row.get(3, "")), render(row.get(4, ""))
                if note.lower() in ("strength training", "aerobic training"):
                    group = note.lower().split()[0]
                elif group and note and rpe and rpe.upper() != "RPE":
                    program[group].append([rpe, note])
        else:
            program["cycles"].extend(cycles(sheet, rows, epoch, not program["cycles"]))
    if not program["cycles"]:
        raise ValueError("No GymApp workouts found")
    check_limits(program)
    return program


def default_path():
    data = os.getenv("XDG_DATA_HOME") or Path.home() / ".local/share"
    return Path(os.getenv("ERM_GYM_PROGRAM") or Path(data) / "erm/gym/program.json")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("workbook", type=Path)
    parser.add_argument("output", type=Path, nargs="?", default=default_path())
    args = parser.parse_args()
    try:
        if args.output.resolve() == args.workbook.resolve():
            raise ValueError("Choose a separate JSON output file")
        program = convert(args.workbook)
        data = json.dumps(program, ensure_ascii=False, separators=(",", ":")).encode()
        if len(data) > 4 * 1024 * 1024:
            raise ValueError("Program exceeds 4 MiB")
        args.output.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        with tempfile.NamedTemporaryFile(dir=args.output.parent, delete=False) as tmp:
            try:
                tmp.write(data)
                tmp.close()
                os.replace(tmp.name, args.output)
            finally:
                Path(tmp.name).unlink(missing_ok=True)
    except (OSError, ValueError, IndexError, KeyError, zipfile.BadZipFile, ET.ParseError) as exc:
        parser.error(str(exc))
    workouts = [w for c in program["cycles"] for w in c["workouts"]]
    items = [e for w in workouts for e in w["exercises"]]
    print(f"{len(program['cycles'])} cycles, {len(workouts)} workouts, {len(items)} movements")
    for item in items:
        if item["warning"]:
            print(item["warning"])
    print(f"Saved {args.output}")


if __name__ == "__main__":
    main()
