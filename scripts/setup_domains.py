#!/usr/bin/env python3
"""Setup for the IV-independent + Holder-domain architecture.

Performs Schema/CredDef creation and connection establishment concurrently
using a ThreadPoolExecutor.

Usage: python3 setup_domains.py <num_iv> <num_holder_domains>
"""

import json
import os
import subprocess
import sys
import time
import urllib.request
import urllib.error
from concurrent.futures import ThreadPoolExecutor, as_completed

NS = "ssi-perf"
NODE_IP = os.environ["NODE_IP"]
LEDGER_URL = os.environ.get("LEDGER_URL", "")
IV_SEED = os.environ.get("IV_SEED", "issuer00000000000000000000000000")
HOLDER_SEED = os.environ.get("HOLDER_SEED", "holder00000000000000000000000000")
NUM_ATTRS = int(os.environ.get("NUM_ATTRS", "10"))
WEBHOOK_CLUSTER_URL = "http://webhook:5000/webhooks"
PARALLEL_BATCH = 8  # max concurrent ledger writes (keep low to avoid propagation issues)


def api_call(url, data=None, headers=None, method=None, timeout=60, retries=5):
    """Simple HTTP call with retry."""
    if headers is None:
        headers = {"Content-Type": "application/json"}
    body = json.dumps(data).encode() if data else None
    for attempt in range(retries):
        try:
            req = urllib.request.Request(url, data=body, headers=headers, method=method)
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return json.loads(resp.read())
        except urllib.error.HTTPError as e:
            err_body = e.read().decode()[:200]
            if e.code == 400 or attempt == retries - 1:
                raise RuntimeError(f"HTTP {e.code} from {url}: {err_body}") from e
            time.sleep(2)
        except (TimeoutError, OSError, urllib.error.URLError) as e:
            if attempt == retries - 1:
                raise RuntimeError(f"Timeout/connection error from {url}: {e}") from e
            print(f"  Retry {attempt+1}/{retries} for {url}: {e}")
            time.sleep(3)


def get_nodeport(svc):
    """Get NodePort for a service."""
    result = subprocess.run(
        ["kubectl", "-n", NS, "get", "svc", svc, "-o",
         "jsonpath={.spec.ports[?(@.name==\"admin\")].nodePort}"],
        capture_output=True, text=True
    )
    return result.stdout.strip()


def wait_for_ready(url, label, max_attempts=30):
    """Wait for an ACA-Py instance to be ready."""
    for attempt in range(max_attempts):
        try:
            api_call(f"{url}/status/ready", timeout=5)
            return True
        except Exception:
            if attempt % 5 == 0:
                print(f"  Waiting for {label}... ({attempt}/{max_attempts})")
            time.sleep(5)
    raise RuntimeError(f"{label} not ready after {max_attempts} attempts")


def setup_single_iv(iv, iv_url, schema_attrs):
    """Setup a single IV: get DID, create schema, create creddef."""
    # Get public DID
    did_result = api_call(f"{iv_url}/wallet/did/public")
    iv_did = did_result["result"]["did"]

    # Create schema
    schema_body = {
        "schema_name": "perf_schema",
        "schema_version": f"1.{int(time.time())}{iv}",
        "attributes": schema_attrs,
    }
    schema_result = api_call(f"{iv_url}/schemas", data=schema_body)
    schema_id = schema_result.get("sent", {}).get("schema_id") or schema_result.get("schema_id")

    # Create credential definition with retry for ledger propagation delay
    # When many IVs write schemas concurrently, the ledger may not have
    # propagated the schema by the time creddef creation references it.
    creddef_body = {
        "schema_id": schema_id,
        "support_revocation": False,
        "tag": f"perf_iv{iv}",
    }
    tag = f"perf_iv{iv}"
    creddef_id = None
    for creddef_attempt in range(10):
        try:
            creddef_result = api_call(f"{iv_url}/credential-definitions", data=creddef_body)
            creddef_id = (creddef_result.get("sent", {}).get("credential_definition_id")
                          or creddef_result.get("credential_definition_id"))
            break
        except RuntimeError as e:
            err_msg = str(e)
            if "already exists" in err_msg:
                # Ledger processed the cred def on a timed-out attempt; look it up
                created = api_call(f"{iv_url}/credential-definitions/created?schema_id={schema_id}&tag={tag}")
                ids = created.get("credential_definition_ids", [])
                if ids:
                    creddef_id = ids[0]
                    print(f"  IV-{iv}: CredDef already existed, recovered: {creddef_id}")
                    break
                else:
                    raise
            elif "has no schema" in err_msg and creddef_attempt < 9:
                # Schema not yet propagated on ledger, wait and retry
                print(f"  IV-{iv}: Schema not yet on ledger, retry {creddef_attempt+1}/10...")
                time.sleep(5 * (creddef_attempt + 1))
                continue
            else:
                raise
    if creddef_id is None:
        raise RuntimeError(f"IV-{iv}: Failed to create creddef after 10 attempts")

    print(f"  IV-{iv}: DID={iv_did} CredDef={creddef_id}")
    return iv, iv_did, schema_id, creddef_id


