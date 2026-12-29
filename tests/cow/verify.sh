#!/usr/bin/env bash
# Prove a PSQLBranch is a Longhorn V2 linked clone: parent data is copied,
# branch writes stay on the branch, and parent data is unchanged.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MGMT_KUBECONFIG="${MGMT_KUBECONFIG:-}"
if [[ -z "${MGMT_KUBECONFIG}" ]]; then
  CLUSTER_NAME="$(kind get clusters | head -n1)"
  kind export kubeconfig --name "${CLUSTER_NAME}"
fi

need() { command -v "$1" >/dev/null || { echo "missing $1" >&2; exit 1; }; }
need kubectl
need aws
need python3

EKS_NAME="$(kubectl get eksclusters.aws.hops.ops.com.ai -o jsonpath='{.items[0].spec.clusterName}')"
PARENT="$(kubectl get psqlclusters.hops.ops.com.ai -o jsonpath='{.items[0].metadata.name}')"
REGION="${AWS_REGION:-us-east-2}"
BRANCH="e2e-cow-br-$(date +%s)"
TARGET_KUBECONFIG="$(mktemp)"
trap 'rm -f "${TARGET_KUBECONFIG}"' EXIT

echo "Target EKS cluster: ${EKS_NAME}"
echo "Parent PSQLCluster: ${PARENT}"
aws eks update-kubeconfig --name "${EKS_NAME}" --region "${REGION}" --kubeconfig "${TARGET_KUBECONFIG}"

k() { kubectl --kubeconfig "${TARGET_KUBECONFIG}" "$@"; }

wait_xr() {
  local kind="$1" name="$2" timeout="${3:-20m}"
  kubectl wait --for=condition=Ready --timeout="${timeout}" "${kind}" "${name}"
}

psql_exec() {
  local cluster="$1" sql="$2"
  local pod="${cluster}-1"
  local user pass db
  user="$(k get secret "${cluster}-app" -o jsonpath='{.data.username}' | base64 -d)"
  pass="$(k get secret "${cluster}-app" -o jsonpath='{.data.password}' | base64 -d)"
  db="$(k get secret "${cluster}-app" -o jsonpath='{.data.dbname}' | base64 -d || true)"
  if [[ -z "${db}" ]]; then
    db="app"
  fi
  # CNPG peer auth rejects kubectl-exec sessions for the app role on the
  # Unix socket. Connect over TCP so password authentication is used.
  k exec "${pod}" -c postgres -- env PGPASSWORD="${pass}" \
    psql -h 127.0.0.1 -U "${user}" -d "${db}" -v ON_ERROR_STOP=1 -Atqc "${sql}"
}

echo "=== seed parent database ==="
psql_exec "${PARENT}" "CREATE TABLE IF NOT EXISTS cow_probe (id text primary key, origin text not null);"
psql_exec "${PARENT}" "INSERT INTO cow_probe (id, origin) VALUES ('parent-seed', 'parent') ON CONFLICT (id) DO UPDATE SET origin = EXCLUDED.origin;"
PARENT_COUNT="$(psql_exec "${PARENT}" "SELECT count(*) FROM cow_probe WHERE id = 'parent-seed' AND origin = 'parent';")"
if [[ "${PARENT_COUNT}" != "1" ]]; then
  echo "parent seed failed" >&2
  exit 1
fi

echo "=== create copy-on-write branch ${BRANCH} ==="
PARENT_SIZE="$(kubectl get psqlcluster "${PARENT}" -o jsonpath='{.spec.storage.size}')"
CLUSTER_REF="$(kubectl get psqlcluster "${PARENT}" -o jsonpath='{.spec.clusterName}')"
cat <<EOF | kubectl apply -f -
apiVersion: hops.ops.com.ai/v1alpha1
kind: PSQLBranch
metadata:
  name: ${BRANCH}
  namespace: default
spec:
  clusterName: ${CLUSTER_REF}
  mode: auto
  source:
    name: ${PARENT}
    snapshotClassName: longhorn-snap
    storage:
      size: ${PARENT_SIZE}
  branch:
    storage:
      size: ${PARENT_SIZE}
      class: longhorn-v2-linked-clone
  scaleToZero:
    enabled: false
EOF

if ! wait_xr psqlbranches.hops.ops.com.ai "${BRANCH}" 30m; then
  echo "branch did not become Ready" >&2
  kubectl get psqlbranch "${BRANCH}" -o yaml || true
  kubectl get objects.kubernetes.m.crossplane.io -o wide || true
  kubectl describe psqlbranch "${BRANCH}" || true
  k get pvc,pods,volumesnapshot -A || true
  k describe cluster.postgresql.cnpg.io "${BRANCH}" || true
  k get events -A --sort-by=.lastTimestamp | tail -80 || true
  exit 1
fi

MODE="$(kubectl get psqlbranch "${BRANCH}" -o jsonpath='{.status.mode}')"
BOOTSTRAP="$(kubectl get psqlbranch "${BRANCH}" -o jsonpath='{.status.bootstrapMethod}')"
CLONE_SC="$(kubectl get psqlbranch "${BRANCH}" -o jsonpath='{.status.cloneStorageClass}')"
echo "branch mode=${MODE} bootstrap=${BOOTSTRAP} cloneStorageClass=${CLONE_SC}"
if [[ "${MODE}" != "linkedClone" || "${BOOTSTRAP}" != "linkedClone" ]]; then
  echo "branch did not select linked-clone CoW" >&2
  kubectl get psqlbranch "${BRANCH}" -o yaml || true
  exit 1
fi
if [[ "${CLONE_SC}" != "longhorn-v2-linked-clone" ]]; then
  echo "unexpected clone storage class: ${CLONE_SC}" >&2
  exit 1
