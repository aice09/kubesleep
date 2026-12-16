#!/usr/bin/env bash
# Run the full end-to-end test (HPA, KEDA, CNPG included) inside a throwaway k3s.
# The k3s runs as ONE privileged pod in a scratch namespace of your current cluster,
# with its own local storage; CNPG and KEDA are installed inside it, never on the
# real cluster. Needs: kubectl access that may create a privileged pod, and internet
# access from that pod (images and the CNPG/KEDA manifests).
#
#   test/sandbox.sh            run the test, then delete the sandbox
#   test/sandbox.sh --keep     leave the sandbox running afterwards (to try things by hand:
#                              kubectl -n kubesleep-sandbox exec -it k3s -c tools -- bash)
#   test/sandbox.sh --delete   delete a kept sandbox
set -euo pipefail
SB=${SANDBOX_NS:-kubesleep-sandbox}
K3S_IMAGE=${K3S_IMAGE:-rancher/k3s:v1.31.4-k3s1}
TOOLS_IMAGE=${TOOLS_IMAGE:-alpine/k8s:1.31.4}
CNPG_URL=${CNPG_URL:-https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/release-1.25/releases/cnpg-1.25.1.yaml}
KEDA_URL=${KEDA_URL:-https://github.com/kedacore/keda/releases/download/v2.16.1/keda-2.16.1.yaml}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
KEEP=0

case ${1:-} in
  --keep) KEEP=1 ;;
  --delete) kubectl delete namespace "$SB" --wait=false; exit 0 ;;
  "") ;;
  *) echo "usage: $0 [--keep|--delete]" >&2; exit 2 ;;
esac

step() { echo "▸ $*"; }
t() { kubectl -n "$SB" exec k3s -c tools -- "$@"; }
cleanup() { ((KEEP)) || { step "deleting the sandbox"; kubectl -n "$SB" delete pod k3s --wait=false >/dev/null 2>&1 || true; kubectl delete namespace "$SB" --wait=false >/dev/null 2>&1 || true; }; }
trap cleanup EXIT

if ! kubectl -n "$SB" get pod k3s >/dev/null 2>&1; then
  step "creating the sandbox pod in namespace $SB"
  kubectl create namespace "$SB" >/dev/null 2>&1 || true
  kubectl -n "$SB" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: k3s}
spec:
  terminationGracePeriodSeconds: 5
  containers:
  - name: k3s
    image: $K3S_IMAGE
    args: [server, --disable=traefik, --write-kubeconfig=/shared/kubeconfig, --write-kubeconfig-mode=644]
    securityContext: {privileged: true}
    resources:
      requests: {cpu: 500m, memory: 1Gi}
      limits: {memory: 3Gi}
    volumeMounts:
    - {name: data, mountPath: /var/lib/rancher/k3s}
    - {name: shared, mountPath: /shared}
  - name: tools
    image: $TOOLS_IMAGE
    command: [sleep, infinity]
    env: [{name: KUBECONFIG, value: /shared/kubeconfig}]
    resources:
      limits: {memory: 256Mi}
    volumeMounts:
    - {name: shared, mountPath: /shared}
  volumes:
  - {name: data, emptyDir: {}}
  - {name: shared, emptyDir: {}}
EOF
fi
kubectl -n "$SB" wait pod/k3s --for=condition=Ready --timeout=300s >/dev/null

step "waiting for k3s"
for _ in $(seq 60); do t kubectl get nodes 2>/dev/null | grep -q ' Ready' && break; sleep 5; done
t kubectl get nodes 2>/dev/null | grep -q ' Ready' || { echo "k3s did not start"; kubectl -n "$SB" logs k3s -c k3s --tail=30; exit 1; }

if ! t kubectl get deployment -n cnpg-system cnpg-controller-manager >/dev/null 2>&1; then
  step "installing CNPG and KEDA inside the sandbox"
  t kubectl apply --server-side -f "$CNPG_URL" >/dev/null
  t kubectl apply --server-side -f "$KEDA_URL" >/dev/null
fi
t kubectl -n cnpg-system rollout status deployment/cnpg-controller-manager --timeout=300s >/dev/null
t kubectl -n keda rollout status deployment/keda-operator --timeout=300s >/dev/null
t kubectl -n keda rollout status deployment/keda-operator-metrics-apiserver --timeout=300s >/dev/null
t kubectl -n kube-system rollout status deployment/metrics-server --timeout=300s >/dev/null

step "copying kubesleep into the sandbox"
t mkdir -p /work/test
kubectl -n "$SB" cp "$ROOT/kubesleep.sh" k3s:/work/kubesleep.sh -c tools
kubectl -n "$SB" cp "$ROOT/test/e2e.sh" k3s:/work/test/e2e.sh -c tools

step "running the full end-to-end test"
t env TEST_HPA=1 TEST_KEDA=1 TEST_CNPG=1 TEST_ALL=1 bash /work/test/e2e.sh
