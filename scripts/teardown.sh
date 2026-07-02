#!/bin/bash
set -euo pipefail

NS="ssi-perf"

echo "=== Tearing down SSI experiment ==="
echo "This will delete all resources in namespace '$NS'."
read -p "Continue? [y/N] " -r
[[ $REPLY =~ ^[Yy]$ ]] || exit 0

kubectl delete namespace "$NS" --ignore-not-found
kubectl delete clusterrole ssi-perf-prometheus --ignore-not-found
kubectl delete clusterrolebinding ssi-perf-prometheus --ignore-not-found

echo "Done."
