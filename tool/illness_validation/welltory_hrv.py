#!/usr/bin/env python3
"""Welltory hrv-covid19 (CC0) validation: does HRV drop below personal baseline
around symptom onset? Research use only. Stdlib only.

Prints ONLY aggregated statistics (never per-user rows or user codes).

Usage: python3 -I welltory_hrv.py --data-dir ~/data/illness-validation/welltory/repo/data
"""
import argparse
import csv
import math
import os
import statistics
from collections import defaultdict
from datetime import date, datetime, timedelta

BASE_LO, BASE_HI = -35, -8
WIN_LO, WIN_HI = -7, 7
ALERT_LO, ALERT_HI = -7, 3
MIN_BASE_DAYS = 5
BINS = [(-7, -4), (-3, -1), (0, 3), (4, 7)]


def parse_onset(s):
    s = (s or "").strip()
    if not s:
        return None
    try:
        m, d, y = (int(x) for x in s.split("/"))
        return date(y, m, d)
    except ValueError:
        return None


def to_float(s):
    try:
        v = float(s)
    except (TypeError, ValueError):
        return None
    return v if math.isfinite(v) else None


def load_participants(path):
    onset = {}
    with open(path, newline="", encoding="utf-8") as f:
        for r in csv.DictReader(f):
            onset[r["user_code"]] = parse_onset(r.get("symptoms_onset"))
    return onset


def load_hrv(path, morning_only=False):
    """user -> {day: mean ln(rmssd)}"""
    acc = defaultdict(lambda: defaultdict(list))
    with open(path, newline="", encoding="utf-8") as f:
        for r in csv.DictReader(f):
            if morning_only and (r.get("time_of_day") or "").strip() != "morning":
                continue
            v = to_float(r.get("rmssd"))
            if v is None or v <= 0:
                continue
            try:
                d = datetime.strptime(r["measurement_datetime"][:10], "%Y-%m-%d").date()
            except (KeyError, ValueError):
                continue
            acc[r["user_code"]][d].append(math.log(v))
    return {u: {d: statistics.fmean(v) for d, v in days.items()} for u, days in acc.items()}


def load_wearable_rhr(path):
    out = defaultdict(dict)
    with open(path, newline="", encoding="utf-8") as f:
        for r in csv.DictReader(f):
            v = to_float(r.get("resting_pulse"))
            if v is None or v <= 20 or v >= 150:
                continue
            try:
                d = datetime.strptime(r["day"][:10], "%Y-%m-%d").date()
            except (KeyError, ValueError):
                continue
            out[r["user_code"]][d] = v
    return dict(out)


def baseline_stats(series, anchor, mad_floor):
    vals = [v for d, v in series.items() if BASE_LO <= (d - anchor).days <= BASE_HI]
    if len(vals) < MIN_BASE_DAYS:
        return None
    med = statistics.median(vals)
    mad = statistics.median([abs(v - med) for v in vals])
    scale = max(1.4826 * mad, mad_floor)
    return med, scale


def window_z(series, anchor, mad_floor):
    """{rel_day: z} for WIN_LO..WIN_HI, or None if baseline insufficient."""
    bs = baseline_stats(series, anchor, mad_floor)
    if bs is None:
        return None
    med, scale = bs
    out = {}
    for d, v in series.items():
        rel = (d - anchor).days
        if WIN_LO <= rel <= WIN_HI:
            out[rel] = (v - med) / scale
    return out


def fmt_share(k, n):
    return f"{k}/{n} ({100.0 * k / n:.1f}%)" if n else "n/a (n=0)"


def report_signal(name, zs_by_user, direction, mild, strong):
    """direction -1: drop is bad (HRV); +1: rise is bad (RHR)."""
    print(f"\n--- {name}: z relative to days {BASE_LO}..{BASE_HI} baseline ---")
    print(f"users with enough baseline (>= {MIN_BASE_DAYS} days): {len(zs_by_user)}")
    if not zs_by_user:
        return
    cmp_mild = (lambda z: z < -mild) if direction < 0 else (lambda z: z > mild)
    cmp_strong = (lambda z: z < -strong) if direction < 0 else (lambda z: z > strong)
    sign = "<" if direction < 0 else ">"
    print(f"{'bin':>10} {'n_users':>8} {'median z':>9} {'p25':>7} {'p75':>7}   share user-mean z {sign} {direction * mild:+.1f}")
    for lo, hi in BINS:
        per_user = []
        for zs in zs_by_user.values():
            vals = [z for rel, z in zs.items() if lo <= rel <= hi]
            if vals:
                per_user.append(statistics.fmean(vals))
        n = len(per_user)
        if n == 0:
            print(f"{lo:>4}..{hi:<4} {0:>8}   n/a")
            continue
        med = statistics.median(per_user)
        if n >= 4:
            q = statistics.quantiles(per_user, n=4)
            iqr = f"{q[0]:>+7.2f} {q[2]:>+7.2f}"
        else:
            iqr = f"{'n/a':>7} {'n/a':>7}"
        k = sum(1 for z in per_user if cmp_mild(z))
        print(f"{lo:>4}..{hi:<4} {n:>8} {med:>+9.2f} {iqr}   {fmt_share(k, n)}")
    with_data = [zs for zs in zs_by_user.values()
                 if any(ALERT_LO <= rel <= ALERT_HI for rel in zs)]
    k = sum(1 for zs in with_data
            if any(cmp_strong(z) for rel, z in zs.items() if ALERT_LO <= rel <= ALERT_HI))
    ndays = [sum(1 for rel in zs if ALERT_LO <= rel <= ALERT_HI) for zs in with_data]
    print(f"any day z {sign} {direction * strong:+.1f} within {ALERT_LO}..{ALERT_HI}: "
          f"{fmt_share(k, len(with_data))} of users with >=1 day in that window "
          f"(median measured days in window: {statistics.median(ndays) if ndays else 0})")


