#!/usr/bin/env python3
"""Collect PostgreSQL wallet statistics from Holder DB instances.

Connects to each holder-db-{N} via kubectl port-forward and collects:
- Table row counts and sizes for Askar wallet tables (items, items_tags)
- Per-database (per-wallet) breakdown

Inspired by ACA-Py's demo/runners/support/agent.py PostgreSQL stats collection.

Usage:
    python3 collect_db_stats.py --holder-dbs holder-db-0,holder-db-1 \
        --output results/run_xxx/iv2_h4_db_stats.json

    python3 collect_db_stats.py --holder-dbs holder-db-0 \
        --label "before_vc" --output results/db_stats.json

Requires: psycopg2 (pure Python fallback: psycopg2-binary)
  or: kubectl exec into the DB pod to run psql queries
"""

import argparse
import json
import os
import subprocess
import sys


ASKAR_TABLES = ["items", "items_tags"]
DB_USER = os.environ.get("DB_USER", "acapy")
DB_PASSWORD = os.environ.get("DB_PASSWORD", "change-me")
NS = "ssi-perf"


def run_psql(pod_name, database, query):
    """Run a psql query via kubectl exec and return stdout."""
    cmd = [
        "kubectl", "-n", NS, "exec", pod_name, "--",
        "psql", "-U", DB_USER, "-d", database,
        "-t", "-A", "-F", ",", "-c", query,
    ]
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
    if result.returncode != 0:
        return None
    return result.stdout.strip()


def get_pod_name(db_svc):
    """Get pod name for a holder-db service."""
    cmd = [
        "kubectl", "-n", NS, "get", "pods",
        "-l", f"app={db_svc}",
        "-o", "jsonpath={.items[0].metadata.name}",
    ]
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
    return result.stdout.strip()


def list_wallet_databases(pod_name):
    """List all wallet databases (exclude system DBs)."""
    output = run_psql(pod_name, "postgres",
        "SELECT datname FROM pg_database "
        "WHERE datistemplate = false AND datname NOT IN ('postgres');")
    if not output:
        return []
    return [line.strip() for line in output.split("\n") if line.strip()]


def collect_table_stats(pod_name, database):
    """Collect row counts and sizes for Askar wallet tables."""
    stats = {}
    for table in ASKAR_TABLES:
        count_out = run_psql(pod_name, database,
            f"SELECT COUNT(*) FROM {table};")
        size_out = run_psql(pod_name, database,
            f"SELECT pg_size_pretty(pg_total_relation_size('{table}'));")
        size_bytes_out = run_psql(pod_name, database,
            f"SELECT pg_total_relation_size('{table}');")

        stats[table] = {
            "row_count": int(count_out) if count_out and count_out.isdigit() else 0,
            "size_pretty": size_out.strip() if size_out else "0 bytes",
            "size_bytes": int(size_bytes_out) if size_bytes_out and size_bytes_out.isdigit() else 0,
        }
    return stats


def collect_db_summary(pod_name, database):
    """Collect overall database size."""
    size_out = run_psql(pod_name, database,
        f"SELECT pg_size_pretty(pg_database_size('{database}'));")
    size_bytes_out = run_psql(pod_name, database,
        f"SELECT pg_database_size('{database}');")
    return {
        "size_pretty": size_out.strip() if size_out else "0 bytes",
        "size_bytes": int(size_bytes_out) if size_bytes_out and size_bytes_out.isdigit() else 0,
    }


def main():
    global NS

    parser = argparse.ArgumentParser(description="Collect Holder DB wallet statistics")
    parser.add_argument("--holder-dbs", required=True,
        help="Comma-separated holder-db service names (e.g., holder-db-0,holder-db-1)")
    parser.add_argument("--label", default="",
        help="Label for this collection point (e.g., before_vc, after_vc)")
    parser.add_argument("--output", required=True, help="Output JSON file path")
    parser.add_argument("--vacuum", action="store_true",
        help="Run VACUUM before collecting stats")
    parser.add_argument("--namespace", default=NS, help="K8s namespace")
    args = parser.parse_args()

    NS = args.namespace

    db_services = [s.strip() for s in args.holder_dbs.split(",")]
    all_stats = {}

    for db_svc in db_services:
        pod_name = get_pod_name(db_svc)
        if not pod_name:
            print(f"  WARN: No pod found for {db_svc}", file=sys.stderr)
            continue

        print(f"  {db_svc} (pod: {pod_name})", file=sys.stderr)
        databases = list_wallet_databases(pod_name)
        print(f"    Databases: {databases}", file=sys.stderr)

        db_stats = {}
        for database in databases:
            if args.vacuum:
                for table in ASKAR_TABLES:
                    run_psql(pod_name, database, f"VACUUM FULL {table};")

            db_summary = collect_db_summary(pod_name, database)
            table_stats = collect_table_stats(pod_name, database)

            db_stats[database] = {
                "database_size": db_summary,
                "tables": table_stats,
            }

            total_rows = sum(t["row_count"] for t in table_stats.values())
            print(
                f"    {database}: {db_summary['size_pretty']}, "
                f"{total_rows} total rows",
                file=sys.stderr,
            )

        all_stats[db_svc] = db_stats

    result = {
        "label": args.label,
        "holder_dbs": db_services,
        "stats": all_stats,
    }

    with open(args.output, "w") as f:
        json.dump(result, f, indent=2)

    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
