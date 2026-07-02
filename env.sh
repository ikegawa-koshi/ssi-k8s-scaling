#!/bin/bash
# Environment configuration for SSI performance experiment
# Source this file before running scripts: source env.sh

export NAMESPACE="ssi-perf"

# Node IP for NodePort access from this host
export NODE_IP="${NODE_IP:?Set NODE_IP to your cluster node IP}"

# Ledger — von-network on K8s
# LEDGER_URL: set dynamically by deploy.sh via NodePort
# LEDGER_URL_INTERNAL: used by ACA-Py pods inside K8s (ClusterIP access)
export LEDGER_URL="${LEDGER_URL:-}"
export LEDGER_URL_INTERNAL="http://von-network:9000"

# ACA-Py images
export ACAPY_IMAGE="ghcr.io/openwallet-foundation/acapy-agent:py3.12-1.3.3"

# Access to ACA-Py admin APIs (via kubectl port-forward or NodePort)
# These will be set dynamically by the experiment runner
export IV_ADMIN_URL=""
export HOLDER_ADMIN_URL=""

# DB credentials. Set DB_PASSWORD here (or export it before sourcing).
export DB_USER="${DB_USER:-acapy}"
export DB_PASSWORD="${DB_PASSWORD:-change-me}"

# DID seeds
export IV_SEED="issuer00000000000000000000000000"
export HOLDER_SEED="holder00000000000000000000000000"

# Experiment parameters
export NUM_ATTRS=10          # Number of VC schema attributes
export NUM_OPS=1200          # Operations per rate trial (matches the paper)
export WARMUP=500            # Operations to discard at start/end
export NUM_USERS_PER_HOLDER=1  # Multitenant users per holder pod

# Output (only set if not already defined by caller)
export RESULTS_DIR="${RESULTS_DIR:-./results/$(date +%Y%m%d_%H%M%S)}"