def healthy_reference(series_by_user, users, direction, strong, mad_floor):
    """Pseudo-onset = last measured day - ALERT_HI, so the alert window
    (ALERT_LO..ALERT_HI) ends on the user's last measurement day and the
    baseline is days BASE_LO..BASE_HI before the pseudo-onset (same geometry
    as the symptomatic analysis). Deterministic, no randomness."""
    cmp_strong = (lambda z: z < -strong) if direction < 0 else (lambda z: z > strong)
    n = k = 0
    ndays = []
    for u in users:
        s = series_by_user.get(u)
        if not s:
            continue
        anchor = max(s) - timedelta(days=ALERT_HI)
        zs = window_z(s, anchor, mad_floor)
        if zs is None:
            continue
        w = [z for rel, z in zs.items() if ALERT_LO <= rel <= ALERT_HI]
        if not w:
            continue
        n += 1
        ndays.append(len(w))
        if any(cmp_strong(z) for z in w):
            k += 1
    return n, k, ndays


def run_signal(label, series_by_user, onset, direction, mild, strong, mad_floor):
    ill_users = [u for u, d in onset.items() if d is not None]
    zs_by_user = {}
    for u in ill_users:
        s = series_by_user.get(u)
        if not s:
            continue
        zs = window_z(s, onset[u], mad_floor)
        if zs is not None:
            zs_by_user[u] = zs
    n_ill_with_data = sum(1 for u in ill_users if series_by_user.get(u))
    print(f"\n===== {label} =====")
    print(f"users with any data: {len(series_by_user)}; with onset and any data: {n_ill_with_data}")
    first_rel = [(min(series_by_user[u]) - onset[u]).days for u in ill_users if series_by_user.get(u)]
    any_base = sum(1 for u in ill_users if series_by_user.get(u) and any(
        BASE_LO <= (d - onset[u]).days <= BASE_HI for d in series_by_user[u]))
    if first_rel:
        print(f"onset users: first measured day relative to onset, median {statistics.median(first_rel):+.0f} d; "
              f"measuring before onset: {fmt_share(sum(1 for r in first_rel if r < 0), len(first_rel))}; "
              f">=1 day in baseline window: {any_base}")
    report_signal(label, zs_by_user, direction, mild, strong)
    healthy = [u for u, d in onset.items() if d is None]
    n, k, ndays = healthy_reference(series_by_user, healthy, direction, strong, mad_floor)
    sign = "<" if direction < 0 else ">"
    print(f"healthy reference (no onset; window = last {ALERT_HI - ALERT_LO + 1} days ending at last "
          f"measurement, baseline {BASE_LO}..{BASE_HI} before pseudo-onset): any day z {sign} "
          f"{direction * strong:+.1f}: {fmt_share(k, n)} "
          f"(median measured days in window: {statistics.median(ndays) if ndays else 0})")


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--data-dir", required=True)
    a = ap.parse_args()
    dd = os.path.expanduser(a.data_dir)
    onset = load_participants(os.path.join(dd, "participants.csv"))
    print("Welltory hrv-covid19 illness validation (aggregated only; research use)")
    print(f"participants total: {len(onset)}; with symptoms_onset: "
          f"{sum(1 for d in onset.values() if d is not None)}")

    hrv_all = load_hrv(os.path.join(dd, "hrv_measurements.csv"))
    run_signal("ln RMSSD, all measurements (daily mean)", hrv_all, onset, -1, 1.0, 1.5, 0.05)
    hrv_morning = load_hrv(os.path.join(dd, "hrv_measurements.csv"), morning_only=True)
    run_signal("ln RMSSD, time_of_day=='morning' only (daily mean)", hrv_morning, onset, -1, 1.0, 1.5, 0.05)

    rhr = load_wearable_rhr(os.path.join(dd, "wearables.csv"))
    run_signal("resting_pulse from wearables.csv (bpm)", rhr, onset, +1, 1.0, 1.5, 1.0)


if __name__ == "__main__":
    main()
