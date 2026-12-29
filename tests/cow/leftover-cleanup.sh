#!/usr/bin/env bash
# Delete leftover e2e-cow-* clusters and the resources this repo creates with them.
# Never touches a cluster whose creating workflow run is still in progress,
# and never deletes the shared test VPC or subnets.
set -euo pipefail

REGION="${AWS_REGION:-us-east-2}"
ACCOUNT_ID="${AWS_ACCOUNT_ID:-034489662075}"
REPO="${GITHUB_REPOSITORY:-hops-ops/psql-stack}"
CURRENT_RUN_ID="${GITHUB_RUN_ID:-}"
REPORT="${LEFTOVER_REPORT:-/tmp/e2e-cow-leftover-report.txt}"

: > "${REPORT}"

note() {
  echo "$1" | tee -a "${REPORT}"
}

leftover_clusters() {
  aws eks list-clusters --region "${REGION}" --query 'clusters' --output text \
    | tr '\t' '\n' \
    | awk '/^e2e-cow-[0-9]+$/'
}

active_runs_json() {
  if [[ -z "${GITHUB_TOKEN:-}" ]]; then
    echo "[]"
    return 0
  fi
  local page=1
  local combined='[]'
  while true; do
    local body
    body="$(curl -fsSL \
      -H "Authorization: Bearer ${GITHUB_TOKEN}" \
      -H "Accept: application/vnd.github+json" \
      "https://api.github.com/repos/${REPO}/actions/runs?per_page=100&page=${page}")"
    local chunk
    chunk="$(printf '%s' "${body}" | python3 -c '
import json, sys
data = json.load(sys.stdin)
runs = []
for run in data.get("workflow_runs", []):
    if run.get("status") in ("queued", "in_progress", "waiting", "requested", "pending"):
        runs.append({
            "id": str(run.get("id")),
            "started": run.get("run_started_at") or run.get("created_at"),
            "status": run.get("status"),
        })
print(json.dumps(runs))
')"
    combined="$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1]) + json.loads(sys.argv[2])))' "${combined}" "${chunk}")"
    count="$(printf '%s' "${body}" | python3 -c 'import json,sys; print(len(json.load(sys.stdin).get("workflow_runs", [])))')"
    if [[ "${count}" -lt 100 ]]; then
      break
    fi
    page=$((page + 1))
  done
  printf '%s' "${combined}"
}

cluster_owned_by_other_active_run() {
  local cluster="$1"
  local created_epoch="$2"
  python3 - "${cluster}" "${created_epoch}" "${CURRENT_RUN_ID}" "${ACTIVE_RUNS}" <<'PY'
import datetime, json, sys
cluster, created, current, raw = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
runs = json.loads(raw)
for run in runs:
    if current and run["id"] == current:
        continue
    started = run.get("started")
    if not started:
        continue
    started_epoch = int(datetime.datetime.fromisoformat(started.replace("Z", "+00:00")).timestamp())
    # The e2e names the cluster with the unix time captured near the start of the run.
    if started_epoch - 300 <= created <= started_epoch + 6 * 3600:
        print(f"{cluster} belongs to in-progress run {run['id']} ({run['status']})")
        sys.exit(0)
sys.exit(1)
PY
}

inspect_cluster() {
  local cluster="$1"
  note "Inspecting leftover cluster ${cluster} before delete"
  aws eks describe-cluster --region "${REGION}" --name "${cluster}" \
    --query 'cluster.{status:status,created:createdAt,endpoint:endpoint,version:version}' --output json \
    | tee -a "${REPORT}" || note "Could not describe cluster ${cluster}"
  if aws eks update-kubeconfig --region "${REGION}" --name "${cluster}" --kubeconfig "/tmp/${cluster}.kubeconfig" >/dev/null 2>&1; then
    note "Karpenter namespace on ${cluster}:"
    kubectl --kubeconfig "/tmp/${cluster}.kubeconfig" get pods -n karpenter -o wide 2>&1 | tee -a "${REPORT}" || note "Could not list karpenter pods on ${cluster}"
    kubectl --kubeconfig "/tmp/${cluster}.kubeconfig" get events -n karpenter 2>&1 | tee -a "${REPORT}" || true
    kubectl --kubeconfig "/tmp/${cluster}.kubeconfig" get secret -n karpenter -l owner=helm 2>&1 | tee -a "${REPORT}" || true
  else
    note "Could not reach the Kubernetes API for ${cluster}"
  fi
}

