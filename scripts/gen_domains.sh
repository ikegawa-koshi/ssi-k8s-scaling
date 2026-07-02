#!/bin/bash
set -euo pipefail

# Generate K8s manifests for the experiment architecture
#
# IV side:  N independent Deployments (replicas=1 each), local Askar/SQLite wallet, no PostgreSQL
# Holder side: M domain-split Holder groups, each with its own PostgreSQL
#
# Usage: bash scripts/gen_domains.sh <max_iv> <num_holder_domains>
#   max_iv:              maximum number of IV instances to generate (each gets own Deployment+Service)
#   num_holder_domains:  number of Holder DB domains (1=shared, N=split)
#
# Output: k8s/generated/domains.yaml

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/../env.sh"

MAX_IV="${1:-4}"
NUM_HOLDER_DOMAINS="${2:-1}"
# Holder agent CPU limit (cores). The paper uses workload-dependent provisioning:
# 2 for VC issuance, 4 for the CPU-bound VP verification (Section III-A).
HOLDER_CPU="${HOLDER_CPU:-2}"
# VP verification requires each Holder to store one VC before it can present it.
# Set HOLDER_AUTOSTORE=1 (done automatically by run_rate_sweep.sh when OP=vp) to
# add --auto-store-credential to the Holder agents. It is off for VC issuance,
# whose measurement scope ends at credential receipt.
HOLDER_AUTOSTORE_FLAG=""
[ -n "${HOLDER_AUTOSTORE:-}" ] && HOLDER_AUTOSTORE_FLAG="--auto-store-credential"

OUT_DIR="$SCRIPT_DIR/../k8s/generated"
mkdir -p "$OUT_DIR"
OUT_FILE="$OUT_DIR/domains.yaml"

echo "Generating: IV×${MAX_IV} (local wallet) + Holder domains×${NUM_HOLDER_DOMAINS} (PostgreSQL)"

cat /dev/null > "$OUT_FILE"

# ===== IV Agents (no DB, local Askar/SQLite wallet) =====
for i in $(seq 0 $((MAX_IV - 1))); do
    IV_NAME="acapy-iv-${i}"
    IV_WALLET="iv-wallet-${i}"

    cat >> "$OUT_FILE" << EOF
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${IV_NAME}
  namespace: ssi-perf
  labels:
    app: ${IV_NAME}
    role: issuer
spec:
  replicas: 1
  selector:
    matchLabels:
      app: ${IV_NAME}
  template:
    metadata:
      labels:
        app: ${IV_NAME}
        role: issuer
    spec:
      nodeSelector:
        node-role: compute
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector:
            matchLabels:
              role: issuer
      containers:
        - name: acapy
          image: ghcr.io/openwallet-foundation/acapy-agent:py3.12-1.3.3
          command: ["/bin/bash", "-c"]
          args:
            - |
              aca-py start \\
                --label "\$POD_NAME" \\
                --endpoint "http://${IV_NAME}:8020" \\
                --inbound-transport http 0.0.0.0 8020 \\
                --outbound-transport http \\
                --admin 0.0.0.0 8021 \\
                --admin-insecure-mode \\
                --auto-ping-connection \\
                --auto-respond-messages \\
                --auto-accept-invites \\
                --auto-accept-requests \\
                --auto-respond-credential-offer \\
                --auto-respond-credential-request \\
                --auto-respond-presentation-request \\
                --auto-provision \\
                --auto-store-credential \\
                --wallet-type askar \\
                --wallet-name "${IV_WALLET}" \\
                --wallet-key "${IV_WALLET}-key" \\
                --seed ${IV_SEED} \\
                --genesis-url http://von-network.von-network.svc.cluster.local:9000/genesis \\
                --public-invites \\
                --emit-new-didcomm-prefix \\
                --requests-through-public-did \\
                --webhook-url http://webhook:5000/webhooks \\
                --log-level WARNING
          env:
            - name: POD_NAME
              valueFrom:
                fieldRef:
                  fieldPath: metadata.name
          ports:
            - { containerPort: 8020, name: http }
            - { containerPort: 8021, name: admin }
          resources:
            requests: { cpu: "200m", memory: "128Mi" }
            limits:   { cpu: "2", memory: "512Mi" }
          readinessProbe:
            httpGet: { path: /status/ready, port: 8021 }
            initialDelaySeconds: 30
            periodSeconds: 10
            failureThreshold: 10
          livenessProbe:
            httpGet: { path: /status/live, port: 8021 }
            initialDelaySeconds: 45
            periodSeconds: 15
            failureThreshold: 10
---
apiVersion: v1
kind: Service
metadata:
  name: ${IV_NAME}
  namespace: ssi-perf
spec:
  selector:
    app: ${IV_NAME}
  ports:
    - { name: http, port: 8020, targetPort: 8020 }
    - { name: admin, port: 8021, targetPort: 8021 }
  type: NodePort
EOF

    echo "  IV $i: ${IV_NAME} (local wallet: ${IV_WALLET})"
done

# ===== Holder Domains (PostgreSQL) =====
for d in $(seq 0 $((NUM_HOLDER_DOMAINS - 1))); do
    HOLDER_DB_NAME="holder-db-${d}"
    HOLDER_NAME="acapy-holder-${d}"
    HOLDER_WALLET="holder-wallet-${d}"

    # --- Holder DB ---
    cat >> "$OUT_FILE" << EOF
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${HOLDER_DB_NAME}
  namespace: ssi-perf
  labels:
    app: ${HOLDER_DB_NAME}
    role: holder-db
    domain: "domain-${d}"
