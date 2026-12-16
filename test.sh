#!/usr/bin/env bash
# End-to-end test against the current kubectl cluster. Creates two scratch
# namespaces (deleted at the end) and uses only temporary directories.
#   ./test.sh                 basic test (~1 minute)
#   TEST_CNPG=1 ./test.sh     also hibernates and wakes a 1-instance CNPG cluster
#                             (needs the CNPG operator and a default-capable StorageClass:
#                              TEST_STORAGE_CLASS=<name>)
set -euo pipefail
KS="$(cd "$(dirname "$0")" && pwd)/kubesleep.sh"
A=kubesleep-test-a-$$ B=kubesleep-test-b-$$ T=test-activity
TMP=$(mktemp -d)
export KUBESLEEP_DIR=$TMP/state1
cleanup() { kubectl delete ns "$A" "$B" --wait=false >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

pass=0
ok()   { echo "ok   $1"; pass=$((pass + 1)); }
fail() { echo "FAIL $1"; exit 1; }
check() { [[ $2 == "$3" ]] && ok "$1" || fail "$1: got '$2' want '$3'"; }
get() { kubectl -n "$1" get "$2" -o jsonpath="$3"; }

# --- help and usage ---
out=$("$KS" --help)
for v in --backup --shutdown --restore --status --list --tar --push --pull --import --activity --context --cluster --dry-run --wait; do
  grep -q -- "$v" <<<"$out" || fail "--help misses $v"
done
ok "--help lists every command and option"
set +e; "$KS" app1 --bogus >/dev/null 2>&1; rc=$?; set -e
check "unknown option exits 2" "$rc" 2

# --- fixtures ---
kubectl create ns "$A" >/dev/null; kubectl create ns "$B" >/dev/null
kubectl -n "$A" create deployment web --image=registry.k8s.io/pause:3.10 --replicas=2 >/dev/null
kubectl -n "$A" create deployment idle --image=registry.k8s.io/pause:3.10 --replicas=0 >/dev/null
kubectl -n "$A" apply -f - >/dev/null <<'EOF'
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: db}
spec:
  replicas: 1
  serviceName: db
  selector: {matchLabels: {app: db}}
  template:
    metadata: {labels: {app: db}}
    spec: {containers: [{name: c, image: registry.k8s.io/pause:3.10}]}
EOF
kubectl -n "$A" create cronjob on --image=busybox --schedule='0 0 * * *' -- true >/dev/null
kubectl -n "$A" create cronjob off --image=busybox --schedule='0 0 * * *' -- true >/dev/null
kubectl -n "$A" patch cronjob off --type=merge -p '{"spec":{"suspend":true}}' >/dev/null
kubectl -n "$A" create job run --image=registry.k8s.io/pause:3.10 >/dev/null
kubectl -n "$B" create deployment api --image=registry.k8s.io/pause:3.10 --replicas=1 >/dev/null
if [[ ${TEST_CNPG:-0} == 1 ]]; then
  kubectl -n "$A" apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: pg}
spec:
  instances: 1
  storage: {size: 1Gi${TEST_STORAGE_CLASS:+, storageClass: $TEST_STORAGE_CLASS}}
EOF
  kubectl -n "$A" wait clusters.postgresql.cnpg.io/pg --for=condition=Ready --timeout=300s >/dev/null
fi
kubectl -n "$A" rollout status deploy/web --timeout=120s >/dev/null
kubectl -n "$A" rollout status sts/db --timeout=120s >/dev/null

# --- dry run changes nothing ---
"$KS" "$A" --shutdown --activity "$T" --dry-run >/dev/null 2>&1
check "dry-run keeps web at 2" "$(get "$A" deploy/web '{.spec.replicas}')" 2
[[ ! -e $KUBESLEEP_DIR/activities/$T ]] && ok "dry-run writes no files" || fail "dry-run wrote files"

