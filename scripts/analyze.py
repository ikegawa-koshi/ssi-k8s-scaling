#!/usr/bin/env python3
"""Analyze webhook logs from SSI performance experiments.

Processes JSONL webhook logs to extract:
- VC issuance: counts credential_acked (success) and abandoned (failure)
- VP verification: counts done+verified=true (success) and abandoned (failure)
- Throughput (TPS) from stable-state window
- Latency distribution (p50, p95, p99) per operation
- Regression models with R², RMSE

Usage:
    python3 analyze.py --results-dir ./results/run_YYYYMMDD_HHMMSS
"""

import argparse
import glob
import json
import os
import sys
from collections import defaultdict

try:
    import numpy as np
except ImportError:
    print("numpy required: pip install numpy")
    sys.exit(1)


def parse_webhook_log(filepath):
    """Parse a JSONL webhook log file and return all events."""
    events = []
    with open(filepath) as f:
        for line_no, line in enumerate(f, 1):
            line = line.strip()
            if not line:
                continue
            try:
                events.append(json.loads(line))
            except json.JSONDecodeError:
                pass  # Skip malformed lines
    return events


def analyze_vc_log(events, warmup_pct=0.1, warmup_n=None):
    """Analyze VC issuance events.

    Key events:
    - topic=issue_credential_v2_0: state transitions
      - state=offer-sent (request sent)
      - state=credential-issued (IV issued)
      - state=done (completed)
    - topic=issue_credential_v2_0_indy: lower-level
    """
    # Group by thread_id to track each VC lifecycle
    # Only use issue_credential_v2_0 topic (not _indy sub-topic which has
    # different cred_ex_ids per role and would inflate operation count)
    by_thread = defaultdict(list)
    for e in events:
        p = e.get("payload", {})
        topic = e.get("topic", "")
        if topic != "issue_credential_v2_0":
            continue
        thread_id = p.get("thread_id") or p.get("cred_ex_id", "unknown")
        by_thread[thread_id].append({
            "t": e["t"],
            "state": p.get("state", "unknown"),
            "topic": topic,
        })

    # Classify each VC operation
    # Matches past experiment (compare_vc_v3.py):
    #   start = offer-sent (Issuer)
    #   end   = credential-received (Holder)
    #   This measures the time until Holder receives the credential,
    #   NOT including the storage step (done).
    operations = []
    for thread_id, evts in by_thread.items():
        evts.sort(key=lambda x: x["t"])
        states = [e["state"] for e in evts]
        first_t = evts[0]["t"]

        # End time = credential-received (Holder receives credential)
        cred_recv_times = [e["t"] for e in evts if e["state"] == "credential-received"]
        if cred_recv_times:
            last_t = max(cred_recv_times)
        else:
            # Fallback: last done event
            done_times = [e["t"] for e in evts if e["state"] == "done"]
            last_t = max(done_times) if done_times else evts[-1]["t"]

        # Success = credential-received exists (Holder got the credential)
        failed = "abandoned" in states
        success = "credential-received" in states and not failed

        operations.append({
            "thread_id": thread_id,
            "start": first_t,
            "end": last_t,
            "duration": last_t - first_t,
            "success": success,
            "states": states,
        })

    return _compute_metrics(operations, warmup_pct, warmup_n)


def analyze_vp_log(events, warmup_pct=0.1, warmup_n=None):
    """Analyze VP verification events.

    Key events:
    - topic=present_proof_v2_0: state transitions
      - state=request-sent (verifier sent request)
      - state=presentation-received (verifier received presentation)
      - state=done, verified=true (success)
      - state=abandoned (failure)
    """
    by_thread = defaultdict(list)
    for e in events:
        p = e.get("payload", {})
        topic = e.get("topic", "")
        if topic != "present_proof_v2_0":
            continue
        thread_id = p.get("thread_id") or p.get("pres_ex_id", "unknown")
        by_thread[thread_id].append({
            "t": e["t"],
            "state": p.get("state", "unknown"),
            "verified": p.get("verified"),
            "topic": topic,
        })

    operations = []
    for thread_id, evts in by_thread.items():
        evts.sort(key=lambda x: x["t"])
        states = [e["state"] for e in evts]
        first_t = evts[0]["t"]
        last_t = evts[-1]["t"]

        verified = any(e.get("verified") == "true" or e.get("verified") is True
                       for e in evts)
        done = "done" in states
        failed = "abandoned" in states

        operations.append({
            "thread_id": thread_id,
            "start": first_t,
            "end": last_t,
            "duration": last_t - first_t,
            "success": done and verified,
            "verified": verified,
            "failed": failed,
            "states": states,
        })

    return _compute_metrics(operations, warmup_pct, warmup_n)


