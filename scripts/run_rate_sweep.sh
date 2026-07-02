#!/bin/bash
set -euo pipefail

# Rate Sweep Experiment
#
# For each (N, D) configuration, progressively increases send rate
# until success rate drops below threshold, finding the TPS ceiling.
#
# Usage:
#   bash scripts/run_rate_sweep.sh
#
# Environment overrides:
#   CONFIGS="16:16:1,32:32:2"       - IV:H:D triplets (default: 16:16:1,32:32:2)
#   OP=vc                           - Workload: vc (issuance) or vp (verification)
#   OPS=1200                        - Operations per rate trial (the paper uses 1,200)
#   RATES="50,100,150,200,250,300"  - Send rates to try (req/s)
#   SUCCESS_THRESHOLD=90             - Stop when success rate drops below this %
#   SKIP_TEARDOWN_BETWEEN_RATES=0   - Set 1 to skip teardown between rates (same N,D)

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/../env.sh"

NS="ssi-perf"
SETUP_DIR="$SCRIPT_DIR/../.setup"
NODE_IP="${NODE_IP:?Set NODE_IP to your cluster node IP}"

# Resolve LEDGER_URL from von-network NodePort if not set
if [ -z "$LEDGER_URL" ]; then
    VON_NODEPORT=$(kubectl -n von-network get svc von-network -o jsonpath='{.spec.ports[?(@.name=="web")].nodePort}' 2>/dev/null || echo "")
    if [ -n "$VON_NODEPORT" ]; then
        export LEDGER_URL="http://${NODE_IP}:${VON_NODEPORT}"
    else
        echo "ERROR: von-network not found. Run 'bash scripts/deploy_vonnetwork.sh' first."
        exit 1
    fi
fi

# Parameters
CONFIGS="${CONFIGS:-16:16:1,32:32:2}"  # IV:H:D triplets
OP="${OP:-vc}"                         # workload: vc (issuance) or vp (verification)
OPS="${OPS:-1200}"
# Holder provisioning follows the workload (paper Section III-A): VP verification
# uses 4 CPU and stores credentials; VC issuance uses 2 CPU and does not store.
if [ "$OP" = "vp" ]; then
    export HOLDER_CPU="${HOLDER_CPU:-4}" HOLDER_AUTOSTORE="${HOLDER_AUTOSTORE:-1}"
else
    export HOLDER_CPU="${HOLDER_CPU:-2}"
fi
RATES="${RATES:-50,100,150,200,250,300}"
SUCCESS_THRESHOLD="${SUCCESS_THRESHOLD:-90}"
SKIP_TEARDOWN_BETWEEN_RATES="${SKIP_TEARDOWN_BETWEEN_RATES:-1}"  # 1=skip teardown between rates (same config)

EXPERIMENT_START=$(date -Iseconds)
RESULTS_DIR="${RESULTS_DIR:-./results/rate_sweep_$(date +%Y%m%d_%H%M%S)}"
mkdir -p "$RESULTS_DIR"
LOG_FILE="$RESULTS_DIR/experiment.log"
MONITOR_LOG="$RESULTS_DIR/monitor.log"
SUMMARY_CSV="$RESULTS_DIR/sweep_summary.csv"
MONITOR_PID=""

log() { echo "$*"; echo "$*" >> "$LOG_FILE"; }

log "=== Rate Sweep Experiment ==="
log "  Start:     $EXPERIMENT_START"
log "  Configs:   $CONFIGS"
log "  OPS:       $OPS"
log "  Rates:     $RATES req/s"
log "  Threshold: ${SUCCESS_THRESHOLD}% success rate"
log "  Results:   $RESULTS_DIR"
log "============================================"

# CSV header
echo "config,iv,d,h,rate_target,rate_actual,tps,p50,p95,p99,mean_lat,success,failed,total,success_rate,send_ok,send_fail" > "$SUMMARY_CSV"

