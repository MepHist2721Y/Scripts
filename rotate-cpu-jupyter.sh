#!/usr/bin/env bash
set -euo pipefail

# ---------- CONFIG ----------
NAMESPACES=(geu-bio geu-cse geu-me)
USERS_PER_GROUP=4            # change to 56 in production
PVC_PATTERN="user%s-pvc"
IMAGE="nvcr.io/nvidia/pytorch:23.03-py3"
PORT_BASE=11000
DURATION=90               # seconds per namespace window
NODE_NAME="nvidiadgx"        # set to "" to let scheduler choose

JUPYTER_CMD='jupyter lab --ip=0.0.0.0 --no-browser --NotebookApp.token="${JUPYTER_TOKEN}" --NotebookApp.port=${JUPYTER_PORT} --NotebookApp.allow_origin="*"'

CPU_REQUEST="500m"
MEM_REQUEST="1Gi"

CSV_FILE="/home/admindgx/jupyter_tokens.csv"
TMPDIR="${TMPDIR:-/tmp}"
SLEEP_BETWEEN_CYCLES=10      # seconds between full rotation cycles
# ---------- end CONFIG ----------

KUBECTL=$(command -v kubectl)
if [ -z "$KUBECTL" ]; then
  echo "kubectl not found. Aborting." >&2
  exit 1
fi

log() { echo "[$(date -u +'%Y-%m-%dT%H:%M:%SZ')] $*"; }

# ---------- CSV UTILS ----------
init_csv() {
  if [ ! -f "$CSV_FILE" ]; then
    mkdir -p "$(dirname "$CSV_FILE")" || true
    echo "timestamp,namespace,user,port,token,pod" > "$CSV_FILE"
    log "Created CSV file $CSV_FILE with header"
  fi
}

csv_write_unique() {
  ns="$1"; user="$2"; port="$3"; token="$4"; pod="$5"
  if grep -qE "^.*,$ns,$user," "$CSV_FILE" 2>/dev/null; then
    log "CSV already contains entry for $ns/$user, skipping append"
    return 0
  fi
  ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  line="${ts},${ns},${user},${port},${token},${pod}"
  tmp="$(mktemp "$TMPDIR/jtok.XXXXXX")"
  echo "$line" > "$tmp"
  cat "$tmp" >> "$CSV_FILE"
  rm -f "$tmp"
  log "Appended token to CSV for $ns/$user (port=$port)"
}
# ---------- END CSV UTILS ----------

create_secret_if_missing() {
  ns="$1"; user="$2"; port="$3"; token="$4"
  secret_name="${user}-jupyter-secret"

  if $KUBECTL -n "$ns" get secret "$secret_name" >/dev/null 2>&1; then
    log "Secret $ns/$secret_name exists -> reusing"
    sec_token=$($KUBECTL -n "$ns" get secret "$secret_name" -o jsonpath='{.data.JUPYTER_TOKEN}' 2>/dev/null || echo "")
    sec_port=$($KUBECTL -n "$ns" get secret "$secret_name" -o jsonpath='{.data.JUPYTER_PORT}' 2>/dev/null || echo "")
    if [ -n "$sec_token" ]; then token=$(echo "$sec_token" | base64 --decode); fi
    if [ -n "$sec_port" ]; then port=$(echo "$sec_port" | base64 --decode); fi
    csv_write_unique "$ns" "$user" "$port" "$token" ""
  else
    log "Creating secret $ns/$secret_name (port=$port)"
    $KUBECTL -n "$ns" create secret generic "$secret_name" \
      --from-literal=JUPYTER_TOKEN="$token" \
      --from-literal=JUPYTER_PORT="$port"
    csv_write_unique "$ns" "$user" "$port" "$token" ""
  fi
}

create_jupyter_pod() {
  ns="$1"; user="$2"; port="$3"; token="$4"; idx="$5"
  podname="${user}-jupyter-pod"
  pvcname="${user}-pvc"
  secretname="${user}-jupyter-secret"

  nodeblock=""
  if [ -n "$NODE_NAME" ]; then
    nodeblock="nodeName: ${NODE_NAME}"
  fi

  log "Creating pod $ns/$podname (port=$port, pvc=$pvcname)"
  cat <<EOF | $KUBECTL apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: ${podname}
  namespace: ${ns}
  labels:
    app: jupyter
    user: ${user}
spec:
  ${nodeblock}
  hostNetwork: true
  restartPolicy: Never
  containers:
  - name: jupyter
    image: ${IMAGE}
    imagePullPolicy: IfNotPresent
    command: ["/bin/sh","-c"]
    args:
      - |
        export JUPYTER_PORT=\$(cat /etc/jupyter/JUPYTER_PORT)
        export JUPYTER_TOKEN=\$(cat /etc/jupyter/JUPYTER_TOKEN)
        export NVIDIA_VISIBLE_DEVICES=none
        ${JUPYTER_CMD}
    resources:
      requests:
        cpu: "${CPU_REQUEST}"
        memory: "${MEM_REQUEST}"
      limits:
        cpu: "${CPU_REQUEST}"
        memory: "${MEM_REQUEST}"
    volumeMounts:
      - name: user-data
        mountPath: /workspace/data
      - name: jupyter-secret
        mountPath: /etc/jupyter
        readOnly: true
  volumes:
    - name: user-data
      persistentVolumeClaim:
        claimName: ${pvcname}
    - name: jupyter-secret
      secret:
        secretName: ${secretname}
EOF
  echo "$podname"
}

delete_namespace_pods() {
  ns="$1"
  log "Deleting pods in namespace $ns"
  $KUBECTL -n "$ns" get pods -l app=jupyter -o name 2>/dev/null | xargs -r $KUBECTL -n "$ns" delete
}

gen_token() {
  ns="$1"; user="$2"
  echo -n "${user}@${ns}" | sha256sum | awk '{print $1}' | cut -c1-20
}

init_csv

# ---------- MAIN LOOP ----------
while true; do
  log "=== Starting full rotation cycle ==="
  global_index=0

  for ns in "${NAMESPACES[@]}"; do
    log "=== Activating namespace: $ns for $DURATION seconds ==="

    for i in $(seq 1 "$USERS_PER_GROUP"); do
      user="user${i}"
      pvcname=$(printf "$PVC_PATTERN" "$i")
      port=$((PORT_BASE + global_index))
      token=$(gen_token "$ns" "$user")

      if ! $KUBECTL get ns "$ns" >/dev/null 2>&1; then
        log "Namespace $ns missing; creating"
        $KUBECTL create ns "$ns"
      fi

      if ! $KUBECTL -n "$ns" get pvc "$pvcname" >/dev/null 2>&1; then
        log "PVC $ns/$pvcname not found — skipping $user"
        global_index=$((global_index + 1))
        continue
      fi

      create_secret_if_missing "$ns" "$user" "$port" "$token"
      podname=$(create_jupyter_pod "$ns" "$user" "$port" "$token" "$global_index") || {
        log "Failed pod for $ns/$user"
        global_index=$((global_index + 1))
        continue
      }

      csv_write_unique "$ns" "$user" "$port" "$token" "$podname"
      global_index=$((global_index + 1))
      sleep 0.3
    done

    end=$((SECONDS + DURATION))
    while [ $SECONDS -lt $end ]; do
      $KUBECTL -n "$ns" get pods -l app=jupyter -o wide || true
      sleep 10
    done

    delete_namespace_pods "$ns"
    sleep 5
  done

  log "=== Full rotation cycle complete — restarting in ${SLEEP_BETWEEN_CYCLES}s ==="
  sleep "$SLEEP_BETWEEN_CYCLES"
done
