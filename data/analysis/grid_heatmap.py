#!/usr/bin/env python3
"""
Reproduce the Experiment 1 full-grid heatmap: the 3-trial median of the peak
throughput for each (IV, H) cell at D=1, for VC issuance and VP verification.
This is the data behind the IV x H heatmap figure in the paper.

Peak of a (trial, cell) = max TPS over the rate sweep.
Cell value = median of the three trial peaks (the paper's Experiment 1 uses the
3-trial median for this coarse grid).

Input (relative to this script):
    ../experiment1_fullgrid/{vc,vp}_trial{1,2,3}.csv

Output:
    ../derived/grid_peaks.csv     (workload, iv, h, t1, t2, t3, median)
    printed VC and VP grids.

Requires: python3 only (no third-party dependencies).
"""
import os, csv, statistics as st
from collections import defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.dirname(HERE)
E1 = os.path.join(DATA, "experiment1_fullgrid")


def cell_peaks(w):
    """(iv, h) -> {trial: peak TPS} for trials 1..3."""
    out = defaultdict(dict)
    for t in (1, 2, 3):
        d = defaultdict(list)
        for r in csv.DictReader(open(os.path.join(E1, f"{w}_trial{t}.csv"))):
            d[(int(r["iv"]), int(r["h"]))].append(float(r["tps"]))
        for k, v in d.items():
            out[k][t] = max(v)
    return out


def main():
    rows, grids = [], {}
    for w in ("vc", "vp"):
        cp = cell_peaks(w)
        ivs = sorted({iv for iv, _ in cp})
        hs = sorted({h for _, h in cp})
        grid = {}
        for (iv, h), tr in cp.items():
            peaks = [tr[t] for t in sorted(tr)]
            med = st.median(peaks)
            grid[(iv, h)] = med
            rows.append({"workload": w, "iv": iv, "h": h,
                         **{f"t{t}": f"{tr[t]:.2f}" for t in sorted(tr)},
                         "median": f"{med:.2f}"})
        grids[w] = (ivs, hs, grid)

    os.makedirs(os.path.join(DATA, "derived"), exist_ok=True)
    with open(os.path.join(DATA, "derived", "grid_peaks.csv"), "w", newline="") as f:
        wri = csv.DictWriter(f, fieldnames=["workload", "iv", "h", "t1", "t2", "t3", "median"])
        wri.writeheader()
        wri.writerows(rows)
    print("wrote derived/grid_peaks.csv\n")

    for w, label in (("vc", "VC issuance"), ("vp", "VP verification")):
        ivs, hs, grid = grids[w]
        print(f"== {label}: 3-trial median peak TPS (rows = IV, cols = H) ==")
        print("  IV\\H" + "".join(f"{h:>8}" for h in hs))
        for iv in ivs:
            print(f"  {iv:>4}" + "".join(f"{grid.get((iv, h), float('nan')):>8.1f}" for h in hs))
        print()

    vc = grids["vc"][2]
    print(f"Check: VC (IV=32, H=16) 3-trial median = {vc[(32, 16)]:.1f} "
          f"(the paper reports 184.3 for this cell)")


if __name__ == "__main__":
    main()