# --- shutdown two namespaces into one activity ---
set +e; "$KS" "$A" --shutdown --activity "$T" </dev/null >/dev/null 2>&1; rc=$?; set -e
[[ $rc != 0 ]] && ok "shutdown without a terminal needs --yes" || fail "shutdown ran without confirmation"
"$KS" "$A" "$B" --shutdown --activity "$T" --yes --wait 2>/dev/null
check "web scaled to 0"           "$(get "$A" deploy/web '{.spec.replicas}')" 0
check "statefulset scaled to 0"   "$(get "$A" sts/db '{.spec.replicas}')" 0
check "cronjob suspended"         "$(get "$A" cronjob/on '{.spec.suspend}')" true
check "running job suspended"     "$(get "$A" job/run '{.spec.suspend}')" true
check "second namespace scaled"   "$(get "$B" deploy/api '{.spec.replicas}')" 0
n=$(kubectl -n "$A" get pods --field-selector=status.phase=Running -o name | wc -l)
check "--wait left no running pods" "$n" 0
if [[ ${TEST_CNPG:-0} == 1 ]]; then
  check "CNPG hibernated" "$(get "$A" clusters.postgresql.cnpg.io/pg '{.metadata.annotations.cnpg\.io/hibernation}')" on
fi
"$KS" "$A" --shutdown --activity "$T" --yes >/dev/null 2>&1 || fail "second shutdown failed"
grep -q "^Deployment web 2$" "$KUBESLEEP_DIR/activities/$T/"*"/$A.backup" && ok "second shutdown reuses the backup (real counts kept)" || fail "second shutdown overwrote the backup"

# --- another context name for the same cluster (extra context file, no credentials copied) ---
cur=$(kubectl config current-context)
cat >"$TMP/extra-context" <<EOF
apiVersion: v1
kind: Config
contexts:
- name: renamed
  context:
    cluster: $(kubectl config view -o jsonpath="{.contexts[?(@.name=='$cur')].context.cluster}")
    user: $(kubectl config view -o jsonpath="{.contexts[?(@.name=='$cur')].context.user}")
EOF
c=$(ls "$KUBESLEEP_DIR/activities/$T")
out=$(KUBECONFIG=${KUBECONFIG:-$HOME/.kube/config}:$TMP/extra-context "$KS" --status --activity "$T" --context renamed --cluster "$c")
grep -q " ASLEEP$" <<<"$out" && ok "--context/--cluster reach the same cluster folder" || fail "--context/--cluster"
KUBECONFIG=${KUBECONFIG:-$HOME/.kube/config}:$TMP/extra-context "$KS" "$B" --backup --activity "$T" --context renamed >/dev/null 2>&1
[[ -f $KUBESLEEP_DIR/activities/$T/renamed/$B.backup ]] && ok "a new context name gets its own cluster folder" || fail "cluster folder from context name"
out=$("$KS" --status --activity "$T" --kubeconfig "${KUBECONFIG:-$HOME/.kube/config}" --cluster "$c")
grep -q " ASLEEP$" <<<"$out" && ok "--kubeconfig" || fail "--kubeconfig"

# --- infrastructure namespaces are refused ---
kubectl -n "$B" create deployment dns --image=registry.k8s.io/coredns/coredns:v1.11.1 --replicas=0 >/dev/null
set +e; "$KS" "$B" --backup --activity infra-check >/dev/null 2>&1; rc=$?; set -e
[[ $rc != 0 ]] && ok "infrastructure namespace refused without --force" || fail "infra guard"
"$KS" "$B" --backup --activity infra-check --force >/dev/null 2>&1 && ok "infrastructure namespace allowed with --force" || fail "infra --force"
kubectl -n "$B" delete deployment dns >/dev/null
out=$("$KS" --status --activity "$T"); grep -q " ASLEEP$" <<<"$out" && ok "--status shows ASLEEP" || fail "--status"
out=$("$KS" --list); grep "$T" <<<"$out" | grep -q "$A $B" && ok "--list shows both namespaces in the activity" || fail "--list"

