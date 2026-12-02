# Helm chart NodeClaim CRD rejects `ClusterAPINodeClass` requirement (`label domain "k8s.io" is restricted`)

## Summary

Installing Karpenter from this repo's Helm chart (`charts/karpenter`) on `upstream/main` (`fd25dcf`) blocks all `NodeClaim` creation when a `NodePool` references a `ClusterAPINodeClass`.

Every scheduling cycle fails with:

```text
creating node claim, NodeClaim.karpenter.sh "default-..." is invalid: spec.requirements[...].key: Invalid value: "string": label domain "k8s.io" is restricted
```

## Root Cause

1. `ClusterAPINodeClass` uses API group `karpenter.cluster.x-k8s.io` (`pkg/apis/v1alpha1/register.go:25`).
2. Karpenter v1.8.2 (`NewNodeClaimTemplate`) injects `karpenter.cluster.x-k8s.io/clusterapinodeclass` into `NodeClaim.Spec.Requirements`.
3. `charts/karpenter/crds/karpenter.sh_nodeclaims.yaml` (lines 134–135, added in PR #110 / `c9b8fb1`) validates `spec.requirements[].key` with:
   ```yaml
   - message: label domain "k8s.io" is restricted
     rule: self.find("^([^/]+)").endsWith("kops.k8s.io") || !self.find("^([^/]+)").endsWith("k8s.io")
   ```
   Because `.endsWith("k8s.io")` omits a leading dot, `"karpenter.cluster.x-k8s.io".endsWith("k8s.io")` evaluates to `true`, rejecting all `*.x-k8s.io` domains.
   The same rule also appears in `charts/karpenter/crds/karpenter.sh_nodepools.yaml` (lines 220–221, 291–292) and `charts/karpenter/crds/karpenter.sh_nodeoverlays.yaml` (lines 100–101).
4. Unit tests and Prow e2e (`test/resources/karpenter-install.yaml`) apply `pkg/apis/crds/`, which do not include these CEL rules, so CI did not catch the regression.

## Verified Against

- Upstream `main` commit: `fd25dcf` (`git diff fd25dcf..HEAD -- ':!test/issue-test-bed'` is empty)
- Introducing commit: `c9b8fb1` (PR #110: Bump Cluster API to v1.12 and Karpenter to v1.8)
- Cluster API: v1.14.3 (CAPD), Kubernetes v1.34.8 workload cluster

## Reproduce

From `test/issue-test-bed`:

```bash
./issues/nodeclaim-crd-k8s-io/replicate.sh
```

What the script does:
1. Ensures the management and workload clusters are up with Karpenter installed from `charts/karpenter` (`make clusters` if not already running).
2. Deploys 1 replica of `scale-up` (`make workloads SCALE_UP_REPLICAS=1`).
3. Waits up to 90s for Karpenter to attempt creating a `NodeClaim` and checks Karpenter's logs for `label domain "k8s.io" is restricted`.
4. Writes evidence to `issues/nodeclaim-crd-k8s-io/runs/<UTC>/` (`summary.txt`, `cluster-state.txt`, `crd-cel-rule.txt`, `karpenter.log`).

Exit codes: `0` reproduced, `1` not reproduced, `2` preconditions/error.