def establish_connection(iv, iv_url, holder_url, token, tenant_label):
    """Establish a single IV-Holder connection."""
    # Create OOB invitation from IV
    inv_result = api_call(f"{iv_url}/out-of-band/create-invitation", data={
        "handshake_protocols": ["https://didcomm.org/didexchange/1.0"]
    })
    invitation = inv_result["invitation"]

    # Holder receives invitation
    recv_result = api_call(
        f"{holder_url}/out-of-band/receive-invitation",
        data=invitation,
        headers={
            "Content-Type": "application/json",
            "Authorization": f"Bearer {token}",
        },
    )
    holder_conn = recv_result["connection_id"]

    # Wait for connection to become active
    state = "pending"
    for _ in range(30):
        try:
            conn_result = api_call(
                f"{holder_url}/connections/{holder_conn}",
                headers={"Authorization": f"Bearer {token}"},
            )
            state = conn_result.get("state", "pending")
            if state in ("active", "completed", "response"):
                break
        except Exception:
            pass
        time.sleep(1)

    # Find IV-side connection ID
    iv_conns = api_call(f"{iv_url}/connections")
    iv_conn = None
    for c in iv_conns.get("results", []):
        if c.get("their_label") == tenant_label:
            iv_conn = c["connection_id"]
    if not iv_conn:
        # Fallback: get the latest connection
        for c in sorted(iv_conns.get("results", []), key=lambda x: x.get("created_at", ""), reverse=True):
            iv_conn = c["connection_id"]
            break

    print(f"  Connection: IV-{iv} <-> {tenant_label} ({state})")
    return iv, holder_conn, iv_conn, state


