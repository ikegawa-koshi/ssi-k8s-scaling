#!/bin/bash
set -euo pipefail

# Deploy the SSI performance experiment infrastructure
#
# IV agents use local Askar/SQLite wallets (no IV database needed).
# Holder agents use PostgreSQL (deployed via gen_domains.sh or postgres.yaml).
#
# Usage: bash scripts/deploy.sh [max_iv] [num_holder_domains]
#   max_iv:              max IV instances to pre-generate (default: 4)
#   num_holder_domains:  Holder DB domain count (default: 1)

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
K8S_DIR="$SCRIPT_DIR/../k8s"
source "$SCRIPT_DIR/../env.sh"

NODE_IP="${NODE_IP:?Set NODE_IP to your cluster node IP}"

MAX_IV="${1:-4}"
NUM_HOLDER_DOMAINS="${2:-1}"

echo "=== SSI Performance Experiment: Deploy ==="
echo "  IV instances:    $MAX_IV (local wallet)"
echo "  Holder domains:  $NUM_HOLDER_DOMAINS (PostgreSQL)"

# 1. Create namespace
echo "[1/4] Creating namespace..."
kubectl apply -f "$K8S_DIR/namespace.yaml"

# 2. Verify von-network is running (deployed separately via deploy_vonnetwork.sh)
echo "[2/4] Verifying von-network..."
VON_NODEPORT=$(kubectl -n von-network get svc von-network -o jsonpath='{.spec.ports[?(@.name=="web")].nodePort}' 2>/dev/null)
if [ -z "$VON_NODEPORT" ]; then
    echo "  ERROR: von-network not found. Run 'bash scripts/deploy_vonnetwork.sh' first."
    exit 1
fi
export LEDGER_URL="http://${NODE_IP}:${VON_NODEPORT}"
if ! curl -sf "${LEDGER_URL}/genesis" > /dev/null 2>&1; then
    echo "  ERROR: Ledger at ${LEDGER_URL} not responding."
    exit 1
fi
echo "  Ledger OK: ${LEDGER_URL}"

# Pre-register DIDs (idempotent)
curl -sf -X POST "${LEDGER_URL}/register" \
    -H "Content-Type: application/json" \
    -d "{\"seed\": \"${IV_SEED}\", \"role\": \"TRUST_ANCHOR\", \"alias\": \"issuer\"}" > /dev/null
curl -sf -X POST "${LEDGER_URL}/register" \
    -H "Content-Type: application/json" \
    -d "{\"seed\": \"${HOLDER_SEED}\", \"role\": \"TRUST_ANCHOR\", \"alias\": \"holder\"}" > /dev/null
echo "  DIDs registered."

# 3. Deploy Webhook server (must be up before ACA-Py)
echo "[3/4] Deploying Webhook server..."
kubectl apply -f "$K8S_DIR/webhook.yaml"
kubectl -n ssi-perf rollout status deployment/webhook --timeout=60s

# 4. Generate and deploy IV + Holder manifests
echo "[4/4] Generating and deploying IV + Holder..."
bash "$SCRIPT_DIR/gen_domains.sh" "$MAX_IV" "$NUM_HOLDER_DOMAINS"
kubectl apply -f "$K8S_DIR/generated/domains.yaml"

# Wait for Holder DBs
for d in $(seq 0 $((NUM_HOLDER_DOMAINS - 1))); do
    kubectl -n ssi-perf rollout status deployment/holder-db-$d --timeout=120s
done

# Wait for IV instances
for i in $(seq 0 $((MAX_IV - 1))); do
    echo "  Waiting for acapy-iv-$i..."
    kubectl -n ssi-perf rollout status deployment/acapy-iv-$i --timeout=180s
done

# Wait for Holder instances
for deploy in $(kubectl -n ssi-perf get deploy -l role=holder -o jsonpath='{.items[*].metadata.name}'); do
    echo "  Waiting for $deploy..."
    kubectl -n ssi-perf rollout status deployment/$deploy --timeout=180s
done

echo ""
echo "=== Deployment complete ==="
echo ""
kubectl -n ssi-perf get pods -o wide
echo ""
echo "Next: Run 'python3 scripts/setup_domains.py $MAX_IV $NUM_HOLDER_DOMAINS'"