# --- archive, push, pull, import ---
"$KS" --tar --activity "$T" >/dev/null
[[ -f $KUBESLEEP_DIR/archives/$T.tar.gz ]] && ok "--tar made the archive" || fail "--tar"
git init -q --bare "$TMP/state-repo.git"
"$KS" --push --activity "$T" --repo "file://$TMP/state-repo.git" >/dev/null
KUBESLEEP_DIR=$TMP/state2 "$KS" --pull --activity "$T" --repo "file://$TMP/state-repo.git" >/dev/null
cmp -s "$TMP/state1/activities/$T/"*"/$A.backup" "$TMP/state2/activities/$T/"*"/$A.backup" && ok "--push then --pull on another dir gives the same backup" || fail "push/pull"
KUBESLEEP_DIR=$TMP/state3 "$KS" --import "$KUBESLEEP_DIR/archives/$T.tar.gz" >/dev/null && ok "--import" || fail "--import"
set +e; KUBESLEEP_DIR=$TMP/state3 "$KS" --import "$KUBESLEEP_DIR/archives/$T.tar.gz" >/dev/null 2>&1; rc=$?; set -e
[[ $rc != 0 ]] && ok "--import refuses to overwrite" || fail "--import overwrote"
mkdir -p "$TMP/evil/x"; echo hi >"$TMP/evil/x/a"
# GNU tar strips ../ when creating, so rename the member on the way in
tar -C "$TMP/evil" -czf "$TMP/evil.tar.gz" --transform 's,^x/a$,x/../../escaped,' x x/a
tar -tzf "$TMP/evil.tar.gz" | grep -q '\.\./' || fail "test setup: evil archive has no ../ path"
set +e; KUBESLEEP_DIR=$TMP/state4 "$KS" --import "$TMP/evil.tar.gz" >/dev/null 2>&1; rc=$?; set -e
[[ $rc != 0 ]] && ok "--import rejects paths outside the activity" || fail "--import accepted a bad path"

# --- wrong cluster is refused ---
sed -i 's|^cluster_id=.*|cluster_id=00000000-other-cluster|' "$TMP/state2/activities/$T/$c/meta.txt"
set +e; KUBESLEEP_DIR=$TMP/state2 "$KS" --restore --activity "$T" --cluster "$c" --yes >/dev/null 2>&1; rc=$?; set -e
[[ $rc != 0 ]] && ok "restore refused on a different cluster ID" || fail "restore ran on the wrong cluster"

# --- restore everything from the pulled copy (no namespace, no activity: newest) ---
KUBESLEEP_DIR=$TMP/state3 "$KS" "$A" "$B" --restore --activity "$T" --cluster "$c" --yes --wait
check "web back to 2"           "$(get "$A" deploy/web '{.spec.replicas}')" 2
check "idle stays 0"            "$(get "$A" deploy/idle '{.spec.replicas}')" 0
check "statefulset back to 1"   "$(get "$A" sts/db '{.status.readyReplicas}')" 1
check "cronjob resumed"         "$(get "$A" cronjob/on '{.spec.suspend}')" false
check "suspended cronjob stays" "$(get "$A" cronjob/off '{.spec.suspend}')" true
check "job resumed"             "$(get "$A" job/run '{.spec.suspend}')" false
check "second namespace back"   "$(get "$B" deploy/api '{.spec.replicas}')" 1
if [[ ${TEST_CNPG:-0} == 1 ]]; then
  check "CNPG woken up" "$(get "$A" clusters.postgresql.cnpg.io/pg '{.metadata.annotations.cnpg\.io/hibernation}')" ""
  check "CNPG ready"    "$(get "$A" clusters.postgresql.cnpg.io/pg '{.status.readyInstances}')" 1
fi
out=$(KUBESLEEP_DIR=$TMP/state3 "$KS" --status --activity "$T" --cluster "$c"); grep -qvE " OK$|^(NAMESPACE|Cluster:|Folder:)" <<<"$out" && fail "--status not all OK after restore" || ok "--status all OK after restore"

echo "PASS ($pass checks)"
