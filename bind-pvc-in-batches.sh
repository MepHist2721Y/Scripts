#!/usr/bin/env bash
set -euo pipefail

NAMESPACE="$1"      # e.g., geu-cse
START="$2"          # start index, e.g., 1
END="$3"            # end index, e.g., 56
BATCH_SIZE="${4:-10}"

for i in $(seq "$START" "$END" "$BATCH_SIZE"); do
  echo "Processing batch starting at $i"
  # build batch list
  batch_end=$(( i + BATCH_SIZE - 1 ))
  if [ "$batch_end" -gt "$END" ]; then batch_end=$END; fi

  pods=()
  for j in $(seq "$i" "$batch_end"); do
    pvc="user${j}-pvc"
    pod="bind-${j}"
    cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: Pod
metadata:
  name: ${pod}
  namespace: ${NAMESPACE}
spec:
  containers:
  - name: sleep
    image: busybox
    command: ["sh","-c","sleep 300"]
    resources:
      requests:
        cpu: "100m"
        memory: "64Mi"
      limits:
        cpu: "500m"
        memory: "256Mi"
    volumeMounts:
    - name: data
      mountPath: /data
  volumes:
  - name: data
    persistentVolumeClaim:
      claimName: ${pvc}
  restartPolicy: Never
EOF
    pods+=("${pod}")
    echo "Created pod ${pod} for PVC ${pvc}"
  done

  # wait until all PVCs in this batch are Bound (with timeout)
  echo "Waiting for PVCs to be Bound..."
  timeout=$((120))   # seconds
  elapsed=0
  interval=5
  while true; do
    all_bound=true
    for j in $(seq "$i" "$batch_end"); do
      pvc="user${j}-pvc"
      status=$(kubectl -n "$NAMESPACE" get pvc "$pvc" -o jsonpath='{.status.phase}' 2>/dev/null || echo "Missing")
      if [ "$status" != "Bound" ]; then
        all_bound=false
        break
      fi
    done
    if $all_bound; then
      echo "Batch $i..$batch_end all Bound"
      break
    fi
    if [ "$elapsed" -ge "$timeout" ]; then
      echo "Timeout waiting for batch $i..$batch_end to bind; moving on"
      break
    fi
    sleep $interval
    elapsed=$((elapsed + interval))
  done

  # delete temporary pods
  for p in "${pods[@]}"; do
    kubectl delete pod "$p" -n "$NAMESPACE" --ignore-not-found
  done

  sleep 2
done

echo "Done."