delete_instances() {
  local cluster="$1"
  local ids
  ids="$(aws ec2 describe-instances --region "${REGION}" \
    --filters "Name=tag:kubernetes.io/cluster/${cluster},Values=owned" \
              "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[].InstanceId' --output text || true)"
  if [[ -n "${ids}" && "${ids}" != "None" ]]; then
    note "Terminating instances for ${cluster}: ${ids}"
    aws ec2 terminate-instances --region "${REGION}" --instance-ids ${ids} >/dev/null
    aws ec2 wait instance-terminated --region "${REGION}" --instance-ids ${ids} || note "Could not confirm instance termination for ${cluster}"
  else
    note "No running instances tagged for ${cluster}"
  fi
}

delete_volumes() {
  local cluster="$1"
  local vols
  vols="$(aws ec2 describe-volumes --region "${REGION}" \
    --filters "Name=tag:kubernetes.io/cluster/${cluster},Values=owned" \
    --query 'Volumes[].VolumeId' --output text || true)"
  if [[ -z "${vols}" || "${vols}" == "None" ]]; then
    vols="$(aws ec2 describe-volumes --region "${REGION}" \
      --filters "Name=tag:Name,Values=*${cluster}*" \
      --query 'Volumes[?State!=`deleted`].VolumeId' --output text || true)"
  fi
  if [[ -n "${vols}" && "${vols}" != "None" ]]; then
    for vol in ${vols}; do
      note "Deleting volume ${vol} for ${cluster}"
      aws ec2 delete-volume --region "${REGION}" --volume-id "${vol}" || note "Could not delete volume ${vol}"
    done
  else
    note "No leftover volumes found for ${cluster}"
  fi
}

delete_cluster() {
  local cluster="$1"
  local profiles profile status
  profiles="$(aws eks list-fargate-profiles --region "${REGION}" --cluster-name "${cluster}" --query 'fargateProfileNames' --output text || true)"
  for profile in ${profiles}; do
    if [[ -n "${profile}" && "${profile}" != "None" ]]; then
      note "Deleting Fargate profile ${profile} on ${cluster}"
      aws eks delete-fargate-profile --region "${REGION}" --cluster-name "${cluster}" --fargate-profile-name "${profile}" || true
      aws eks wait fargate-profile-deleted --region "${REGION}" --cluster-name "${cluster}" --fargate-profile-name "${profile}" || true
    fi
  done
  status="$(aws eks describe-cluster --region "${REGION}" --name "${cluster}" --query 'cluster.status' --output text 2>/dev/null || echo GONE)"
  if [[ "${status}" != "DELETING" && "${status}" != "GONE" ]]; then
    note "Deleting EKS cluster ${cluster}"
    aws eks delete-cluster --region "${REGION}" --name "${cluster}"
  fi
  if [[ "${status}" != "GONE" ]]; then
    aws eks wait cluster-deleted --region "${REGION}" --name "${cluster}"
  fi
  if aws eks describe-cluster --region "${REGION}" --name "${cluster}" >/dev/null 2>&1; then
    note "Cluster ${cluster} is still present"
    return 1
  fi
  note "Confirmed cluster ${cluster} is gone"
}

delete_queue() {
  local cluster="$1"
  local url="https://sqs.${REGION}.amazonaws.com/${ACCOUNT_ID}/${cluster}"
  if aws sqs get-queue-url --region "${REGION}" --queue-name "${cluster}" >/dev/null 2>&1; then
    note "Deleting SQS queue ${cluster}"
    aws sqs delete-queue --region "${REGION}" --queue-url "${url}" || note "Could not delete SQS queue ${cluster}"
  else
    note "SQS queue ${cluster} is already gone"
  fi
}