# Save experiment metadata
cat > "$RESULTS_DIR/experiment_info.json" << EOFMETA
{
  "type": "rate_sweep",
  "start_time": "$EXPERIMENT_START",
  "configs": "$CONFIGS",
  "operations": $OPS,
  "rates": "$RATES",
  "success_threshold": $SUCCESS_THRESHOLD,
  "num_attrs": $NUM_ATTRS,
  "node_ip": "$NODE_IP"
}
EOFMETA

kubectl get nodes -o wide > "$RESULTS_DIR/cluster_snapshot.txt" 2>&1
kubectl top nodes >> "$RESULTS_DIR/cluster_snapshot.txt" 2>&1 || true

# ========================================================
# Monitor subprocess (same as run_experiment.sh)
# ========================================================
start_monitor() {
    local monitor_flag="$RESULTS_DIR/.monitor_alert"
    rm -f "$monitor_flag"
    (
        while true; do
            sleep 60
            TS=$(date '+%Y-%m-%d %H:%M:%S')
            POD_STATUS=$(kubectl -n "$NS" get pods --no-headers 2>/dev/null || echo "ERROR: kubectl failed")
            TOTAL=$(echo "$POD_STATUS" | wc -l | tr -d ' ')
            RUNNING=$(echo "$POD_STATUS" | grep -c 'Running' || true)
            CRASH=$(echo "$POD_STATUS" | grep -c 'CrashLoopBackOff' || true)
            ERROR=$(echo "$POD_STATUS" | grep -c 'Error' || true)
            PENDING=$(echo "$POD_STATUS" | grep -c 'Pending' || true)
            NOT_READY=$(echo "$POD_STATUS" | grep -v 'Running\|Completed' | wc -l | tr -d ' ')
            echo "[$TS] Pods: total=$TOTAL running=$RUNNING crash=$CRASH error=$ERROR pending=$PENDING" >> "$MONITOR_LOG"
            UNHEALTHY=$(echo "$POD_STATUS" | grep -E 'CrashLoopBackOff|Error|ImagePullBackOff|OOMKilled' || true)
            if [ -n "$UNHEALTHY" ]; then
                echo "[$TS] UNHEALTHY:" >> "$MONITOR_LOG"
                echo "$UNHEALTHY" >> "$MONITOR_LOG"
            fi
            if [ "$CRASH" -gt 0 ]; then
                echo "CRITICAL: $CRASH pods CrashLoopBackOff at $TS" > "$monitor_flag"
            fi
            kubectl top nodes --no-headers 2>/dev/null | awk '{printf "  node=%s cpu=%s mem=%s\n", $1, $3, $5}' >> "$MONITOR_LOG" || true
        done
    ) &
    MONITOR_PID=$!
    log "[MONITOR] Started (PID=$MONITOR_PID, interval=60s)"
}

stop_monitor() {
    if [ -n "$MONITOR_PID" ]; then
        kill "$MONITOR_PID" 2>/dev/null || true
        wait "$MONITOR_PID" 2>/dev/null || true
        MONITOR_PID=""
        log "[MONITOR] Stopped"
    fi
}

check_monitor_alert() {
    local monitor_flag="$RESULTS_DIR/.monitor_alert"
    if [ -f "$monitor_flag" ]; then
        local msg; msg=$(cat "$monitor_flag")
        log "[MONITOR ALERT] $msg"
        rm -f "$monitor_flag"
        return 0
    fi
    return 1
}

trap 'stop_monitor; log "Experiment interrupted."; exit 1' INT TERM

# ========================================================
# Helper functions
# ========================================================
get_nodeport() {
    local svc="$1" port_name="$2"
    kubectl -n "$NS" get svc "$svc" -o jsonpath="{.spec.ports[?(@.name==\"$port_name\")].nodePort}"
}

get_webhook_pods() {
    kubectl -n "$NS" get pods -l app=webhook -o jsonpath='{.items[*].metadata.name}'
}