def _compute_metrics(operations, warmup_pct, warmup_n_override=None):
    """Compute throughput, latency, success rate from operations list."""
    if not operations:
        return {"count": 0, "success": 0, "failed": 0, "throughput": 0}

    # Sort by start time
    operations.sort(key=lambda o: o["start"])
    total = len(operations)
    success_ops = [o for o in operations if o["success"]]
    failed_ops = [o for o in operations if not o["success"]]

    # Trim warmup (first/last N ops or N%)
    if warmup_n_override is not None:
        warmup_n = warmup_n_override
    else:
        warmup_n = max(1, int(total * warmup_pct))
    stable = operations[warmup_n:-warmup_n] if len(operations) > 2 * warmup_n else operations
    stable_success = [o for o in stable if o["success"]]

    # Throughput from stable window
    if len(stable_success) >= 2:
        window = stable_success[-1]["end"] - stable_success[0]["start"]
        throughput = len(stable_success) / window if window > 0 else 0
    else:
        throughput = 0

    # Latency from successful operations
    if stable_success:
        durations = np.array([o["duration"] for o in stable_success])
        latency = {
            "p50": round(float(np.percentile(durations, 50)), 4),
            "p95": round(float(np.percentile(durations, 95)), 4),
            "p99": round(float(np.percentile(durations, 99)), 4),
            "mean": round(float(np.mean(durations)), 4),
            "std": round(float(np.std(durations)), 4),
            "min": round(float(np.min(durations)), 4),
            "max": round(float(np.max(durations)), 4),
        }
    else:
        latency = {}

    return {
        "total": total,
        "success": len(success_ops),
        "failed": len(failed_ops),
        "success_rate": round(len(success_ops) / total * 100, 2) if total > 0 else 0,
        "throughput": round(throughput, 3),
        "latency": latency,
        "stable_window_ops": len(stable_success),
    }


def compute_effective_send_rate(events, window_sec=1.0):
    """Compute effective send rate from offer-sent event timestamps.

    Works regardless of how many sender processes were used.
    Returns list of (time_offset, rate) tuples for each window.
    """
    offer_times = sorted(
        e["t"] for e in events
        if e.get("topic") == "issue_credential_v2_0"
        and e.get("payload", {}).get("state") == "offer-sent"
        and e.get("payload", {}).get("role") == "issuer"
    )
    if len(offer_times) < 2:
        return [], 0

    t0 = offer_times[0]
    t_max = offer_times[-1]
    duration = t_max - t0

    # Bin into windows
    windows = []
    t = t0
    while t < t_max:
        count = sum(1 for ot in offer_times if t <= ot < t + window_sec)
        windows.append((round(t - t0, 1), round(count / window_sec, 1)))
        t += window_sec

    overall_rate = len(offer_times) / duration if duration > 0 else 0
    return windows, round(overall_rate, 2)


