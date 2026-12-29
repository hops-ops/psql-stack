#!/usr/bin/env bash
# Tear down CoW e2e resources left by skipDelete, including Longhorn and EKS.
set -euo pipefail

CLUSTER_NAME="$(kind get clusters | head -n1 || true)"
if [[ -z "${CLUSTER_NAME}" ]]; then
  echo "No kind cluster found, skipping cleanup"
  exit 0
fi
kind export kubeconfig --name "${CLUSTER_NAME}"

NS=default
echo "=== deleting CoW e2e XRs ==="
kubectl delete psqlbranches.hops.ops.com.ai --all -n "${NS}" --wait=false || true
kubectl delete psqlclusters.hops.ops.com.ai --all -n "${NS}" --wait=false || true
kubectl delete psqlstacks.hops.ops.com.ai --all -n "${NS}" --wait=false || true
kubectl delete longhornstacks.hops.ops.com.ai --all -n "${NS}" --wait=false || true

echo "=== waiting for cascade-deleted managed resources ==="
deadline=$((SECONDS + 2400))
while (( SECONDS < deadline )); do
  remaining="$(kubectl get managed -n "${NS}" --no-headers 2>/dev/null | grep -v -E 'volumesnapshotstacks|certstacks|eksclusters' || true)"
  if [[ -z "${remaining}" ]]; then
    echo "cascade cleanup complete"
    break
  fi
  echo "$(date '+%H:%M:%S') remaining:"
  echo "${remaining}"
  sleep 30
done

echo "=== deleting extra resources ==="
kubectl delete volumesnapshotstacks.hops.ops.com.ai --all -n "${NS}" --wait=false || true
kubectl delete certstacks.hops.ops.com.ai --all -n "${NS}" --wait=false || true
kubectl delete eksclusters.aws.hops.ops.com.ai --all -n "${NS}" --wait=false || true

deadline=$((SECONDS + 3600))
while (( SECONDS < deadline )); do
  remaining="$(kubectl get managed -n "${NS}" --no-headers 2>/dev/null || true)"
  if [[ -z "${remaining}" ]]; then
    echo "all managed resources deleted"
    exit 0
  fi
  echo "$(date '+%H:%M:%S') remaining:"
  echo "${remaining}"
  sleep 30
done

echo "cleanup timed out" >&2
kubectl get managed -n "${NS}" || true
exit 1