webhook_ctl() {
    local path="$1" body="${2:-}"
    for pod in $(get_webhook_pods); do
        if [ -n "$body" ]; then
            kubectl -n "$NS" exec "$pod" -- python3 -c "
import urllib.request
urllib.request.urlopen(urllib.request.Request('http://localhost:5000${path}', data=b'${body}', headers={'Content-Type':'application/json'}))
" 2>/dev/null || true
        else
            kubectl -n "$NS" exec "$pod" -- python3 -c "
import urllib.request
urllib.request.urlopen(urllib.request.Request('http://localhost:5000${path}', data=b'{}', headers={'Content-Type':'application/json'}))
" 2>/dev/null || true
        fi
    done
}

collect_logs() {
    local log_name="$1"
    webhook_ctl "/control/flush"
    sleep 2
    > "$RESULTS_DIR/${log_name}.jsonl"
    for pod in $(get_webhook_pods); do
        kubectl cp "$NS/$pod:/data/logs/${log_name}.jsonl" "/tmp/_wh_${pod}_${log_name}.jsonl" 2>/dev/null || true
        if [ -f "/tmp/_wh_${pod}_${log_name}.jsonl" ]; then
            cat "/tmp/_wh_${pod}_${log_name}.jsonl" >> "$RESULTS_DIR/${log_name}.jsonl"
            rm -f "/tmp/_wh_${pod}_${log_name}.jsonl"
        fi
    done
    if [ -s "$RESULTS_DIR/${log_name}.jsonl" ]; then
        sort -t'"' -k4 -n "$RESULTS_DIR/${log_name}.jsonl" -o "$RESULTS_DIR/${log_name}.jsonl"
    fi
    local lines; lines=$(wc -l < "$RESULTS_DIR/${log_name}.jsonl" 2>/dev/null || echo 0)
    log "  Collected $lines webhook events -> ${log_name}.jsonl"
}

poll_until_stable() {
    local log_name="$1"
    local PREV_COUNT=0 STABLE=0
    for poll in $(seq 1 60); do
        sleep 15
        webhook_ctl "/control/flush" > /dev/null 2>&1
        local CUR_COUNT=0
        for pod in $(get_webhook_pods); do
            local pc
            pc=$(kubectl -n "$NS" exec "$pod" -- wc -l "/data/logs/${log_name}.jsonl" 2>/dev/null | awk '{print $1}' || echo 0)
            CUR_COUNT=$((CUR_COUNT + pc))
        done
        if [ "$CUR_COUNT" -eq "$PREV_COUNT" ] && [ "$CUR_COUNT" -gt 0 ]; then
            STABLE=$((STABLE + 1))
        else
            STABLE=0
        fi
        PREV_COUNT=$CUR_COUNT
        log "    Poll $poll: $CUR_COUNT events (stable=$STABLE)"
        check_monitor_alert || true
        [ "$STABLE" -ge 2 ] && break
    done
    log "  Settled at $CUR_COUNT events."
}

# ========================================================
# Teardown & Deploy
# ========================================================
teardown_agents() {
    log "[TEARDOWN] Deleting IV, Holder, and DB resources..."
    local GENERATED="$SCRIPT_DIR/../k8s/generated/domains.yaml"
    if [ -f "$GENERATED" ]; then
        kubectl delete -f "$GENERATED" --ignore-not-found --timeout=120s 2>&1 | while read line; do log "  $line"; done
    fi
    log "  Waiting for pods to terminate..."
    local WAIT_COUNT=0
    while true; do
        local REMAINING
        REMAINING=$(kubectl -n "$NS" get pods -l 'role in (issuer,holder)' --no-headers 2>/dev/null | wc -l | tr -d ' ')
        local REMAINING_DB
        REMAINING_DB=$(kubectl -n "$NS" get pods --no-headers 2>/dev/null | grep -c 'holder-db' || true)
        REMAINING=$(( ${REMAINING:-0} + ${REMAINING_DB:-0} ))
        [ "$REMAINING" -eq 0 ] && break
        WAIT_COUNT=$((WAIT_COUNT + 1))
        if [ "$WAIT_COUNT" -gt 60 ]; then
            log "  WARNING: Timeout. Force deleting..."
            kubectl -n "$NS" delete pods -l 'role in (issuer,holder)' --force --grace-period=0 2>/dev/null || true
            kubectl -n "$NS" delete pods --selector='role=holder-db' --force --grace-period=0 2>/dev/null || true
            sleep 5
            break
        fi
        sleep 5
    done
    rm -f "$SETUP_DIR/connections.json"
    # Clean up sender resources
    kubectl -n "$NS" delete jobs -l app=sender --ignore-not-found >/dev/null 2>&1 || true
    kubectl -n "$NS" delete configmap sender-connections --ignore-not-found >/dev/null 2>&1 || true
    kubectl -n "$NS" delete configmap sender-src --ignore-not-found >/dev/null 2>&1 || true
    log "[TEARDOWN] Complete."
}

