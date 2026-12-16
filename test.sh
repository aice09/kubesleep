#!/bin/sh
# End-to-end check against a real cluster: creates and deletes a scratch namespace.
set -eu
NS=k8s-ns-scale-test-$$
S="$(dirname "$0")/k8s-ns-scale.sh"
F=$(mktemp -u)
trap 'kubectl delete ns "$NS" --wait=false >/dev/null; rm -f "$F"' EXIT

kubectl create ns "$NS" >/dev/null
kubectl -n "$NS" create deployment web --image=registry.k8s.io/pause:3.10 --replicas=2 >/dev/null
kubectl -n "$NS" create deployment idle --image=registry.k8s.io/pause:3.10 --replicas=0 >/dev/null
kubectl -n "$NS" create cronjob on --image=busybox --schedule='0 0 * * *' -- true >/dev/null
kubectl -n "$NS" create cronjob off --image=busybox --schedule='0 0 * * *' -- true >/dev/null
kubectl -n "$NS" patch cronjob off --type=merge -p '{"spec":{"suspend":true}}' >/dev/null
kubectl -n "$NS" create job run --image=registry.k8s.io/pause:3.10 >/dev/null
sleep 3

get() { kubectl -n "$NS" get "$1" -o jsonpath="$2"; }
check() { [ "$2" = "$3" ] || { echo "FAIL $1: got '$2' want '$3'"; exit 1; }; echo "ok   $1"; }

sh "$S" "$NS" --shutdown "$F"
check "web scaled to 0"   "$(get deploy/web '{.spec.replicas}')" 0
check "cronjob suspended" "$(get cronjob/on '{.spec.suspend}')" true
check "job suspended"     "$(get job/run '{.spec.suspend}')" true
if sh "$S" "$NS" --shutdown "$F" 2>/dev/null; then echo "FAIL second shutdown overwrote backup"; exit 1; fi
echo "ok   second shutdown refused"

sh "$S" "$NS" --restore "$F"
check "web back to 2"          "$(get deploy/web '{.spec.replicas}')" 2
check "idle stays 0"           "$(get deploy/idle '{.spec.replicas}')" 0
check "cronjob on resumed"     "$(get cronjob/on '{.spec.suspend}')" false
check "cronjob off stays off"  "$(get cronjob/off '{.spec.suspend}')" true
check "job resumed"            "$(get job/run '{.spec.suspend}')" false
echo PASS