spec:
  replicas: 1
  selector:
    matchLabels:
      app: ${HOLDER_DB_NAME}
  template:
    metadata:
      labels:
        app: ${HOLDER_DB_NAME}
        role: holder-db
        domain: "domain-${d}"
    spec:
      nodeSelector:
        node-role: storage
      tolerations:
        - key: node-role
          value: storage
          effect: NoSchedule
      affinity:
        podAntiAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            - labelSelector:
                matchLabels:
                  role: holder-db
              topologyKey: kubernetes.io/hostname
          preferredDuringSchedulingIgnoredDuringExecution:
            - weight: 100
              podAffinityTerm:
                labelSelector:
                  matchExpressions:
                    - key: app
                      operator: In
                      values: ["von-network"]
                topologyKey: kubernetes.io/hostname
      containers:
        - name: postgres
          image: postgres:18
          ports:
            - containerPort: 5432
          args: ["-c", "shared_buffers=512MB", "-c", "work_mem=16MB", "-c", "max_connections=1000",
                 "-c", "effective_cache_size=4GB", "-c", "synchronous_commit=off", "-c", "wal_buffers=16MB",
                 "-c", "random_page_cost=1.1", "-c", "effective_io_concurrency=200"]
          env:
            - name: POSTGRES_USER
              value: acapy
            - name: POSTGRES_PASSWORD
              value: "${DB_PASSWORD}"
            - name: POSTGRES_DB
              value: postgres
          volumeMounts:
            - name: data
              mountPath: /var/lib/postgresql
          resources:
            requests: { cpu: "1", memory: "3Gi" }
            limits:   { cpu: "4", memory: "6Gi" }
      volumes:
        - name: data
          emptyDir: { medium: Memory, sizeLimit: 6Gi }
---
apiVersion: v1
kind: Service
metadata:
  name: ${HOLDER_DB_NAME}
  namespace: ssi-perf
spec:
  selector:
    app: ${HOLDER_DB_NAME}
  ports:
    - port: 5432
      targetPort: 5432
EOF

    # --- Holder Agent ---
    cat >> "$OUT_FILE" << EOF
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${HOLDER_NAME}
  namespace: ssi-perf
  labels:
    app: ${HOLDER_NAME}
    role: holder
    domain: "domain-${d}"
spec:
  replicas: 1
  selector:
    matchLabels:
      app: ${HOLDER_NAME}
  template:
    metadata:
      labels:
        app: ${HOLDER_NAME}
        role: holder
        domain: "domain-${d}"
    spec:
      nodeSelector:
        node-role: compute
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector:
            matchLabels:
              role: holder
      containers:
        - name: acapy
          image: ghcr.io/openwallet-foundation/acapy-agent:py3.12-1.3.3
          command: ["/bin/bash", "-c"]
          args:
            - |
              aca-py start \\
                --label "\$POD_NAME" \\
                --endpoint "http://${HOLDER_NAME}:8030" \\
                --inbound-transport http 0.0.0.0 8030 \\
                --outbound-transport http \\
                --admin 0.0.0.0 8031 \\
                --admin-insecure-mode \\
                --auto-ping-connection \\
                --auto-respond-messages \\
                --auto-accept-invites \\
                --auto-accept-requests \\
                --auto-respond-credential-offer \\
                --auto-respond-credential-request \\
                --auto-respond-presentation-request ${HOLDER_AUTOSTORE_FLAG} \\
                --auto-provision \\
                --wallet-type askar \\
                --wallet-name "${HOLDER_WALLET}" \\
                --wallet-key "${HOLDER_WALLET}-key" \\
                --wallet-storage-type postgres_storage \\
                --wallet-storage-config '{"url":"${HOLDER_DB_NAME}:5432","max_connections":10,"wallet_scheme":"DatabasePerWallet"}' \\
                --wallet-storage-creds '{"account":"acapy","password":"${DB_PASSWORD}","admin_account":"acapy","admin_password":"${DB_PASSWORD}"}' \\
                --seed ${HOLDER_SEED} \\
                --genesis-url http://von-network.von-network.svc.cluster.local:9000/genesis \\
                --multitenant \\
                --multitenant-admin \\
                --jwt-secret "holder-jwt-secret-${d}" \\
                --public-invites \\
                --emit-new-didcomm-prefix \\
                --webhook-url http://webhook:5000/webhooks \\
                --log-level WARNING
          env:
            - name: POD_NAME
              valueFrom:
                fieldRef:
                  fieldPath: metadata.name
          ports:
            - { containerPort: 8030, name: http }
            - { containerPort: 8031, name: admin }
          resources:
            requests: { cpu: "300m", memory: "256Mi" }
            limits:   { cpu: "${HOLDER_CPU}", memory: "4Gi" }
          readinessProbe:
            httpGet: { path: /status/ready, port: 8031 }
            initialDelaySeconds: 30
            periodSeconds: 10
            failureThreshold: 10
          livenessProbe:
            httpGet: { path: /status/live, port: 8031 }
            initialDelaySeconds: 45
            periodSeconds: 15
            failureThreshold: 10
---
apiVersion: v1
kind: Service
metadata:
  name: ${HOLDER_NAME}
  namespace: ssi-perf
spec:
  selector:
    app: ${HOLDER_NAME}
  ports:
    - { name: http, port: 8030, targetPort: 8030 }
    - { name: admin, port: 8031, targetPort: 8031 }
  type: NodePort
EOF

    echo "  Holder domain $d: ${HOLDER_NAME} (DB: ${HOLDER_DB_NAME})"
done

echo "Generated: $OUT_FILE"
