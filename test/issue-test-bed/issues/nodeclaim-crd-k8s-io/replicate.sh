#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BED_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
REPO_DIR="$(cd "${BED_DIR}/../.." && pwd)"

WAIT_SECONDS="${WAIT_SECONDS:-90}"
SCALE="${SCALE:-1}"

WL_KUBECONFIG="${BED_DIR}/kubeconfig/karpenter-docker.kubeconfig"
RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)"
OUT_DIR="${SCRIPT_DIR}/runs/${RUN_ID}"
mkdir -p "${OUT_DIR}"

wl_kubectl() {
  kubectl --kubeconfig "${WL_KUBECONFIG}" "$@"
}

echo "nodeclaim-crd-k8s-io reproduction; evidence in ${OUT_DIR}"

# 1. Ensure clusters and Karpenter (from charts/karpenter) are up.
if [[ ! -f "${WL_KUBECONFIG}" ]] || ! wl_kubectl get deployment -n karpenter karpenter >/dev/null 2>&1; then
  echo "==> Clusters not ready; running make clusters"
  make -C "${BED_DIR}" clusters
fi

# 2. Deploy pending workload to trigger NodeClaim creation.
echo "==> Deploying scale-up workload (replicas=${SCALE})"
make -C "${BED_DIR}" workloads SCALE_UP_REPLICAS="${SCALE}"

# 3. Poll Karpenter logs for the CRD CEL validation rejection.
echo "==> Waiting up to ${WAIT_SECONDS}s for Karpenter NodeClaim creation attempt"
REPRODUCED=0
ERROR_PATTERN='label domain \"k8s.io\" is restricted'
DEADLINE=$(( $(date +%s) + WAIT_SECONDS ))

while (( $(date +%s) < DEADLINE )); do
  logs="$(wl_kubectl -n karpenter logs deployment/karpenter --tail=200 2>/dev/null || true)"
  if grep -Fq "${ERROR_PATTERN}" <<< "${logs}"; then
    REPRODUCED=1
    break
  fi
  sleep 5
done

# 4. Collect proof artifacts.
wl_kubectl -n karpenter logs deployment/karpenter > "${OUT_DIR}/karpenter.log" 2>&1 || true

{
  echo "=== Pods (default) ==="
  wl_kubectl get pods -n default -o wide
  echo
  echo "=== NodePools ==="
  wl_kubectl get nodepools -o wide
  echo
  echo "=== ClusterAPINodeClasses ==="
  wl_kubectl get clusterapinodeclasses -o wide
  echo
  echo "=== NodeClaims ==="
  wl_kubectl get nodeclaims -o wide
  echo
  echo "=== Nodes ==="
  wl_kubectl get nodes -o wide
} > "${OUT_DIR}/cluster-state.txt" 2>&1

wl_kubectl get crd nodeclaims.karpenter.sh -o yaml \
  | grep -n -C 3 'label domain "k8s.io" is restricted' \
  > "${OUT_DIR}/crd-cel-rule.txt" 2>&1 || true

PROVIDER_HEAD="$(git -C "${REPO_DIR}" rev-parse --short HEAD)"
UPSTREAM_BASE="$(git -C "${REPO_DIR}" merge-base HEAD upstream/main 2>/dev/null | cut -c1-7 || echo unknown)"
PROVIDER_DIFF="$(git -C "${REPO_DIR}" diff "${UPSTREAM_BASE}"..HEAD -- ':!test/issue-test-bed' | wc -l | tr -d ' ')"
KARPENTER_IMAGE="$(wl_kubectl -n karpenter get deployment karpenter -o jsonpath='{.spec.template.spec.containers[0].image}')"
MATCHING_LINE="$(grep -Fm1 "${ERROR_PATTERN}" "${OUT_DIR}/karpenter.log" || true)"

if [[ "${REPRODUCED}" -eq 1 ]]; then
  RESULT="REPRODUCED"
else
  RESULT="NOT REPRODUCED"
fi

cat > "${OUT_DIR}/summary.txt" <<EOF
nodeclaim-crd-k8s-io reproduction, $(date -u +%Y-%m-%dT%H:%M:%SZ)
result:              ${RESULT}
branch:              $(git -C "${REPO_DIR}" branch --show-current)
head commit:         ${PROVIDER_HEAD}
upstream/main base:  ${UPSTREAM_BASE} (non-testbed diff lines: ${PROVIDER_DIFF})
karpenter image:     ${KARPENTER_IMAGE}

failing CRD rule (nodeclaims.karpenter.sh):
$(cat "${OUT_DIR}/crd-cel-rule.txt")

first matching Karpenter error log:
${MATCHING_LINE}

cluster state:
$(cat "${OUT_DIR}/cluster-state.txt")
EOF

echo
echo "==> Summary"
cat "${OUT_DIR}/summary.txt"
echo
echo "evidence: ${OUT_DIR}"

if [[ "${REPRODUCED}" -eq 1 ]]; then
  exit 0
fi
exit 1