fi

BRANCH_PVC="${BRANCH}-1"
PVC_SC="$(k get pvc "${BRANCH_PVC}" -o jsonpath='{.spec.storageClassName}')"
PVC_DS_KIND="$(k get pvc "${BRANCH_PVC}" -o jsonpath='{.spec.dataSource.kind}')"
echo "branch PVC ${BRANCH_PVC} storageClass=${PVC_SC} dataSource=${PVC_DS_KIND}"
if [[ "${PVC_SC}" != "longhorn-v2-linked-clone" ]]; then
  echo "branch PVC is not using the linked-clone StorageClass" >&2
  k get pvc "${BRANCH_PVC}" -o yaml || true
  exit 1
fi
if [[ "${PVC_DS_KIND}" != "VolumeSnapshot" ]]; then
  echo "branch PVC dataSource is not a VolumeSnapshot" >&2
  k get pvc "${BRANCH_PVC}" -o yaml || true
  exit 1
fi

PV_NAME="$(k get pvc "${BRANCH_PVC}" -o jsonpath='{.spec.volumeName}')"
LH_CLONE_MODE="$(k get volumes.longhorn.io -n longhorn-system "${PV_NAME}" -o jsonpath='{.spec.cloneMode}' 2>/dev/null || true)"
if [[ -z "${LH_CLONE_MODE}" ]]; then
  LH_CLONE_MODE="$(k get volumes.longhorn.io -n longhorn-system "${PV_NAME}" -o jsonpath='{.status.cloneMode}' 2>/dev/null || true)"
fi
echo "Longhorn volume ${PV_NAME} cloneMode=${LH_CLONE_MODE:-unknown}"
if [[ "${LH_CLONE_MODE}" != "linked-clone" ]]; then
  echo "Longhorn volume is not a linked clone (cloneMode=${LH_CLONE_MODE:-missing})" >&2
  k get volumes.longhorn.io -n longhorn-system "${PV_NAME}" -o yaml || true
  exit 1
fi

echo "=== branch inherited parent data ==="
BRANCH_SEED="$(psql_exec "${BRANCH}" "SELECT origin FROM cow_probe WHERE id = 'parent-seed';")"
if [[ "${BRANCH_SEED}" != "parent" ]]; then
  echo "branch did not inherit parent seed row (got '${BRANCH_SEED}')" >&2
  exit 1
fi

echo "=== branch writes independently ==="
psql_exec "${BRANCH}" "INSERT INTO cow_probe (id, origin) VALUES ('branch-write', 'branch');"
BRANCH_WRITE="$(psql_exec "${BRANCH}" "SELECT origin FROM cow_probe WHERE id = 'branch-write';")"
if [[ "${BRANCH_WRITE}" != "branch" ]]; then
  echo "branch write failed" >&2
  exit 1
fi

echo "=== parent data unaffected ==="
PARENT_SEED="$(psql_exec "${PARENT}" "SELECT origin FROM cow_probe WHERE id = 'parent-seed';")"
PARENT_BRANCH_ROW="$(psql_exec "${PARENT}" "SELECT count(*) FROM cow_probe WHERE id = 'branch-write';")"
if [[ "${PARENT_SEED}" != "parent" ]]; then
  echo "parent seed row changed" >&2
  exit 1
fi
if [[ "${PARENT_BRANCH_ROW}" != "0" ]]; then
  echo "parent observed branch write" >&2
  exit 1
fi

echo "=== delete branch and confirm clone cleanup ==="
kubectl delete psqlbranch "${BRANCH}" --wait=true --timeout=20m

# Crossplane finishes deleting the PSQLBranch XR before CNPG and Longhorn
# finish reclaiming the clone PVC and volume. Poll until both are gone.
wait_gone() {
  local desc="$1"
  shift
  local deadline=$((SECONDS + 600))
  local output status
  while (( SECONDS < deadline )); do
    set +e
    output="$("$@" --ignore-not-found -o name 2>&1)"
    status=$?
    set -e
    if [[ "${status}" -ne 0 ]]; then
      echo "failed to check whether ${desc} was deleted: ${output}" >&2
      return 1
    fi
    if [[ -z "${output}" ]]; then
      echo "${desc} deleted"
      return 0
    fi
    sleep 5
  done
  echo "${desc} still present after PSQLBranch delete" >&2
  return 1
}

if ! wait_gone "branch PVC ${BRANCH_PVC}" k get pvc "${BRANCH_PVC}"; then
  k get pvc || true
  k get volumes.longhorn.io -n longhorn-system || true
  exit 1
fi
if [[ -n "${PV_NAME}" ]] && ! wait_gone "Longhorn volume ${PV_NAME}" k get volumes.longhorn.io -n longhorn-system "${PV_NAME}"; then
  k get volumes.longhorn.io -n longhorn-system || true
  exit 1
fi

PARENT_PVC="${PARENT}-1"
PARENT_PVC_PHASE="$(k get pvc "${PARENT_PVC}" -o jsonpath='{.status.phase}')"
if [[ "${PARENT_PVC_PHASE}" != "Bound" ]]; then
  echo "parent PVC ${PARENT_PVC} is not Bound after branch delete (phase=${PARENT_PVC_PHASE})" >&2
  k get pvc || true
  exit 1
fi

PARENT_AFTER="$(psql_exec "${PARENT}" "SELECT origin FROM cow_probe WHERE id = 'parent-seed';")"
if [[ "${PARENT_AFTER}" != "parent" ]]; then
  echo "parent data changed after branch delete" >&2
  exit 1
fi

echo "CoW verification passed"
