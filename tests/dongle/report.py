#!/usr/bin/env python3
"""Compare every tested dongle side by side and flag outliers.

    python3 report.py [results_dir] [--ref LABEL] [--all] [--csv out.csv]

results_dir  default ~/dongle-results (what dongle-test.sh writes)
--ref LABEL  compare against this dongle (e.g. a known-good one tested the
             same way) instead of the median of all dongles
--all        list every run, not just the latest per dongle

A cell gets "!" when it is an outlier against the reference:
RSSI more than RSSI_DB (6) dB weaker, or throughput below TPUT_FRAC (70 %).
These catch a bad antenna/RF joint even when the absolute limits pass.
"""
import argparse
import csv
import os
import statistics
import sys

RSSI_DB = 6.0
TPUT_FRAC = 0.70


def load(path):
    d = {}
    with open(path) as f:
        for line in f:
            if "=" in line:
                k, v = line.rstrip("\n").split("=", 1)
                d[k] = v
    return d


def num(v):
    try:
        return float(v)
    except (TypeError, ValueError):
        return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("root", nargs="?", default=os.path.expanduser("~/dongle-results"))
    ap.add_argument("--ref")
    ap.add_argument("--all", action="store_true")
    ap.add_argument("--csv")
    a = ap.parse_args()

    runs = []
    for label in sorted(os.listdir(a.root)) if os.path.isdir(a.root) else []:
        ldir = os.path.join(a.root, label)
        stamps = sorted(s for s in os.listdir(ldir) if os.path.isfile(os.path.join(ldir, s, "result.env")))
        for s in stamps if a.all else stamps[-1:]:
            runs.append(load(os.path.join(ldir, s, "result.env")))
    if not runs:
        sys.exit("no results under %s" % a.root)

    links = sorted({k.split("_")[0][4:] for r in runs for k in r if k.startswith("link") and k[4:5].isdigit()})
    cols = ["label", "run", "overall", "golden_port", "usb_port", "usb_speed", "fw_version", "chip_mac", "reprobe_ok"]
    metric = {}  # column -> "rssi" | "tput"
    for n in links:
        for c, kind in (("link%s_scan_rssi" % n, "rssi"), ("link%s_rssi" % n, "rssi"), ("link%s_golden_rssi" % n, "rssi"),
                        ("link%s_up_mbps" % n, "tput"), ("link%s_down_mbps" % n, "tput")):
            if any(c in r for r in runs):
                cols.append(c)
                metric[c] = kind
    for c, kind in (("soak_median_mbps", "tput"), ("soak_loss", None), ("soak_max_soc_temp", None),
                    ("manual_idle_ma", None), ("manual_tx_ma", None), ("manual_temp_c", None)):
        if any(c in r for r in runs):
            cols.append(c)
            if kind:
                metric[c] = kind

    ref = {}
    ref_runs = [r for r in runs if r.get("label") == a.ref] if a.ref else runs
    if a.ref and not ref_runs:
        sys.exit("no run for --ref %s" % a.ref)
    for c in metric:
        vals = [num(r.get(c)) for r in ref_runs]
        vals = [v for v in vals if v is not None]
        if vals:
            ref[c] = statistics.median(vals)

    def cell(r, c):
        v = r.get(c, "")
        x = num(v)
        if c in ref and x is not None:
            if metric[c] == "rssi" and x < ref[c] - RSSI_DB:
                return v + "!"
            if metric[c] == "tput" and x < ref[c] * TPUT_FRAC:
                return v + "!"
        return v

    table = [cols] + [[cell(r, c) for c in cols] for r in runs]
    table.append(["(ref: %s)" % (a.ref or "median")] + ["" for _ in cols[1:]])
    for i, c in enumerate(cols):
        if c in ref:
            table[-1][i] = "%g" % ref[c]

    # Print transposed: one row per metric, one column per dongle (fits a terminal).
    tr = list(zip(*table))
    w = [max(len(str(x)) for x in col) for col in zip(*tr)]
    for row in tr:
        print("  ".join(str(x).ljust(w[i]) for i, x in enumerate(row)))
    flagged = [r["label"] for r in runs if any(cell(r, c).endswith("!") for c in metric)]
    failed = [r["label"] for r in runs if r.get("overall") != "PASS"]
    print("\nFAILED: %s" % (", ".join(failed) or "none"))
    print("Outliers (! = >%g dB weaker or <%d%% throughput vs ref): %s"
          % (RSSI_DB, TPUT_FRAC * 100, ", ".join(flagged) or "none"))

    if a.csv:
        with open(a.csv, "w", newline="") as f:
            csv.writer(f).writerows(table)
        print("Wrote %s" % a.csv)


if __name__ == "__main__":
    main()
