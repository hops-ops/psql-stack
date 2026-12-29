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

refresh_aws_creds() {
  if [[ -z "${AWS_ACCESS_KEY_ID:-}" || -z "${AWS_SECRET_ACCESS_KEY:-}" ]]; then
    return 0
  fi
  local creds
  creds="$(mktemp)"
  {
    echo "[default]"
    echo "aws_access_key_id = ${AWS_ACCESS_KEY_ID}"
    echo "aws_secret_access_key = ${AWS_SECRET_ACCESS_KEY}"
    if [[ -n "${AWS_SESSION_TOKEN:-}" ]]; then
      echo "aws_session_token = ${AWS_SESSION_TOKEN}"
    fi
  } > "${creds}"
  kubectl create secret generic aws-creds -n "${NS}" \
    --from-file=creds="${creds}" \
    --dry-run=client -o yaml | kubectl apply -f -
  rm -f "${creds}"
  kubectl get pods -n crossplane-system --no-headers -o custom-columns=NAME:.metadata.name 2>/dev/null \
    | grep -E 'provider-family-aws|provider-aws' \
    | while read -r pod; do
        kubectl delete pod -n crossplane-system "${pod}" --wait=false >/dev/null 2>&1 || true
      done || true
}

list_managed() {
  local output status
  set +e
  output="$(kubectl get managed -n "${NS}" --no-headers 2>&1)"
  status=$?
  set -e
  if [[ "${status}" -ne 0 ]]; then
    if grep -qiE 'the server doesn.t have a resource type|no matches for kind|NotFound' <<<"${output}"; then
      echo ""
      return 0
    fi
    echo "failed to list managed resources: ${output}" >&2
    return 1
  fi
  # kubectl prints this when the list is empty. Treat it as no remaining resources.
  if [[ -z "${output}" || "${output}" == "No resources found" || "${output}" == No\ resources\ found* ]]; then
    echo ""
    return 0
  fi
  printf '%s\n' "${output}"
}

echo "=== refreshing AWS credentials for teardown ==="
refresh_aws_creds

echo "=== deleting CoW e2e XRs ==="
kubectl delete psqlbranches.hops.ops.com.ai --all -n "${NS}" --wait=false || true
kubectl delete psqlclusters.hops.ops.com.ai --all -n "${NS}" --wait=false || true
kubectl delete psqlstacks.hops.ops.com.ai --all -n "${NS}" --wait=false || true
kubectl delete longhornstacks.hops.ops.com.ai --all -n "${NS}" --wait=false || true

EKS_NAME="$(kubectl get eksclusters.aws.hops.ops.com.ai -n "${NS}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"

echo "=== waiting for cascade-deleted managed resources ==="
deadline=$((SECONDS + 2400))
phase1_done=0
while (( SECONDS < deadline )); do
  remaining="$(list_managed)"
  workload="$(printf '%s\n' "${remaining}" | grep -v -E 'volumesnapshotstacks|certstacks|eksclusters|snapshot-controller|cert-manager|karpenter' || true)"
  if [[ -n "${EKS_NAME}" ]]; then
    workload="$(printf '%s\n' "${workload}" | grep -v "${EKS_NAME}" || true)"
  fi
  if [[ -z "${workload}" ]]; then
    echo "cascade cleanup complete"
    phase1_done=1
    break
  fi
  echo "$(date '+%H:%M:%S') remaining:"
  echo "${workload}"
  sleep 30
done
if [[ "${phase1_done}" -ne 1 ]]; then
  echo "timed out waiting for Postgres and Longhorn resources to delete" >&2
  list_managed || true
fi

echo "=== deleting extra resources ==="
kubectl delete volumesnapshotstacks.hops.ops.com.ai --all -n "${NS}" --wait=false || true
kubectl delete certstacks.hops.ops.com.ai --all -n "${NS}" --wait=false || true
kubectl delete eksclusters.aws.hops.ops.com.ai --all -n "${NS}" --wait=false || true

deadline=$((SECONDS + 3600))
while (( SECONDS < deadline )); do
  remaining="$(list_managed)"
  if [[ -z "${remaining}" ]]; then
    echo "all managed resources deleted"
    exit 0
  fi
  echo "$(date '+%H:%M:%S') remaining:"
  echo "${remaining}"
  sleep 30
done

echo "cleanup timed out" >&2
list_managed || true
exit 1
