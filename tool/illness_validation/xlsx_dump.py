"""Stdlib-only reader for the Mishra et al. 2020 supplementary xlsx (MOESM3).

Data preparation only. Treats the workbook as untrusted data: it is parsed as
XML, nothing in it is executed. Run with `python3 -I`.

  python3 -I tool/illness_validation/xlsx_dump.py BOOK.xlsx SHEET_NAME [--csv OUT]
"""
import csv
import re
import sys
import zipfile
import xml.etree.ElementTree as ET

NS = {"m": "http://schemas.openxmlformats.org/spreadsheetml/2006/main"}
RNS = "{http://schemas.openxmlformats.org/officeDocument/2006/relationships}id"


def col_index(ref):
    letters = re.match(r"[A-Z]+", ref).group(0)
    n = 0
    for ch in letters:
        n = n * 26 + (ord(ch) - 64)
    return n - 1


def read_sheet(path, sheet_name):
    z = zipfile.ZipFile(path)
    shared = []
    if "xl/sharedStrings.xml" in z.namelist():
        root = ET.fromstring(z.read("xl/sharedStrings.xml"))
        for si in root.findall("m:si", NS):
            shared.append("".join(t.text or "" for t in si.iter(f"{{{NS['m']}}}t")))
    wb = ET.fromstring(z.read("xl/workbook.xml"))
    rels = ET.fromstring(z.read("xl/_rels/workbook.xml.rels"))
    rid_to_target = {r.get("Id"): r.get("Target") for r in rels}
    target = None
    for s in wb.find("m:sheets", NS):
        if s.get("name") == sheet_name:
            target = rid_to_target[s.get(RNS)]
    if target is None:
        raise SystemExit(f"sheet not found: {sheet_name}")
    target = target.lstrip("/")
    if not target.startswith("xl/"):
        target = "xl/" + target
    root = ET.fromstring(z.read(target))
    rows = []
    for row in root.iter(f"{{{NS['m']}}}row"):
        vals = {}
        for c in row.findall("m:c", NS):
            v = c.find("m:v", NS)
            t = c.get("t")
            if t == "s" and v is not None:
                val = shared[int(v.text)]
            elif t == "inlineStr":
                val = "".join(x.text or "" for x in c.iter(f"{{{NS['m']}}}t"))
            else:
                val = v.text if v is not None else ""
            vals[col_index(c.get("r"))] = val
        if vals:
            rows.append([vals.get(i, "") for i in range(max(vals) + 1)])
    return rows


def main(argv):
    path, sheet = argv[1], argv[2]
    rows = read_sheet(path, sheet)
    if "--csv" in argv:
        out = argv[argv.index("--csv") + 1]
        with open(out, "w", newline="") as f:
            csv.writer(f).writerows(rows)
        print(f"wrote {len(rows)} rows to {out}")
    else:
        for r in rows[:8]:
            print(r[:14])
        print(f"... {len(rows)} rows")


if __name__ == "__main__":
    main(sys.argv)
