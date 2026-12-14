"""Turn Mishra et al. 2020 Supplementary Tables 3 and 4 into a flat labels CSV.

Data preparation only (stdlib, run with `python3 -I`). Inputs are the CSVs that
xlsx_dump.py wrote from MOESM3; output stays under ~/data/illness-validation/.

  python3 -I tool/illness_validation/prepare_labels.py SUPP3.csv SUPP4.csv OUT.csv

Output columns: participant,category,kind,date   (kind: symptom|diagnosis|sick_start)
Dates are the dataset's shifted dates, which match the shifted wearable data.
"""
import csv
import datetime as dt
import re
import sys

TS = re.compile(r"Timestamp\('(\d{4}-\d{2}-\d{2})")


def from_serial(s):
    return (dt.date(1899, 12, 30) + dt.timedelta(days=int(float(s)))).isoformat()


def main(supp3, supp4, out):
    rows = []
    with open(supp3, newline="") as f:
        r = list(csv.reader(f))
    hdr = next(i for i, row in enumerate(r) if row and row[0] == "ParticipantID")
    for row in r[hdr + 1:]:
        if len(row) < 4 or not row[0]:
            continue
        pid, cat = row[0].strip(), row[1].strip()
        sym = TS.findall(row[2])
        diag = TS.findall(row[3])
        for d in sym:
            rows.append((pid, cat, "symptom", d))
        for d in diag:
            rows.append((pid, cat, "diagnosis", d))
        if not sym and not diag:
            rows.append((pid, cat, "none", ""))
    with open(supp4, newline="") as f:
        r = list(csv.reader(f))
    hdr = next(i for i, row in enumerate(r) if row and row[0] == "ParticipantID")
    for row in r[hdr + 1:]:
        if len(row) < 2 or not row[0] or not row[1]:
            continue
        try:
            rows.append((row[0].strip(), "Other Illness", "sick_start", from_serial(row[1])))
        except ValueError:
            continue
    with open(out, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["participant", "category", "kind", "date"])
        w.writerows(sorted(set(rows)))
    print(f"wrote {len(set(rows))} label rows to {out}")


if __name__ == "__main__":
    main(*sys.argv[1:4])
