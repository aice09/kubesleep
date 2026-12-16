#!/usr/bin/env bash
# Helm chart test on a kind cluster: build the image, install the chart, run the
# sleep and wake-up CronJobs once by hand, and check the result. Used by CI.
#   KIND_CLUSTER=kubesleep test/chart.sh
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
NS=kubesleep-chart-$$ APP=kubesleep-chart-app-$$
cleanup() { helm -n "$NS" uninstall ks >/dev/null 2>&1 || true; kubectl delete ns "$NS" "$APP" --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT
fail() { echo "FAIL $1"; kubectl -n "$NS" logs -l app.kubernetes.io/instance=ks --tail=50 || true; exit 1; }

docker build -q -t kubesleep:chart-test "$ROOT" >/dev/null
kind load docker-image kubesleep:chart-test --name "${KIND_CLUSTER:-kubesleep}" >/dev/null

kubectl create ns "$APP" >/dev/null
kubectl -n "$APP" create deployment web --image=registry.k8s.io/pause:3.10 --replicas=2 >/dev/null
kubectl -n "$APP" create cronjob nightly --image=busybox --schedule='0 2 * * *' -- true >/dev/null
kubectl -n "$APP" rollout status deploy/web --timeout=120s >/dev/null

kubectl create ns "$NS" >/dev/null
helm install ks "$ROOT/chart/kubesleep" -n "$NS" --wait \
  --set "namespaces={$APP}" --set image.repository=kubesleep --set image.tag=chart-test --set image.pullPolicy=Never >/dev/null
echo "ok   chart installed"

run_job() { # cronjob suffix
  kubectl -n "$NS" create job "$1-now" --from="cronjob/ks-kubesleep-$1" >/dev/null
  kubectl -n "$NS" wait "job/$1-now" --for=condition=Complete --timeout=300s >/dev/null || fail "$1 job did not complete"
  kubectl -n "$NS" logs "job/$1-now" | tail -3
}

run_job sleep
[[ $(kubectl -n "$APP" get deploy web -o jsonpath='{.spec.replicas}') == 0 ]] || fail "web not at 0 after the sleep job"
[[ $(kubectl -n "$APP" get cronjob nightly -o jsonpath='{.spec.suspend}') == true ]] || fail "cronjob not suspended"
echo "ok   sleep job scaled the namespace to zero"

run_job wake
[[ $(kubectl -n "$APP" get deploy web -o jsonpath='{.status.readyReplicas}') == 2 ]] || fail "web not back to 2 after the wake job"
[[ $(kubectl -n "$APP" get cronjob nightly -o jsonpath='{.spec.suspend}') == false ]] || fail "cronjob not resumed"
echo "ok   wake job restored the namespace"
echo "PASS (chart)"