def main():
    num_iv = int(sys.argv[1]) if len(sys.argv) > 1 else 1
    num_holder_domains = int(sys.argv[2]) if len(sys.argv) > 2 else 1

    print("=== SSI Performance Experiment: Setup (Parallel) ===")
    print(f"  IV instances:    {num_iv} (local wallet)")
    print(f"  Holder domains:  {num_holder_domains} (PostgreSQL)")
    print(f"  Parallelism:     {PARALLEL_BATCH}")

    # Resolve LEDGER_URL if not set
    global LEDGER_URL
    if not LEDGER_URL:
        von_port = subprocess.run(
            ["kubectl", "-n", "von-network", "get", "svc", "von-network",
             "-o", "jsonpath={.spec.ports[?(@.name==\"web\")].nodePort}"],
            capture_output=True, text=True
        ).stdout.strip()
        LEDGER_URL = f"http://{NODE_IP}:{von_port}"

    # 1. Register DIDs
    print("\n[1] Registering DIDs on ledger...")
    api_call(f"{LEDGER_URL}/register", data={
        "seed": IV_SEED, "role": "TRUST_ANCHOR", "alias": "issuer"
    })
    api_call(f"{LEDGER_URL}/register", data={
        "seed": HOLDER_SEED, "role": "TRUST_ANCHOR", "alias": "holder"
    })
    print("  DIDs registered.")

    schema_attrs = [f"attr_{i}" for i in range(NUM_ATTRS)]

    # 2. Resolve IV URLs
    print("\n[2] Resolving IV URLs...")
    iv_urls = {}
    for iv in range(num_iv):
        port = get_nodeport(f"acapy-iv-{iv}")
        iv_urls[iv] = f"http://{NODE_IP}:{port}"

    # 3. Setup IVs in parallel (Schema + CredDef)
    print(f"\n[3] Setting up {num_iv} IV instances (parallel, batch={PARALLEL_BATCH})...")
    t0 = time.time()
    iv_creddef_ids = {}
    iv_schema_ids = {}

    with ThreadPoolExecutor(max_workers=PARALLEL_BATCH) as executor:
        futures = {
            executor.submit(setup_single_iv, iv, iv_urls[iv], schema_attrs): iv
            for iv in range(num_iv)
        }
        for future in as_completed(futures):
            iv, did, schema_id, creddef_id = future.result()
            iv_schema_ids[iv] = schema_id
            iv_creddef_ids[iv] = creddef_id

    elapsed = time.time() - t0
    print(f"  {num_iv} IVs setup in {elapsed:.1f}s")

    # 4. Setup Holder domains and connections
    print(f"\n[4] Setting up {num_holder_domains} Holder domains and connections...")
    t0 = time.time()

    # Create tenants first (sequential, one per domain)
    domain_info = {}  # domain -> {holder_url, token, wallet_id, tenant_label}
    for d in range(num_holder_domains):
        holder_svc = f"acapy-holder-{d}"
        port = get_nodeport(holder_svc)
        holder_url = f"http://{NODE_IP}:{port}"

        wait_for_ready(holder_url, holder_svc)

        tenant_label = f"holder_domain_{d}"
        tenant_result = api_call(f"{holder_url}/multitenancy/wallet", data={
            "key_management_mode": "managed",
            "label": tenant_label,
            "wallet_dispatch_type": "default",
            "wallet_key": f"domainkey{d}",
            "wallet_name": f"domain-{d}-tenant",
            "wallet_type": "askar",
            "wallet_webhook_urls": [WEBHOOK_CLUSTER_URL],
        })
        token = tenant_result.get("token", "")
        wallet_id = tenant_result.get("wallet_id", "")
        if not token:
            print(f"  ERROR: Tenant creation failed for domain {d}: {tenant_result}")
            sys.exit(1)
        print(f"  Holder domain {d}: tenant={tenant_label} ({wallet_id})")
        domain_info[d] = {
            "holder_url": holder_url,
            "holder_svc": holder_svc,
            "token": token,
            "wallet_id": wallet_id,
            "tenant_label": tenant_label,
        }

    # Establish connections in parallel
    connections = []
    with ThreadPoolExecutor(max_workers=PARALLEL_BATCH) as executor:
        futures = {}
        for iv in range(num_iv):
            d = iv % num_holder_domains
            info = domain_info[d]
            f = executor.submit(
                establish_connection,
                iv, iv_urls[iv], info["holder_url"], info["token"], info["tenant_label"],
            )
            futures[f] = (iv, d)

        for future in as_completed(futures):
            iv, d = futures[future]
            try:
                iv_idx, holder_conn, iv_conn, state = future.result()
                info = domain_info[d]
                connections.append({
                    "iv_index": iv_idx,
                    "holder_domain": d,
                    "iv_svc": f"acapy-iv-{iv_idx}",
                    "holder_svc": info["holder_svc"],
                    "iv_url": iv_urls[iv_idx],
                    "holder_url": info["holder_url"],
                    "tenant_label": info["tenant_label"],
                    "token": info["token"],
                    "wallet_id": info["wallet_id"],
                    "holder_connection_id": holder_conn,
                    "iv_connection_id": iv_conn,
                    "creddef_id": iv_creddef_ids[iv_idx],
                    "schema_id": iv_schema_ids[iv_idx],
                })
            except Exception as e:
                print(f"  ERROR: Connection failed for IV-{iv}: {e}")

    elapsed = time.time() - t0
    print(f"  {len(connections)} connections in {elapsed:.1f}s")

    # Sort by iv_index for consistent ordering
    connections.sort(key=lambda c: c["iv_index"])

    # Save
    setup_dir = os.path.join(os.path.dirname(__file__), "..", ".setup")
    os.makedirs(setup_dir, exist_ok=True)
    conn_file = os.path.join(setup_dir, "connections.json")
    with open(conn_file, "w") as f:
        json.dump(connections, f, indent=2)

    print(f"\n=== Setup complete ===")
    print(f"  IV instances:     {num_iv}")
    print(f"  Holder domains:   {num_holder_domains}")
    print(f"  Total connections: {len(connections)} ({num_iv} IVs × {num_holder_domains} holder domains)")
    print(f"  Connections file:  {conn_file}")


if __name__ == "__main__":
    main()