def analyze_ramp(events, steps, warmup_pct=0.10):
    """Analyze ramp-up experiment results (per-step reference data).

    NOTE: Per-step TPS/eff_send_rate are REFERENCE values only.
    When IV is saturated, offer-sent events are delayed by the asyncio queue,
    causing them to spill across step boundaries. This makes per-step metrics
    unreliable at high rates. Use analyze_vc_log() for the authoritative
    overall TPS/latency.

    The ramp's role is to progressively increase load until saturation.
    Per-step data is useful for identifying the saturation point, but the
    overall analysis (across all steps) provides the correct peak TPS.

    Args:
        events: list of webhook events (from parse_webhook_log)
        steps: list of step dicts from send_ramp() result, each with
               t_start, t_end, rate_target, rate_actual
        warmup_pct: fraction of completed ops to trim for latency calculation

    Returns:
        list of per-step metrics dicts (reference values)
    """
    # Parse operations (same as analyze_vc_log)
    by_thread = defaultdict(list)
    for e in events:
        p = e.get("payload", {})
        topic = e.get("topic", "")
        if topic != "issue_credential_v2_0":
            continue
        thread_id = p.get("thread_id") or p.get("cred_ex_id", "unknown")
        by_thread[thread_id].append({
            "t": e["t"],
            "state": p.get("state", "unknown"),
        })

    operations = []
    for thread_id, evts in by_thread.items():
        evts.sort(key=lambda x: x["t"])
        states = [e["state"] for e in evts]
        first_t = evts[0]["t"]
        cred_recv_times = [e["t"] for e in evts if e["state"] == "credential-received"]
        if cred_recv_times:
            last_t = max(cred_recv_times)
        else:
            done_times = [e["t"] for e in evts if e["state"] == "done"]
            last_t = max(done_times) if done_times else evts[-1]["t"]

        failed = "abandoned" in states
        success = "credential-received" in states and not failed
        operations.append({
            "start": first_t,
            "end": last_t,
            "duration": last_t - first_t,
            "success": success,
        })

    if not operations or not steps:
        return []

    # Collect offer-sent timestamps (issuer side) for input rate
    offer_sent_times = sorted(
        e["t"] for e in events
        if e.get("topic") == "issue_credential_v2_0"
        and e.get("payload", {}).get("state") == "offer-sent"
        and e.get("payload", {}).get("role") == "issuer"
    )

    # Align sender-relative times to absolute webhook times.
    # t0 = first offer-sent timestamp (most reliable anchor point)
    if offer_sent_times:
        t0 = offer_sent_times[0]
    else:
        t0 = min(o["start"] for o in operations)

    # Pre-filter successful operations
    all_success = [o for o in operations if o["success"]]

    step_results = []
    for step in steps:
        t_start = step["t_start"]
        t_end = step["t_end"]
        step_dur = t_end - t_start
        if step_dur <= 0:
            continue

        # Input rate: offer-sent events in full step window (no trim)
        offers_in_window = [
            ot for ot in offer_sent_times
            if t_start <= (ot - t0) < t_end
        ]
        eff_send_rate = round(len(offers_in_window) / step_dur, 2)

        # Output rate: operations that COMPLETED in full step window (no trim)
        completed_in_window = [
            o for o in all_success
            if t_start <= (o["end"] - t0) < t_end
        ]
        tps = round(len(completed_in_window) / step_dur, 2)

        # Failed: operations that started in this step and failed
        started_in_step = [
            o for o in operations
            if t_start <= (o["start"] - t0) < t_end
        ]
        failed_in_step = [o for o in started_in_step if not o["success"]]
        total = len(completed_in_window) + len(failed_in_step)
        success_count = len(completed_in_window)
        failed_count = len(failed_in_step)

        # Latency: from completed ops, with warmup trim (by count)
        if completed_in_window:
            completed_in_window.sort(key=lambda o: o["end"])
            n_trim = max(1, int(len(completed_in_window) * warmup_pct))
            if len(completed_in_window) > 2 * n_trim:
                trimmed = completed_in_window[n_trim:-n_trim]
            else:
                trimmed = completed_in_window
            durations = np.array([o["duration"] for o in trimmed])
            latency = {
                "p50": round(float(np.percentile(durations, 50)), 4),
                "p95": round(float(np.percentile(durations, 95)), 4),
                "p99": round(float(np.percentile(durations, 99)), 4),
                "mean": round(float(np.mean(durations)), 4),
            }
        else:
            latency = {}

        step_results.append({
            "rate_target": step["rate_target"],
            "rate_actual": step["rate_actual"],
            "eff_send_rate": eff_send_rate,
            "ops_sent": step["ops_sent"],
            "total": total,
            "success": success_count,
            "failed": failed_count,
            "success_rate": round(success_count / total * 100, 2) if total > 0 else 0,
            "tps": tps,
            "latency": latency,
        })

    return step_results


