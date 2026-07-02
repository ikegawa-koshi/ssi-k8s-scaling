#!/bin/bash
set -euo pipefail

# Deploy von-network (Indy Ledger) in its own namespace
# This is independent of ssi-perf and only needs to run once.
# Usage: bash scripts/deploy_vonnetwork.sh

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
K8S_DIR="$SCRIPT_DIR/../k8s"
source "$SCRIPT_DIR/../env.sh"

echo "=== Deploying von-network ==="

# 1. Create namespace
kubectl apply -f "$K8S_DIR/von-network-ns.yaml"

# 2. Deploy
kubectl apply -f "$K8S_DIR/von-network.yaml"
kubectl -n von-network rollout status deployment/von-network --timeout=180s

# 3. Wait for ledger
VON_NODEPORT=$(kubectl -n von-network get svc von-network -o jsonpath='{.spec.ports[?(@.name=="web")].nodePort}')
LEDGER_URL="http://${NODE_IP}:${VON_NODEPORT}"
echo "  Ledger URL: ${LEDGER_URL}"
echo "  Waiting for ledger..."
for i in $(seq 1 30); do
    if curl -sf "${LEDGER_URL}/genesis" > /dev/null 2>&1; then
        echo "  Ledger is available."
        break
    fi
    [ "$i" -eq 30 ] && { echo "ERROR: Ledger not responding."; exit 1; }
    sleep 5
done

# 4. Pre-register DIDs
echo "  Registering DIDs..."
curl -sf -X POST "${LEDGER_URL}/register" \
    -H "Content-Type: application/json" \
    -d "{\"seed\": \"${IV_SEED}\", \"role\": \"TRUST_ANCHOR\", \"alias\": \"issuer\"}" | python3 -c "import sys,json; print(f'  Issuer DID: {json.load(sys.stdin)[\"did\"]}')"
curl -sf -X POST "${LEDGER_URL}/register" \
    -H "Content-Type: application/json" \
    -d "{\"seed\": \"${HOLDER_SEED}\", \"role\": \"TRUST_ANCHOR\", \"alias\": \"holder\"}" | python3 -c "import sys,json; print(f'  Holder DID: {json.load(sys.stdin)[\"did\"]}')"

echo ""
echo "=== von-network deployed ==="
echo "  Namespace: von-network"
echo "  NodePort:  ${LEDGER_URL}"
echo "  Genesis:   ${LEDGER_URL}/genesis"
