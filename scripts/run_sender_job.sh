#!/bin/bash
set -euo pipefail

# Run the Go sender as a K8s Job inside the cluster.
#
# Drop-in replacement for: python3 send_ops.py ...
# Same output format: JSON on stdout, progress on stderr.
#
# The sender source is mounted via ConfigMap and compiled in-cluster
# using the golang:1.26-alpine image. connections.json is converted
# from NodePort URLs to ClusterIP URLs automatically.
#
# Usage (fixed-rate):
#   bash scripts/run_sender_job.sh \
#     --op vc --count 5000 --rate 100 \
#     --connections .setup/connections.json \
#     --iv-count 8 --num-attrs 10 \
#     --job-name sender-trial1
#
# Usage (ramp):
#   bash scripts/run_sender_job.sh \
#     --op vc --ramp \
#     --rate-start 10 --rate-end 300 --rate-step 25 --step-duration 10 \
#     --connections .setup/connections.json \
#     --iv-count 8 --job-name sender-ramp1

NS="ssi-perf"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SENDER_SRC="$SCRIPT_DIR/sender/main.go"
SENDER_MOD="$SCRIPT_DIR/sender/go.mod"
GOLANG_IMAGE="golang:1.26-alpine"
IV_ADMIN_PORT=8021

# --- Parse arguments (same interface as send_ops.py / sender) ---
OP="" COUNT="" RATE="" CONNECTIONS="" IV_COUNT="" IV_INDICES=""
NUM_ATTRS="10" JOB_NAME="" BATCH_LOG=""
RAMP="" RATE_START="" RATE_END="" RATE_STEP="" STEP_DURATION=""
MAX_CONCURRENT=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --op)             OP="$2"; shift 2 ;;
        --count)          COUNT="$2"; shift 2 ;;
        --rate)           RATE="$2"; shift 2 ;;
        --connections)    CONNECTIONS="$2"; shift 2 ;;
        --iv-count)       IV_COUNT="$2"; shift 2 ;;
        --iv-indices)     IV_INDICES="$2"; shift 2 ;;
        --num-attrs)      NUM_ATTRS="$2"; shift 2 ;;
        --job-name)       JOB_NAME="$2"; shift 2 ;;
        --batch-log)      BATCH_LOG="$2"; shift 2 ;;  # ignored (k8s logs)
        --ramp)           RAMP="true"; shift ;;
        --rate-start)     RATE_START="$2"; shift 2 ;;
        --rate-end)       RATE_END="$2"; shift 2 ;;
        --rate-step)      RATE_STEP="$2"; shift 2 ;;
        --step-duration)  STEP_DURATION="$2"; shift 2 ;;
        --max-concurrent) MAX_CONCURRENT="$2"; shift 2 ;;
        *) echo "Unknown arg: $1" >&2; exit 1 ;;
    esac
done

: "${OP:?--op required}"
: "${CONNECTIONS:?--connections required}"

if [ -z "$JOB_NAME" ]; then
    JOB_NAME="sender-$(date +%s)"
fi
# K8s resource names: lowercase, alphanumeric, hyphens only
JOB_NAME=$(echo "$JOB_NAME" | tr '[:upper:]_' '[:lower:]-' | sed 's/[^a-z0-9-]//g' | cut -c1-63)

# ==============================================================
# 1. Ensure sender-src ConfigMap exists (create once, reuse)
# ==============================================================
kubectl -n "$NS" delete configmap sender-src --ignore-not-found >/dev/null 2>&1
echo "[sender-job] Creating sender-src ConfigMap..." >&2
kubectl -n "$NS" create configmap sender-src \
    --from-file=main.go="$SENDER_SRC" \
    --from-file=go.mod="$SENDER_MOD" >/dev/null

# ==============================================================
# 2. Convert connections.json: NodePort URLs -> ClusterIP URLs
# ==============================================================
CONN_TEMP=$(mktemp)
trap 'rm -f "$CONN_TEMP"' EXIT

python3 -c "
import json, sys
with open('$CONNECTIONS') as f:
    conns = json.load(f)
for c in conns:
    c['iv_url'] = f\"http://acapy-iv-{c['iv_index']}:${IV_ADMIN_PORT}\"
json.dump(conns, sys.stdout)
" > "$CONN_TEMP"

# ==============================================================
# 3. Create/update sender-connections ConfigMap
# ==============================================================
kubectl -n "$NS" delete configmap sender-connections --ignore-not-found >/dev/null 2>&1
kubectl -n "$NS" create configmap sender-connections \
    --from-file=connections.json="$CONN_TEMP" >/dev/null