def fit_regression(x, y):
    """Fit linear and quadratic models."""
    x, y = np.array(x, dtype=float), np.array(y, dtype=float)
    ss_tot = np.sum((y - np.mean(y)) ** 2)
    if ss_tot == 0:
        return {}
    models = {}
    for deg, name in [(1, "linear"), (2, "quadratic")]:
        c = np.polyfit(x, y, deg)
        pred = np.polyval(c, x)
        r2 = 1 - np.sum((y - pred) ** 2) / ss_tot
        rmse = float(np.sqrt(np.mean((y - pred) ** 2)))
        if deg == 1:
            eq = f"y = {c[0]:.4f}x + {c[1]:.4f}"
        else:
            eq = f"y = {c[0]:.4f}x^2 + {c[1]:.4f}x + {c[2]:.4f}"
        models[name] = {"eq": eq, "coeffs": c.tolist(),
                        "R2": round(r2, 6), "RMSE": round(rmse, 6)}
    return models


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--results-dir", required=True)
    parser.add_argument("--warmup-pct", type=float, default=0.1,
                        help="Fraction of operations to discard as warmup (0.1 = 10%%)")
    parser.add_argument("--warmup-n", type=int, default=None,
                        help="Number of operations to discard from start/end (overrides --warmup-pct)")
    args = parser.parse_args()

    out_dir = os.path.join(args.results_dir, "analysis")
    os.makedirs(out_dir, exist_ok=True)

    # Find all webhook log files
    log_files = sorted(glob.glob(os.path.join(args.results_dir, "*.jsonl")))
    if not log_files:
        print(f"No .jsonl files found in {args.results_dir}")
        sys.exit(1)

    print(f"Found {len(log_files)} log files")
    all_metrics = []

    for lf in log_files:
        basename = os.path.basename(lf).replace(".jsonl", "")
        # Parse: vc_iv4_h8 or vp_iv4_h8
        parts = basename.split("_")
        if len(parts) < 3:
            continue
        workload = parts[0]  # vc or vp
        iv_n = int(parts[1].replace("iv", ""))
        h_n = int(parts[2].replace("h", ""))

        print(f"\n  {basename}: {workload} I/V={iv_n} H={h_n}")
        events = parse_webhook_log(lf)
        print(f"    Total webhook events: {len(events)}")

        if workload == "vc":
            metrics = analyze_vc_log(events, args.warmup_pct, args.warmup_n)
        elif workload == "vp":
            metrics = analyze_vp_log(events, args.warmup_pct, args.warmup_n)
        else:
            continue

        print(f"    Operations: {metrics['total']} "
              f"(success={metrics['success']}, failed={metrics['failed']}, "
              f"rate={metrics['success_rate']}%)")
        print(f"    Throughput: {metrics['throughput']} TPS")
        if metrics.get("latency"):
            lat = metrics["latency"]
            print(f"    Latency: p50={lat['p50']}s p95={lat['p95']}s p99={lat['p99']}s")

        entry = {
            "workload": workload,
            "iv_replicas": iv_n,
            "holder_replicas": h_n,
            **metrics,
        }
        all_metrics.append(entry)

    # Save metrics
    with open(os.path.join(out_dir, "all_metrics.json"), "w") as f:
        json.dump(all_metrics, f, indent=2)

    # CSV summary
    csv_path = os.path.join(out_dir, "summary.csv")
    with open(csv_path, "w") as f:
        f.write("workload,iv,holder,total,success,failed,success_rate,"
                "throughput_tps,p50,p95,p99,mean_lat\n")
        for m in all_metrics:
            lat = m.get("latency", {})
            f.write(f"{m['workload']},{m['iv_replicas']},{m['holder_replicas']},"
                    f"{m['total']},{m['success']},{m['failed']},{m['success_rate']},"
                    f"{m['throughput']},{lat.get('p50','')},{lat.get('p95','')},"
                    f"{lat.get('p99','')},{lat.get('mean','')}\n")
    print(f"\nCSV: {csv_path}")

    # Regression analysis
    print("\n=== Regression Analysis ===")
    for wl in ["vc", "vp"]:
        pts = [m for m in all_metrics if m["workload"] == wl and m["throughput"] > 0]
        if len(pts) < 3:
            continue
        holders = [p["holder_replicas"] for p in pts]
        tps = [p["throughput"] for p in pts]
        models = fit_regression(holders, tps)
        print(f"\n  {wl} (throughput vs holders):")
        for name, m in models.items():
            print(f"    {name}: {m['eq']}  R²={m['R2']}  RMSE={m['RMSE']}")

    print(f"\nAll results saved to {out_dir}/")


if __name__ == "__main__":
    main()