delete_event_rules() {
  local cluster="$1"
  local rules rule targets
  rules="$(aws events list-rules --region "${REGION}" --name-prefix "${cluster}-karpenter" --query 'Rules[].Name' --output text || true)"
  if [[ -z "${rules}" || "${rules}" == "None" ]]; then
    note "No EventBridge rules remain for ${cluster}"
    return 0
  fi
  for rule in ${rules}; do
    targets="$(aws events list-targets-by-rule --region "${REGION}" --rule "${rule}" --query 'Targets[].Id' --output text || true)"
    if [[ -n "${targets}" && "${targets}" != "None" ]]; then
      aws events remove-targets --region "${REGION}" --rule "${rule}" --ids ${targets} >/dev/null || note "Could not remove targets from ${rule}"
    fi
    note "Deleting EventBridge rule ${rule}"
    aws events delete-rule --region "${REGION}" --name "${rule}" || note "Could not delete EventBridge rule ${rule}"
  done
}

delete_iam() {
  local cluster="$1"
  local roles role policies policy
  roles="$(aws iam list-roles --query "Roles[?starts_with(RoleName, '${cluster}')].RoleName" --output text || true)"
  if [[ -z "${roles}" || "${roles}" == "None" ]]; then
    note "No IAM roles remain with prefix ${cluster}"
  else
    for role in ${roles}; do
      note "Deleting IAM role ${role}"
      aws iam list-attached-role-policies --role-name "${role}" --query 'AttachedPolicies[].PolicyArn' --output text \
        | tr '\t' '\n' | while read -r arn; do
            [[ -z "${arn}" || "${arn}" == "None" ]] && continue
            aws iam detach-role-policy --role-name "${role}" --policy-arn "${arn}" || note "Could not detach ${arn} from ${role}"
          done
      aws iam list-role-policies --role-name "${role}" --query 'PolicyNames' --output text \
        | tr '\t' '\n' | while read -r inline; do
            [[ -z "${inline}" || "${inline}" == "None" ]] && continue
            aws iam delete-role-policy --role-name "${role}" --policy-name "${inline}" || true
          done
      aws iam delete-role --role-name "${role}" || note "Could not delete IAM role ${role}"
    done
  fi
  policies="$(aws iam list-policies --scope Local --query "Policies[?starts_with(PolicyName, '${cluster}')].Arn" --output text || true)"
  if [[ -z "${policies}" || "${policies}" == "None" ]]; then
    note "No IAM policies remain with prefix ${cluster}"
  else
    for policy in ${policies}; do
      note "Deleting IAM policy ${policy}"
      aws iam delete-policy --policy-arn "${policy}" || note "Could not delete IAM policy ${policy}"
    done
  fi
}

delete_kms() {
  local cluster="$1"
  local alias key
  alias="alias/${cluster}-secrets"
  key="$(aws kms describe-key --region "${REGION}" --key-id "${alias}" --query 'KeyMetadata.KeyId' --output text 2>/dev/null || true)"
  if [[ -z "${key}" || "${key}" == "None" ]]; then
    note "KMS alias ${alias} is already gone"
    return 0
  fi
  note "Scheduling KMS key ${key} for deletion and removing ${alias}"
  aws kms delete-alias --region "${REGION}" --alias-name "${alias}" || note "Could not delete ${alias}"
  aws kms schedule-key-deletion --region "${REGION}" --key-id "${key}" --pending-window-in-days 7 || note "Could not schedule deletion of KMS key ${key}"
}

delete_network() {
  local cluster="$1"
  local groups group enis eni
  # Shared hops-test subnets and VPC stay. Only cluster-tagged leftovers are removed.
  enis="$(aws ec2 describe-network-interfaces --region "${REGION}" \
    --filters "Name=tag:cluster.k8s.amazonaws.com/name,Values=${cluster}" \
    --query 'NetworkInterfaces[].NetworkInterfaceId' --output text || true)"
  if [[ -n "${enis}" && "${enis}" != "None" ]]; then
    for eni in ${enis}; do
      note "Deleting network interface ${eni} for ${cluster}"
      aws ec2 delete-network-interface --region "${REGION}" --network-interface-id "${eni}" || note "Could not delete network interface ${eni}"
    done
  else
    note "No leftover cluster network interfaces for ${cluster}"
  fi
  groups="$(aws ec2 describe-security-groups --region "${REGION}" \
    --filters "Name=tag:aws:eks:cluster-name,Values=${cluster}" \
    --query 'SecurityGroups[].GroupId' --output text || true)"
  if [[ -z "${groups}" || "${groups}" == "None" ]]; then
    groups="$(aws ec2 describe-security-groups --region "${REGION}" \
      --filters "Name=tag:kubernetes.io/cluster/${cluster},Values=owned" \
      --query 'SecurityGroups[].GroupId' --output text || true)"
  fi
  if [[ -n "${groups}" && "${groups}" != "None" ]]; then
    for group in ${groups}; do
      note "Deleting security group ${group} for ${cluster}"
      aws ec2 delete-security-group --region "${REGION}" --group-id "${group}" || note "Could not delete security group ${group}"
    done
  else
    note "No leftover cluster security groups for ${cluster}"
  fi
}