deploy_and_setup() {
    local iv_n="$1" d_n="$2" h_n="$3"

    log "[DEPLOY] IV=$iv_n, H=$h_n, D=$d_n..."

    # Generate and apply manifests
    bash "$SCRIPT_DIR/gen_domains.sh" "$iv_n" "$d_n" 2>&1 | while read line; do log "  $line"; done
    kubectl apply -f "$SCRIPT_DIR/../k8s/generated/domains.yaml" 2>&1 | while read line; do log "  $line"; done

    # Wait for DBs (sequential - must be ready before agents)
    for d in $(seq 0 $((d_n - 1))); do
        kubectl -n "$NS" rollout status deployment/holder-db-$d --timeout=180s 2>&1 | tail -1 | while read line; do log "  $line"; done
    done
    sleep 5  # DB accepting connections

    # Wait for IVs (parallel)
    local _pids=()
    for i in $(seq 0 $((iv_n - 1))); do
        kubectl -n "$NS" rollout status deployment/acapy-iv-$i --timeout=300s > /dev/null 2>&1 &
        _pids+=($!)
    done
    for pid in "${_pids[@]}"; do wait "$pid" 2>/dev/null; done
    log "  All $iv_n IV deployments ready."

    # Wait for Holders (parallel)
    _pids=()
    for deploy in $(kubectl -n "$NS" get deploy -l role=holder -o jsonpath='{.items[*].metadata.name}'); do
        kubectl -n "$NS" rollout status deployment/$deploy --timeout=300s > /dev/null 2>&1 &
        _pids+=($!)
    done
    for pid in "${_pids[@]}"; do wait "$pid" 2>/dev/null; done
    log "  All holder deployments ready."

    # Scale Holder replicas if needed (gen_domains creates 1 per domain)
    local HOLDER_DEPLOYS NUM_HOLDER_DEPLOYS REPLICAS_PER_DEPLOY
    HOLDER_DEPLOYS=$(kubectl -n "$NS" get deploy -l role=holder -o jsonpath='{.items[*].metadata.name}')
    NUM_HOLDER_DEPLOYS=$(echo "$HOLDER_DEPLOYS" | wc -w)
    REPLICAS_PER_DEPLOY=$(( (h_n + NUM_HOLDER_DEPLOYS - 1) / NUM_HOLDER_DEPLOYS ))
    if [ "$REPLICAS_PER_DEPLOY" -gt 1 ]; then
        log "  Scaling holders: $NUM_HOLDER_DEPLOYS deployments × $REPLICAS_PER_DEPLOY replicas..."
        for hd in $HOLDER_DEPLOYS; do
            kubectl -n "$NS" scale deployment "$hd" --replicas="$REPLICAS_PER_DEPLOY"
        done
        _pids=()
        for hd in $HOLDER_DEPLOYS; do
            kubectl -n "$NS" rollout status deployment/"$hd" --timeout=600s > /dev/null 2>&1 &
            _pids+=($!)
        done
        for pid in "${_pids[@]}"; do wait "$pid" 2>/dev/null; done
        log "  Scaling complete."
    fi

    log "[DEPLOY] All pods ready."

    # Setup connections
    log "[SETUP] Running setup_domains.py $iv_n $d_n..."
    python3 "$SCRIPT_DIR/setup_domains.py" "$iv_n" "$d_n" 2>&1 | while read line; do log "  $line"; done

    if [ ! -f "$SETUP_DIR/connections.json" ]; then
        log "  ERROR: setup_domains.py failed"
        return 1
    fi
    local NUM_CONNS; NUM_CONNS=$(jq 'length' "$SETUP_DIR/connections.json")
    log "[SETUP] Complete. $NUM_CONNS connections."
}