# ==============================================================
# 4. Build sender args
# ==============================================================
SENDER_ARGS="--op $OP --connections /etc/sender/connections.json --num-attrs $NUM_ATTRS"
if [ "$RAMP" = "true" ]; then
    SENDER_ARGS="$SENDER_ARGS --ramp"
    [ -n "$RATE_START" ]    && SENDER_ARGS="$SENDER_ARGS --rate-start $RATE_START"
    [ -n "$RATE_END" ]      && SENDER_ARGS="$SENDER_ARGS --rate-end $RATE_END"
    [ -n "$RATE_STEP" ]     && SENDER_ARGS="$SENDER_ARGS --rate-step $RATE_STEP"
    [ -n "$STEP_DURATION" ] && SENDER_ARGS="$SENDER_ARGS --step-duration $STEP_DURATION"
else
    : "${COUNT:?--count required for fixed-rate mode}"
    : "${RATE:?--rate required for fixed-rate mode}"
    SENDER_ARGS="$SENDER_ARGS --count $COUNT --rate $RATE"
fi
[ -n "$IV_COUNT" ]       && SENDER_ARGS="$SENDER_ARGS --iv-count $IV_COUNT"
[ -n "$IV_INDICES" ]     && SENDER_ARGS="$SENDER_ARGS --iv-indices $IV_INDICES"
[ -n "$MAX_CONCURRENT" ] && SENDER_ARGS="$SENDER_ARGS --max-concurrent $MAX_CONCURRENT"

# ==============================================================
# 5. Delete old Job if exists, then create new Job
# ==============================================================
kubectl -n "$NS" delete job "$JOB_NAME" --ignore-not-found >/dev/null 2>&1

kubectl apply -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: ${JOB_NAME}
  namespace: ${NS}
  labels:
    app: sender
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 300
  template:
    metadata:
      labels:
        app: sender
    spec:
      nodeSelector:
        node-role: compute
      restartPolicy: Never
      containers:
        - name: sender
          image: ${GOLANG_IMAGE}
          command: ["/bin/sh", "-c"]
          args:
            - |
              set -e
              cd /src && go build -o /tmp/sender . 2>&1
              /tmp/sender ${SENDER_ARGS}
              echo "===SENDER_RESULT==="
          volumeMounts:
            - name: src
              mountPath: /src
              readOnly: true
            - name: connections
              mountPath: /etc/sender
              readOnly: true
          resources:
            requests: { cpu: "2", memory: "1Gi" }
            limits:   { cpu: "4", memory: "4Gi" }
      volumes:
        - name: src
          configMap:
            name: sender-src
        - name: connections
          configMap:
            name: sender-connections
EOF

echo "[sender-job] Job $JOB_NAME created. Waiting for completion..." >&2

# ==============================================================
# 6. Wait for Job completion
# ==============================================================
if ! kubectl -n "$NS" wait --for=condition=complete "job/$JOB_NAME" --timeout=900s >/dev/null 2>/dev/null; then
    FAILED=$(kubectl -n "$NS" get job "$JOB_NAME" -o jsonpath='{.status.failed}' 2>/dev/null || echo "0")
    if [ "${FAILED:-0}" -gt 0 ]; then
        echo "[sender-job] Job FAILED. Pod logs:" >&2
        kubectl -n "$NS" logs "job/$JOB_NAME" >&2 || true
        exit 1
    fi
    # Might be timeout — wait a bit more and check
    sleep 5
    SUCCEEDED=$(kubectl -n "$NS" get job "$JOB_NAME" -o jsonpath='{.status.succeeded}' 2>/dev/null || echo "0")
    if [ "${SUCCEEDED:-0}" -eq 0 ]; then
        echo "[sender-job] Job timed out. Pod logs:" >&2
        kubectl -n "$NS" logs "job/$JOB_NAME" >&2 || true
        exit 1
    fi
fi

# ==============================================================
# 7. Extract result JSON from logs
# ==============================================================
# All output (progress + JSON) goes to stdout in the container.
# Progress lines: "  Step rate=..." and "Ramp: ..."
# JSON result: single line starting with "{"
# Marker "===SENDER_RESULT===" follows the JSON.
LOGS=$(kubectl -n "$NS" logs "job/$JOB_NAME" 2>/dev/null)

# Forward progress lines to stderr
echo "$LOGS" | grep -v '^{' | grep -v '===SENDER_RESULT===' >&2

# Extract JSON result (line starting with '{')
RESULT=$(echo "$LOGS" | grep '^{' | tail -1)
if [ -z "$RESULT" ]; then
    echo "[sender-job] ERROR: No result JSON found in logs" >&2
    echo "$LOGS" >&2
    exit 1
fi

echo "$RESULT"