verify_gone() {
  local cluster="$1"
  local missing=0
  if aws eks describe-cluster --region "${REGION}" --name "${cluster}" >/dev/null 2>&1; then
    note "UNCHECKED OR STILL PRESENT: cluster ${cluster}"
    missing=1
  else
    note "CONFIRMED deleted: cluster ${cluster}"
  fi
  if aws sqs get-queue-url --region "${REGION}" --queue-name "${cluster}" >/dev/null 2>&1; then
    note "STILL PRESENT: SQS queue ${cluster}"
    missing=1
  else
    note "CONFIRMED deleted: SQS queue ${cluster}"
  fi
  local roles
  roles="$(aws iam list-roles --query "Roles[?starts_with(RoleName, '${cluster}')].RoleName" --output text || true)"
  if [[ -n "${roles}" && "${roles}" != "None" ]]; then
    note "STILL PRESENT: IAM roles ${roles}"
    missing=1
  else
    note "CONFIRMED deleted: IAM roles prefixed ${cluster}"
  fi
  return "${missing}"
}

ACTIVE_RUNS="$(active_runs_json)"
note "Active workflow runs considered for skip: ${ACTIVE_RUNS}"

status=0
mapfile -t clusters < <(leftover_clusters || true)
if [[ "${#clusters[@]}" -eq 0 || -z "${clusters[0]:-}" ]]; then
  note "No e2e-cow clusters remain"
  exit 0
fi

for cluster in "${clusters[@]}"; do
  [[ -z "${cluster}" ]] && continue
  created_epoch="${cluster#e2e-cow-}"
  if cluster_owned_by_other_active_run "${cluster}" "${created_epoch}"; then
    note "Skipping ${cluster}; its workflow run is still in progress"
    continue
  fi
  note "Cleaning leftover cluster ${cluster}"
  inspect_cluster "${cluster}"
  oidc_issuer="$(aws eks describe-cluster --region "${REGION}" --name "${cluster}" --query 'cluster.identity.oidc.issuer' --output text 2>/dev/null || true)"
  delete_instances "${cluster}"
  delete_cluster "${cluster}" || status=1
  delete_volumes "${cluster}"
  delete_queue "${cluster}"
  delete_event_rules "${cluster}"
  delete_iam "${cluster}"
  if [[ -n "${oidc_issuer}" && "${oidc_issuer}" != "None" ]]; then
    provider="arn:aws:iam::${ACCOUNT_ID}:oidc-provider/${oidc_issuer#https://}"
    note "Deleting OIDC provider ${provider}"
    aws iam delete-open-id-connect-provider --open-id-connect-provider-arn "${provider}" || note "Could not delete OIDC provider ${provider}"
  else
    note "Could not determine OIDC provider for ${cluster}"
  fi
  delete_kms "${cluster}"
  delete_network "${cluster}"
  verify_gone "${cluster}" || status=1
done

remaining=""
i=0
while [[ "${i}" -lt 12 ]]; do
  remaining="$(leftover_clusters || true)"
  stale=""
  for cluster in ${remaining}; do
    [[ -z "${cluster}" ]] && continue
    created_epoch="${cluster#e2e-cow-}"
    if cluster_owned_by_other_active_run "${cluster}" "${created_epoch}"; then
      continue
    fi
    stale="${stale} ${cluster}"
  done
  stale="$(echo "${stale}" | xargs || true)"
  if [[ -z "${stale}" ]]; then
    break
  fi
  note "Waiting for e2e-cow cluster list to clear: ${stale}"
  i=$((i + 1))
  sleep 10
done
if [[ -n "${stale:-}" ]]; then
  note "e2e-cow clusters still present:"
  note "${stale}"
  status=1
else
  note "No e2e-cow clusters remain"
fi

exit "${status}"