warmup_agents() {
    local iv_n="$1" config_label="$2"
    local WARMUP_LABEL="warmup_${config_label}"

    # VP verification requires one stored VC per IV-Holder connection before any
    # presentation can be requested (paper Section III-B). Pre-issue them here.
    if [ "$OP" = "vp" ]; then
        local NUM_CONNS PREISSUE
        NUM_CONNS=$(jq --argjson n "$iv_n" '[.[] | select(.iv_index < $n)] | length' "$SETUP_DIR/connections.json")
        PREISSUE=$((NUM_CONNS * 2))
        log "[PREISSUE] Issuing ${PREISSUE} VCs so each of ${NUM_CONNS} connections holds a credential..."
        bash "$SCRIPT_DIR/run_sender_job.sh" \
            --op vc --count "$PREISSUE" --rate 20 \
            --connections "$SETUP_DIR/connections.json" \
            --iv-count "$iv_n" \
            --num-attrs "$NUM_ATTRS" \
            --job-name "preissue-${config_label}" \
            2>> "$LOG_FILE" > /dev/null || true
        log "[PREISSUE] Waiting 20s for credentials to be stored..."
        sleep 20
    fi

    log "[WARMUP] Sending 50 ${OP} ops at rate=10 to warm up agents..."
    webhook_ctl "/control/new-log" "{\"name\":\"$WARMUP_LABEL\"}" > /dev/null
    sleep 1
    bash "$SCRIPT_DIR/run_sender_job.sh" \
        --op "$OP" --count 50 --rate 10 \
        --connections "$SETUP_DIR/connections.json" \
        --iv-count "$iv_n" \
        --num-attrs "$NUM_ATTRS" \
        --job-name "warmup-${config_label}" \
        2>> "$LOG_FILE" > /dev/null || true
    log "[WARMUP] Waiting 10s for agents to settle..."
    sleep 10
    log "[WARMUP] Complete."
}

# ========================================================
# Analyze a single trial (extract metrics from JSONL)
# ========================================================
analyze_trial() {
    local jsonl_file="$1"
    python3 -c "
import json, sys
sys.path.insert(0, '$SCRIPT_DIR')
from analyze import parse_webhook_log, analyze_vc_log, analyze_vp_log

events = parse_webhook_log('$jsonl_file')
metrics = (analyze_vp_log if '$OP' == 'vp' else analyze_vc_log)(events)
print(json.dumps(metrics))
" 2>/dev/null || echo '{"total":0,"success":0,"failed":0,"throughput":0,"latency":{}}'
}

# ========================================================
# Main sweep loop
# ========================================================
IFS=',' read -ra CONFIG_LIST <<< "$CONFIGS"
IFS=',' read -ra RATE_LIST <<< "$RATES"

log ""
log "[PLAN] Configurations:"
for cfg in "${CONFIG_LIST[@]}"; do
    IFS=':' read -r IV H D <<< "$cfg"
    log "  IV=$IV, H=$H, D=$D  ×  rates: $RATES"
done

