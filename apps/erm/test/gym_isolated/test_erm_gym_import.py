"""No original training records or spreadsheet libraries are required."""

import datetime
from pathlib import Path
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tools"))
import erm_gym_import as gym


def row(n, **cells):
    result = []
    for col, value in cells.items():
        if isinstance(value, str) and not value.startswith("<"):
            result.append(f'<c r="{col}{n}" t="inlineStr"><is><t>{value}</t></is></c>')
        elif isinstance(value, str):
            result.append(f'<c r="{col}{n}">{value}</c>')
        else:
            result.append(f'<c r="{col}{n}"><v>{value}</v></c>')
    return f'<row r="{n}">{"".join(result)}</row>'


def workbook(path, cached=True):
    headers = dict(D="Sets", E="Reps", F="Load", G="Result", H="RPE")
    other = dict(zip("JKLMN", headers.values()))
    cache = "<v>22.5</v>" if cached else ""
    serial = (datetime.date(2025, 8, 12) - datetime.date(1899, 12, 30)).days
    rows = [
        row(2, B="Exercises", D="Week 2", J="Week 2"),
        row(3, B="DAY 1", **headers, **other),
        row(4, B="Row", D=2, E=serial, F="<f>15*1.5</f>" + cache, G="9,10", H=7,
            J=1, K=12, L=100110),
        row(5, B="Row", D="-", E=20, F="BW", G="-"),
        row(9, B="Exercises", D="Week 1"),
        row(10, B="DAY 2", **headers),
        row(11, B="Band press", D=2, E=0.0003, F="Green"),
    ]
    info = [row(4, C="Strength Training"), row(6, C="Fast reps", D=6),
            row(14, C="Aerobic Training"), row(16, C="Short phrases", D=8)]
    with zipfile.ZipFile(path, "w") as z:
        z.writestr("xl/workbook.xml", f'<workbook xmlns:r="http://schemas.openxmlformats.org/'
                   'officeDocument/2006/relationships"><sheets><sheet name="Cycle" r:id="r2"/>'
                   '<sheet name="INFO" r:id="r1"/></sheets></workbook>')
        z.writestr("xl/_rels/workbook.xml.rels", '<Relationships>'
                   '<Relationship Id="r1" Target="/xl/info.xml"/>'
                   '<Relationship Id="r2" Target="main.xml"/></Relationships>')
        for name, cells in [("main", rows), ("info", info)]:
            z.writestr(f"xl/{name}.xml", f'<worksheet><sheetData>{"".join(cells)}</sheetData></worksheet>')


class ImportTests(unittest.TestCase):
    def test_round_trip(self):
        with tempfile.TemporaryDirectory() as home:
            path = Path(home) / "Test.xlsx"
            workbook(path)
            program = gym.convert(path)
            self.assertEqual(program, gym.convert(path))
            a, b = program["cycles"]
            first, second = a["workouts"]
            self.assertEqual((first["variant"], second["variant"]), ("A", "B"))
            top, backoff = first["exercises"]
            self.assertEqual((top["reps"], top["load"], top["result"]), ("8-12", "22.5", "9,10"))
            self.assertEqual((backoff["sets"], backoff["result"]), ("", ""))
            bad_load, = second["exercises"]
            self.assertEqual(bad_load["load"], "")
            self.assertIn("Cycle!L4", bad_load["warning"])
            bad_reps, = b["workouts"][0]["exercises"]
            self.assertEqual(bad_reps["reps"], "")
            self.assertIn("Cycle!E11", bad_reps["warning"])
            self.assertEqual(program["strength"], [["6", "Fast reps"]])
            self.assertEqual(program["aerobic"], [["8", "Short phrases"]])

    def test_missing_formula_cache(self):
        with tempfile.TemporaryDirectory() as home:
            path = Path(home) / "Missing.xlsx"
            workbook(path, cached=False)
            with self.assertRaisesRegex(ValueError, "F4"):
                gym.convert(path)


if __name__ == "__main__":
    unittest.main()
