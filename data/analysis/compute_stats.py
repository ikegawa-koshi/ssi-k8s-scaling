#!/usr/bin/env python3
"""
Assemble the 10-trial scaling-fit dataset (IV=32) and reproduce the statistics
reported in the paper.

The Holder-scaling fit at IV=32 uses 10 trials per H per workload:
  trials 1-3  : the IV=32 slice of the full-grid rate sweep (experiment1_fullgrid)
  trials 4-10 : the dedicated Holder-scaling rate sweep      (experiment2_holderscaling)
This script merges both into a single, self-contained table so readers do not
have to combine the two experiments by hand.

Inputs (relative to this script):
  ../experiment1_fullgrid/{vc,vp}_trial{1,2,3}.csv
  ../experiment2_holderscaling/sweep_summary.csv

Outputs:
  ../scaling_fit_iv32.csv          # 10-trial rate-sweep at IV=32 (VC+VP), with an `origin` column
  ../derived/peaks_per_trial.csv   # peak TPS per (workload, H, trial)
  printed: 10%-trimmed means per H, the (H=16) 3-full-grid-trial spread,
           and the paired test for the VC H=24 vs H=32 decline.

Requires: numpy, scipy.
"""
import os, csv, statistics as st
from collections import defaultdict
import numpy as np
from scipy import stats

HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.dirname(HERE)
E1 = os.path.join(DATA, "experiment1_fullgrid")
E2 = os.path.join(DATA, "experiment2_holderscaling")
IV = 32
H_LEVELS = [1, 4, 8, 16, 24, 32]
COLS = ["rate_target", "rate_actual", "tps", "p50", "p95", "p99", "mean_lat", "success_rate"]


def assemble():
    """Merge full-grid (IV=32 slice) and Holder-scaling into one 10-trial table."""
    out = []  # dicts: workload, trial, origin, h, + COLS
    for w in ("vc", "vp"):
        # trials 1-3: full grid, IV=32 slice
        for t in (1, 2, 3):
            for r in csv.DictReader(open(os.path.join(E1, f"{w}_trial{t}.csv"))):
                if int(r["iv"]) == IV and int(r["h"]) in H_LEVELS:
                    out.append({"workload": w, "trial": t, "origin": "fullgrid",
                                "h": int(r["h"]), **{c: r[c] for c in COLS}})
        # trials 4-10: Holder-scaling (sweep trial vc_t1..t7 -> global 4..10)
        for r in csv.DictReader(open(os.path.join(E2, "sweep_summary.csv"))):
            if not r["trial_id"].startswith(f"{w}_t"):
                continue
            if int(r["iv"]) == IV and int(r["h"]) in H_LEVELS:
                gt = 3 + int(r["trial_id"].split("t")[1])  # t1->4 ... t7->10
                out.append({"workload": w, "trial": gt, "origin": "holderscaling",
                            "h": int(r["h"]), **{c: r[c] for c in COLS}})
    return out


def write_csv(path, fieldnames, rows):
    with open(path, "w", newline="") as f:
        wri = csv.DictWriter(f, fieldnames=fieldnames)
        wri.writeheader()
        wri.writerows(rows)


def trimmed_mean(x):
    s = sorted(x)
    return st.mean(s[1:-1]) if len(s) > 2 else st.mean(s)


# ---- 1) write the consolidated 10-trial dataset ----
rows = assemble()
fieldnames = ["workload", "trial", "origin", "h"] + COLS
write_csv(os.path.join(DATA, "scaling_fit_iv32.csv"), fieldnames, rows)
print("wrote scaling_fit_iv32.csv  (rows:", len(rows), ")")

# ---- 2) peak per (workload, trial, H) = max TPS over the rate sweep ----
peakmap = defaultdict(lambda: defaultdict(list))  # (w,H) -> trial -> [tps]
origin = {}
for r in rows:
    peakmap[(r["workload"], r["h"])][r["trial"]].append(float(r["tps"]))
    origin[r["trial"]] = r["origin"]
peaks = {k: {t: max(v) for t, v in d.items()} for k, d in peakmap.items()}

os.makedirs(os.path.join(DATA, "derived"), exist_ok=True)
prows = []
for (w, H), d in sorted(peaks.items()):
    for t in sorted(d):
        prows.append({"workload": w, "H": H, "trial": t,
                      "origin": origin[t], "peak_tps": f"{d[t]:.3f}"})
write_csv(os.path.join(DATA, "derived", "peaks_per_trial.csv"),
          ["workload", "H", "trial", "origin", "peak_tps"], prows)
print("wrote derived/peaks_per_trial.csv")

# ---- 3) reproduce the reported statistics ----
print("\n10%-trimmed mean of peak TPS per H (IV=32):")
for w in ("vc", "vp"):
    print("  " + w + ": " + ", ".join(
        f"H{H}={trimmed_mean(list(peaks[(w,H)].values())):.1f}(n={len(peaks[(w,H)])})"
        for H in H_LEVELS))

fg16 = [peaks[("vc", 16)][t] for t in (1, 2, 3)]
print("\nR2-3  VC full-grid peaks at H=16:", [f"{v:.1f}" for v in fg16],
      f"-> median={st.median(fg16):.1f}, range={max(fg16)-min(fg16):.1f} "
      f"({(max(fg16)-min(fg16))/st.median(fg16)*100:.0f}% of median)")

ts = sorted(set(peaks[("vc", 24)]) & set(peaks[("vc", 32)]))
a = np.array([peaks[("vc", 24)][t] for t in ts])
b = np.array([peaks[("vc", 32)][t] for t in ts])
t_stat, p_t = stats.ttest_rel(a, b)
w_stat, p_w = stats.wilcoxon(a, b)
# unpaired tests too: trial order was independently randomized
p_welch = stats.ttest_ind(a, b, equal_var=False).pvalue
p_mw = stats.mannwhitneyu(a, b, alternative="two-sided").pvalue
print(f"\nR2-4  VC H=24 vs H=32 (n={len(ts)}): mean diff={(a-b).mean():.2f} TPS")
print(f"      paired:   t-test p={p_t:.4f}; Wilcoxon p={p_w:.4f}")
print(f"      unpaired: Welch p={p_welch:.4f}; Mann-Whitney p={p_mw:.4f}")
print(f"      significant@0.05={p_t<0.05}")