# Calculate total trials for status tracking
TOTAL_TRIALS=0
for cfg in "${CONFIG_LIST[@]}"; do
    TOTAL_TRIALS=$(( TOTAL_TRIALS + ${#RATE_LIST[@]} ))
done
COMPLETED_TRIALS=0
STATUS_FILE="$RESULTS_DIR/status.json"

write_status() {
    local state="$1" error="${2:-}"
    cat > "$STATUS_FILE" << EOFSTATUS
{
  "state": "$state",
  "current_config": "${CURRENT_CONFIG:-}",
  "current_rate": ${CURRENT_RATE:-0},
  "completed_trials": $COMPLETED_TRIALS,
  "total_trials": $TOTAL_TRIALS,
  "last_tps": ${LAST_TPS:-0},
  "last_success_rate": ${LAST_SUCCESS_RATE:-0},
  "last_error": ${error:-null},
  "started_at": "$EXPERIMENT_START",
  "updated_at": "$(date -Iseconds)"
}
EOFSTATUS
}

write_status "running"
trap 'stop_monitor; write_status "failed" "\"Experiment interrupted by signal\""; log "Experiment interrupted."; exit 1' INT TERM

start_monitor

for cfg in "${CONFIG_LIST[@]}"; do
    IFS=':' read -r IV H D <<< "$cfg"
    iv_n=$IV
    h_n=$H
    d_n=$D
    CONFIG_LABEL="iv${IV}_h${H}_d${D}"

    log ""
    log "################################################################"
    log "  Configuration: IV=$iv_n, H=$h_n, D=$d_n"
    log "################################################################"

    # Check if ALL rates for this config are already done (resume support)
    ALL_DONE=true
    for rate in "${RATE_LIST[@]}"; do
        if ! grep -q "^${CONFIG_LABEL},.*,${rate}," "$SUMMARY_CSV" 2>/dev/null; then
            ALL_DONE=false
            break
        fi
    done
    if [ "$ALL_DONE" = true ]; then
        log "  SKIP: All rates for $CONFIG_LABEL already completed (resume mode)"
        continue
    fi

    # Deploy fresh for this configuration
    DEPLOYED=false
    teardown_agents
    deploy_and_setup "$iv_n" "$d_n" "$h_n"
    DEPLOYED=true

    check_monitor_alert || true
    kubectl -n "$NS" get pods -o wide > "$RESULTS_DIR/${CONFIG_LABEL}_pods.txt" 2>&1

    warmup_agents "$iv_n" "$CONFIG_LABEL"

    CEILING_FOUND=false
    MAX_TPS=0

    for rate in "${RATE_LIST[@]}"; do
        TRIAL_LABEL="${CONFIG_LABEL}_r${rate}"

        # Skip if this trial already has results (resume support)
        if grep -q "^${CONFIG_LABEL},.*,${rate}," "$SUMMARY_CSV" 2>/dev/null; then
            # Restore MAX_TPS from existing data for ceiling detection
            PREV_TPS=$(grep "^${CONFIG_LABEL},.*,${rate}," "$SUMMARY_CSV" | head -1 | cut -d',' -f7)
            MAX_TPS=$(python3 -c "print(max($MAX_TPS, ${PREV_TPS:-0}))")
            log "  SKIP: $TRIAL_LABEL already completed (TPS=$PREV_TPS, resume mode)"
            continue
        fi

        # Need deployment if not yet deployed (e.g., after skipping earlier rates)
        if [ "$DEPLOYED" = false ]; then
            teardown_agents
            deploy_and_setup "$iv_n" "$d_n" "$h_n"
            DEPLOYED=true
            warmup_agents "$iv_n" "$CONFIG_LABEL"
        fi

        TRIAL_START=$(date -Iseconds)
        log ""
        log "  ----------------------------------------"
        log "  Trial: IV=$iv_n, H=$h_n, D=$d_n, rate=${rate} req/s [$TRIAL_LABEL]"
        log "  Started: $TRIAL_START"
        log "  ----------------------------------------"

        # Teardown between rates if requested (default: no, reuse same deployment)
        if [ "$SKIP_TEARDOWN_BETWEEN_RATES" != "1" ] && [ "$rate" != "${RATE_LIST[0]}" ]; then
            log "  Re-deploying for clean state..."
            teardown_agents
            deploy_and_setup "$iv_n" "$d_n" "$h_n"
            warmup_agents "$iv_n" "$CONFIG_LABEL"
        fi

        # New webhook log
        OP_LABEL="${OP}_${TRIAL_LABEL}"
        webhook_ctl "/control/new-log" "{\"name\":\"$OP_LABEL\"}" > /dev/null
        sleep 1

        # Send operations at target rate (Go sender Job, ClusterIP direct)
        log "  Sending $OPS ${OP} ops at ${rate} req/s via Go sender Job..."
        SEND_RESULT=""
        if ! SEND_RESULT=$(bash "$SCRIPT_DIR/run_sender_job.sh" \
            --op "$OP" \
            --count "$OPS" \
            --rate "$rate" \
            --connections "$SETUP_DIR/connections.json" \
            --iv-count "$iv_n" \
            --num-attrs "$NUM_ATTRS" \
            --job-name "sender-${CONFIG_LABEL}-r${rate}" \
            2>> "$LOG_FILE"); then
            log "  ERROR: Sender job failed for $TRIAL_LABEL. Skipping trial."
            write_status "running" "\"Sender job failed for $TRIAL_LABEL\""
            continue
        fi

        SEND_OK=$(echo "$SEND_RESULT" | python3 -c "import sys,json; print(json.load(sys.stdin)['success_sends'])")
        SEND_FAIL=$(echo "$SEND_RESULT" | python3 -c "import sys,json; print(json.load(sys.stdin)['failed_sends'])")
        ACTUAL_RATE=$(echo "$SEND_RESULT" | python3 -c "import sys,json; print(json.load(sys.stdin)['send_rate'])")
        SEND_ELAPSED=$(echo "$SEND_RESULT" | python3 -c "import sys,json; print(json.load(sys.stdin)['send_elapsed_s'])")
        log "  Sent in ${SEND_ELAPSED}s (ok=$SEND_OK fail=$SEND_FAIL actual=${ACTUAL_RATE} req/s)"
        echo "$SEND_RESULT" > "$RESULTS_DIR/${OP_LABEL}_send_result.json"

        # Wait for processing
        log "  Waiting for completion..."
        poll_until_stable "$OP_LABEL"

        # Collect logs
        collect_logs "$OP_LABEL"

        # Analyze
        log "  Analyzing..."
        METRICS=$(analyze_trial "$RESULTS_DIR/${OP_LABEL}.jsonl")
        echo "$METRICS" > "$RESULTS_DIR/${OP_LABEL}_metrics.json"

        # Extract values
        TOTAL=$(echo "$METRICS" | python3 -c "import sys,json; print(json.load(sys.stdin)['total'])")
        SUCCESS=$(echo "$METRICS" | python3 -c "import sys,json; print(json.load(sys.stdin)['success'])")
        FAILED=$(echo "$METRICS" | python3 -c "import sys,json; print(json.load(sys.stdin)['failed'])")
        TPS=$(echo "$METRICS" | python3 -c "import sys,json; print(round(json.load(sys.stdin)['throughput'],2))")
        SUCCESS_RATE=$(echo "$METRICS" | python3 -c "import sys,json; m=json.load(sys.stdin); print(round(m['success']/m['total']*100,2) if m['total']>0 else 0)")
        P50=$(echo "$METRICS" | python3 -c "import sys,json; print(json.load(sys.stdin).get('latency',{}).get('p50',0))")
        P95=$(echo "$METRICS" | python3 -c "import sys,json; print(json.load(sys.stdin).get('latency',{}).get('p95',0))")
        P99=$(echo "$METRICS" | python3 -c "import sys,json; print(json.load(sys.stdin).get('latency',{}).get('p99',0))")
        MEAN_LAT=$(echo "$METRICS" | python3 -c "import sys,json; print(json.load(sys.stdin).get('latency',{}).get('mean',0))")

        # Log result
        log "  >>> RESULT: rate=${rate} actual=${ACTUAL_RATE} TPS=${TPS} p50=${P50}s success=${SUCCESS}/${TOTAL} (${SUCCESS_RATE}%)"

        # Append to CSV
        echo "${CONFIG_LABEL},${iv_n},${d_n},${h_n},${rate},${ACTUAL_RATE},${TPS},${P50},${P95},${P99},${MEAN_LAT},${SUCCESS},${FAILED},${TOTAL},${SUCCESS_RATE},${SEND_OK},${SEND_FAIL}" >> "$SUMMARY_CSV"

        CURRENT_CONFIG="$CONFIG_LABEL"
        CURRENT_RATE=$rate
        LAST_TPS=$TPS
        LAST_SUCCESS_RATE=$SUCCESS_RATE
        COMPLETED_TRIALS=$((COMPLETED_TRIALS + 1))
        write_status "running"

        # Save config
        TRIAL_END=$(date -Iseconds)
        cat > "$RESULTS_DIR/${TRIAL_LABEL}_config.json" << EOF
{
  "iv": $iv_n, "h": $h_n, "d": $d_n,
  "rate_target": $rate, "rate_actual": $ACTUAL_RATE,
  "operations": $OPS, "num_attrs": $NUM_ATTRS,
  "tps": $TPS, "success_rate": $SUCCESS_RATE,
  "p50": $P50, "p95": $P95, "p99": $P99,
  "start_time": "$TRIAL_START", "end_time": "$TRIAL_END"
}
EOF

        # Resource snapshot
        kubectl top pods -n "$NS" > "$RESULTS_DIR/${TRIAL_LABEL}_resource.txt" 2>&1 || true

        # Check if we hit the ceiling
        # 1. Success rate below threshold
        BELOW_THRESHOLD=$(python3 -c "print(1 if $SUCCESS_RATE < $SUCCESS_THRESHOLD else 0)")
        if [ "$BELOW_THRESHOLD" -eq 1 ]; then
            log "  *** CEILING FOUND: success rate ${SUCCESS_RATE}% < ${SUCCESS_THRESHOLD}% at rate=${rate} ***"
            CEILING_FOUND=true
            break
        fi

        # 2. TPS dropped >20% from peak (saturation detected)
        TPS_DROP=$(python3 -c "
max_tps = $MAX_TPS
cur_tps = $TPS
if max_tps > 0 and cur_tps < max_tps * 0.8:
    print(f'1 {max_tps:.1f}')
else:
    print('0')
    if cur_tps > max_tps:
        print(f'NEW_MAX {cur_tps}')
")
        if echo "$TPS_DROP" | grep -q '^1 '; then
            PEAK=$(echo "$TPS_DROP" | awk '{print $2}')
            log "  *** CEILING FOUND: TPS ${TPS} dropped >20% from peak ${PEAK} at rate=${rate} ***"
            CEILING_FOUND=true
            break
        fi

        # 3. TPS < 50% of actual send rate (IV saturation — rate doubles but TPS flat)
        SATURATED=$(python3 -c "
actual = $ACTUAL_RATE
tps = $TPS
if actual > 0 and tps < actual * 0.5:
    print('1')
else:
    print('0')
")
        if [ "$SATURATED" -eq 1 ]; then
            log "  *** CEILING FOUND: TPS ${TPS} < 50% of actual send rate ${ACTUAL_RATE} at rate=${rate} (IV saturated) ***"
            CEILING_FOUND=true
            break
        fi

        # Update max TPS
        MAX_TPS=$(python3 -c "print(max($MAX_TPS, $TPS))")
    done

    if [ "$CEILING_FOUND" = false ]; then
        log "  NOTE: All rates passed threshold. Consider adding higher rates."
    fi

    log ""
    log "  Config $CONFIG_LABEL complete."
done

# Final teardown
teardown_agents
stop_monitor

EXPERIMENT_END=$(date -Iseconds)
write_status "completed"
log ""
log "=== Rate Sweep Complete ==="
log "  Start:   $EXPERIMENT_START"
log "  End:     $EXPERIMENT_END"
log "  Summary: $SUMMARY_CSV"
log "  Monitor: $MONITOR_LOG"
log ""
log "Summary:"
column -t -s',' "$SUMMARY_CSV" 2>/dev/null || cat "$SUMMARY_CSV"
