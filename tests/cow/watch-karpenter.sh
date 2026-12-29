#!/usr/bin/env bash
# Watch the Karpenter Helm release while the CoW e2e is running.
# A release that stays unsynced with no Helm state never started an install.
# Print the reconcile error, then restart provider-helm once so a stalled
# chart pull can retry. The watcher does not fail the test by itself.
set -euo pipefail

stall_seconds="${KARPENTER_STALL_SECONDS:-900}"
restarted=0
stalled_since=0

dump_release() {
  local release="$1"
  echo "Karpenter release ${release} stayed unsynced with no Helm state"
  kubectl get "${release}" -o yaml || true
  kubectl describe "${release}" || true
  kubectl get events -A --field-selector "involvedObject.name=${release#*/}" || true
  kubectl get pods -n crossplane-system -o wide || true
  kubectl logs -n crossplane-system -l pkg.crossplane.io/provider=provider-helm --tail=200 \
    | grep -Eiv 'aws_secret_access_key|aws_session_token|aws_access_key_id|authorization:' || true
}

restart_helm_provider() {
  echo "Restarting provider-helm so the Karpenter chart pull can retry"
  kubectl get pods -n crossplane-system --no-headers -o custom-columns=NAME:.metadata.name 2>/dev/null \
    | grep -E 'provider-helm' \
    | while read -r pod; do
        kubectl delete pod -n crossplane-system "${pod}" --wait=false >/dev/null 2>&1 || true
      done || true
}

while true; do
  cluster="$(kind get clusters 2>/dev/null | head -n1 || true)"
  if [[ -z "${cluster}" ]]; then
    sleep 10
    continue
  fi
  kind export kubeconfig --name "${cluster}" >/dev/null 2>&1 || true

  release="$(kubectl get release.helm.m.crossplane.io -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -E -- '-karpenter$' | head -n1 || true)"
  if [[ -z "${release}" ]]; then
    sleep 15
    continue
  fi

  synced="$(kubectl get "release.helm.m.crossplane.io/${release}" -o jsonpath='{.status.conditions[?(@.type=="Synced")].status}' 2>/dev/null || true)"
  state="$(kubectl get "release.helm.m.crossplane.io/${release}" -o jsonpath='{.status.atProvider.state}' 2>/dev/null || true)"
  if [[ "${synced}" == "True" && "${state}" == "deployed" ]]; then
    echo "Karpenter release ${release} is deployed"
    exit 0
  fi

  if [[ "${synced}" != "True" && -z "${state}" ]]; then
    now="$(date +%s)"
    if [[ "${stalled_since}" -eq 0 ]]; then
      stalled_since="${now}"
    elif (( now - stalled_since >= stall_seconds )); then
      dump_release "release.helm.m.crossplane.io/${release}"
      if [[ "${restarted}" -eq 0 ]]; then
        restart_helm_provider
        restarted=1
        stalled_since="${now}"
      fi
    fi
  else
    stalled_since=0
  fi
  sleep 20
done
