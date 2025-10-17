#!/usr/bin/env bash
set -euo pipefail

# CONFIG: adjust if needed
NAMESPACES=(geu-cse geu-bio geu-me)
USERS_PER_GROUP=4
STORAGECLASS="local-path"   # created by local-path-provisioner
SIZE="10Gi"                 # per-user storage
PREFIX="user"               # generated usernames user1..user56 etc.
ANNOTATE="created-by=auto-pvc-generator"

# create PVCs loop
for ns in "${NAMESPACES[@]}"; do
  echo "Ensuring namespace exists: $ns"
  kubectl get ns "$ns" >/dev/null 2>&1 || kubectl create ns "$ns"
  for i in $(seq 1 $USERS_PER_GROUP); do
    uname="${PREFIX}${i}"
    pvcname="${uname}-pvc"
    # check if PVC already exists to avoid re-creating
    if kubectl -n "$ns" get pvc "$pvcname" >/dev/null 2>&1; then
      echo "PVC $ns/$pvcname already exists — skipping"
      continue
    fi
    cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: ${pvcname}
  namespace: ${ns}
  labels:
    group: ${ns}
  annotations:
    generator: "${ANNOTATE}"
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: ${STORAGECLASS}
  resources:
    requests:
      storage: ${SIZE}
EOF
    echo "Created PVC $ns/$pvcname"
  done
done

echo "All PVCs created. Wait a short while for PVs to be provisioned by local-path-provisioner."
