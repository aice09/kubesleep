#!/usr/bin/env bash
# End-to-end test against the current kubectl cluster. Creates two scratch
# namespaces (deleted at the end) and uses only temporary directories.
#   test/e2e.sh                     basic test (~1 minute)
# Optional parts (test/sandbox.sh turns them all on inside a throwaway k3s):
#   TEST_HPA=1    a Deployment with a HorizontalPodAutoscaler (needs metrics-server)
#   TEST_KEDA=1   a KEDA ScaledObject and ScaledJob (needs KEDA)
#   TEST_CNPG=1   a CNPG Cluster with data, a Pooler and a ScheduledBackup
#                 (needs the CNPG operator; TEST_STORAGE_CLASS=<name> if no default)
#   TEST_ALL=1    --all / --exclude in dry-run mode (reads every namespace)
set -euo pipefail
KS=${KS:-"$(cd "$(dirname "$0")/.." && pwd)/kubesleep.sh"}
A=kubesleep-test-a-$$ B=kubesleep-test-b-$$ C=kubesleep-test-c-$$ T=test-activity
TMP=$(mktemp -d)
export KUBESLEEP_DIR=$TMP/state1
cleanup() { kubectl delete ns "$A" "$B" "$C" --ignore-not-found --wait=false >/dev/null 2>&1 || true; rm -rf "$TMP"; }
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
if [[ ${TEST_HPA:-0} == 1 ]]; then
  kubectl -n "$A" create deployment hpa-app --image=registry.k8s.io/pause:3.10 --replicas=2 >/dev/null
  kubectl -n "$A" set resources deployment hpa-app --requests=cpu=10m >/dev/null
  kubectl -n "$A" autoscale deployment hpa-app --min=2 --max=4 --cpu-percent=80 >/dev/null
fi
if [[ ${TEST_KEDA:-0} == 1 ]]; then
  kubectl -n "$A" create deployment keda-app --image=registry.k8s.io/pause:3.10 --replicas=1 >/dev/null
  kubectl -n "$A" apply -f - >/dev/null <<'EOF'
apiVersion: keda.sh/v1alpha1
kind: ScaledObject
metadata: {name: keda-app}
spec:
  scaleTargetRef: {name: keda-app}
  minReplicaCount: 1
  maxReplicaCount: 3
  triggers:
  - type: cron
    metadata: {timezone: UTC, start: "0 3 * * *", end: "0 4 * * *", desiredReplicas: "3"}
---
apiVersion: keda.sh/v1alpha1
kind: ScaledJob
metadata: {name: keda-job}
spec:
  jobTargetRef:
    template:
      spec:
        restartPolicy: Never
        containers: [{name: c, image: busybox, command: ["true"]}]
  triggers:
  - type: cron
    metadata: {timezone: UTC, start: "0 3 * * *", end: "0 4 * * *", desiredReplicas: "1"}
EOF
  kubectl -n "$A" wait scaledobject/keda-app --for=condition=Ready --timeout=120s >/dev/null
fi
if [[ ${TEST_CNPG:-0} == 1 ]]; then
  kubectl -n "$A" apply -f - >/dev/null <<'EOF'
apiVersion: postgresql.cnpg.io/v1
kind: Pooler
metadata: {name: pg-pool}
spec:
  cluster: {name: pg}
  instances: 1
  type: rw
  pgbouncer: {poolMode: session}
---
apiVersion: postgresql.cnpg.io/v1
kind: ScheduledBackup
metadata: {name: pg-daily}
spec:
  schedule: "0 0 3 * * *"
  cluster: {name: pg}
EOF
  kubectl -n "$A" exec pg-1 -c postgres -- psql -qtAc "create table t(x int); insert into t values (42)" >/dev/null
  # the operator creates the Pooler's Deployment a moment later
  for _ in $(seq 60); do kubectl -n "$A" get deploy/pg-pool >/dev/null 2>&1 && break; sleep 2; done
  if ! kubectl -n "$A" get deploy/pg-pool >/dev/null 2>&1; then
    kubectl -n "$A" get pooler pg-pool -o yaml | sed -n '/^status:/,$p'
    kubectl -n "$A" get events --sort-by=.lastTimestamp | tail -15
    kubectl -n cnpg-system logs deploy/cnpg-controller-manager --tail=400 | grep -iE 'pooler|pg-pool|error' | tail -20
  fi
  kubectl -n "$A" rollout status deploy/pg-pool --timeout=180s >/dev/null
fi
kubectl -n "$A" rollout status deploy/web --timeout=120s >/dev/null
kubectl -n "$A" rollout status sts/db --timeout=120s >/dev/null

if [[ ${TEST_ALL:-0} == 1 ]]; then
  # a namespace that is already asleep must be skipped, not stop the whole --all run
  kubectl create ns "$C" >/dev/null
  kubectl -n "$C" create deployment z --image=registry.k8s.io/pause:3.10 --replicas=0 >/dev/null
  out=$("$KS" --all --exclude "$B" --shutdown --activity all-check --dry-run 2>&1) || fail "--all dry-run failed: $out"
  grep -q "$C: already asleep, skipped" <<<"$out" && ok "--all skips an asleep namespace" || fail "--all asleep skip: $out"
  grep -q "▸ $A" <<<"$out" && ! grep -q "▸ $B" <<<"$out" && ok "--all picks namespaces, --exclude leaves one out" || fail "--all/--exclude: $out"
  grep -q "kube-system" <<<"$out" && fail "--all touched kube-system" || ok "--all skips system namespaces"
fi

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
if [[ ${TEST_HPA:-0} == 1 || ${TEST_KEDA:-0} == 1 ]]; then sleep 40; fi  # give autoscalers time to (not) act
if [[ ${TEST_HPA:-0} == 1 ]]; then
  check "HPA did not scale back up" "$(get "$A" deploy/hpa-app '{.spec.replicas}')" 0
fi
if [[ ${TEST_KEDA:-0} == 1 ]]; then
  check "KEDA ScaledObject paused at 0" "$(get "$A" scaledobject/keda-app '{.metadata.annotations.autoscaling\.keda\.sh/paused-replicas}')" 0
  check "KEDA did not scale back up" "$(get "$A" deploy/keda-app '{.spec.replicas}')" 0
  check "KEDA ScaledJob paused" "$(get "$A" scaledjob/keda-job '{.metadata.annotations.autoscaling\.keda\.sh/paused}')" true
fi
if [[ ${TEST_CNPG:-0} == 1 ]]; then
  check "CNPG Pooler at 0" "$(get "$A" pooler/pg-pool '{.spec.instances}')" 0
  grep -q '^Deployment pg-pool ' "$KUBESLEEP_DIR/activities/$T/"*"/$A.backup" && fail "the Pooler's Deployment is in the backup" || ok "the Pooler's own Deployment is left to the Pooler"
  check "CNPG ScheduledBackup suspended" "$(get "$A" scheduledbackup/pg-daily '{.spec.suspend}')" true
  check "CNPG pods gone" "$(kubectl -n "$A" get pods -l cnpg.io/cluster=pg -o name | grep -c pg-1 || true)" 0
fi
"$KS" "$A" --shutdown --activity "$T" --yes >/dev/null 2>&1 || fail "second shutdown failed"
grep -q "^Deployment web 2$" "$KUBESLEEP_DIR/activities/$T/"*"/$A.backup" && ok "second shutdown reuses the backup (real counts kept)" || fail "second shutdown overwrote the backup"
if out=$("$KS" "$A" --shutdown --activity "$T-again" --yes 2>&1); then fail "shutdown of an asleep namespace into a new activity was accepted"
elif grep -q "already asleep" <<<"$out" && [[ ! -d $KUBESLEEP_DIR/activities/$T-again/ ]]; then ok "new activity refuses to back up an asleep namespace"
else fail "asleep refusal: $out"; fi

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
# --repo-branch / --repo-path / --set-repo
"$KS" --push --activity "$T" --repo "file://$TMP/state-repo.git" --repo-branch backups --repo-path k8s/prod >/dev/null
git --git-dir "$TMP/state-repo.git" ls-tree -r --name-only backups | grep -qx "k8s/prod/$T.tar.gz" && ok "--repo-branch and --repo-path put the archive where asked" || fail "--repo-branch/--repo-path"
KUBESLEEP_DIR=$TMP/state5 "$KS" --set-repo "file://$TMP/state-repo.git" --repo-branch backups --repo-path k8s/prod >/dev/null
KUBESLEEP_DIR=$TMP/state5 "$KS" --pull --activity "$T" >/dev/null && ok "--set-repo is used by --pull" || fail "--set-repo"

# --add-cluster / --clusters / --check / --remove-cluster
KCFILE=${KUBECONFIG:-$HOME/.kube/config}; KCFILE=${KCFILE%%:*}
"$KS" --add-cluster e2e --kubeconfig "$KCFILE" --context "$(kubectl config current-context)" >/dev/null && ok "--add-cluster saves and checks a cluster" || fail "--add-cluster"
"$KS" --clusters | grep -q "^e2e " && ok "--clusters lists it" || fail "--clusters"
"$KS" --check --cluster e2e | grep -q "ready to use" && ok "--check --cluster" || fail "--check"
"$KS" "$B" --backup --activity via-name --cluster e2e >/dev/null && [[ -f $KUBESLEEP_DIR/activities/via-name/e2e/$B.backup ]] && ok "--cluster NAME uses the saved cluster" || fail "--cluster NAME"
set +e; "$KS" --add-cluster e2e --kubeconfig "$KCFILE" >/dev/null 2>&1; rc=$?; set -e
[[ $rc != 0 ]] && ok "--add-cluster refuses to replace without --force" || fail "--add-cluster replaced"
"$KS" --remove-cluster e2e >/dev/null && ! "$KS" --clusters | grep -q "^e2e " && ok "--remove-cluster" || fail "--remove-cluster"
cat >"$TMP/far.yaml" <<'EOF'
apiVersion: v1
kind: Config
clusters: [{name: far, cluster: {server: "https://192.0.2.1:6443", insecure-skip-tls-verify: true}}]
users: [{name: nobody, user: {}}]
contexts: [{name: far, context: {cluster: far, user: nobody}}]
current-context: far
EOF
out=$("$KS" --check --kubeconfig "$TMP/far.yaml" 2>&1 || true)
grep -q "cannot open TCP 192.0.2.1:6443" <<<"$out" && ok "--check explains an unreachable API server" || fail "--check unreachable: $out"
d=$(date +%Y%m%d)
"$KS" "$B" --backup --activity "pat-%Y%m%d" >/dev/null && [[ -d $KUBESLEEP_DIR/activities/pat-$d ]] && ok "--activity date patterns" || fail "--activity pattern"

KUBESLEEP_DIR=$TMP/state3 "$KS" --import "$TMP/state1/archives/$T.tar.gz" >/dev/null && ok "--import" || fail "--import"
set +e; KUBESLEEP_DIR=$TMP/state3 "$KS" --import "$TMP/state1/archives/$T.tar.gz" >/dev/null 2>&1; rc=$?; set -e
[[ $rc != 0 ]] && ok "--import refuses to overwrite" || fail "--import overwrote"
mkdir -p "$TMP/evil/x"; echo hi >"$TMP/evil/x/a"
# GNU tar strips ../ when creating, so rename the member on the way in
tar -C "$TMP/evil" -czf "$TMP/evil.tar.gz" --transform 's,^x/a$,x/../../escaped,' x x/a
tar -tzf "$TMP/evil.tar.gz" | grep -q '\.\./' || fail "test setup: evil archive has no ../ path"
set +e; KUBESLEEP_DIR=$TMP/state4 "$KS" --import "$TMP/evil.tar.gz" >/dev/null 2>&1; rc=$?; set -e
[[ $rc != 0 && ! -e $TMP/escaped && ! -e $TMP/state4/escaped ]] && ok "--import rejects paths outside the activity" || fail "--import accepted a bad path"
# a link listed first in a big archive: the check once missed it (grep -q + pipefail = SIGPIPE)
mkdir -p "$TMP/linky/act"; ln -s /etc/hostname "$TMP/linky/act/a-link"
for i in $(seq 1 3000); do : >"$TMP/linky/act/f$i"; done
tar -C "$TMP/linky" -czf "$TMP/linky.tar.gz" act/a-link act
if out=$(KUBESLEEP_DIR=$TMP/state6 "$KS" --import "$TMP/linky.tar.gz" 2>&1); then fail "--import unpacked a big archive with a link"
else grep -q "links or special files" <<<"$out" && [[ ! -e $TMP/state6/activities/act ]] && ok "--import rejects links in big archives" || fail "--import link check: $out"; fi
# names in a backup become kubectl arguments: a name like --server=... must be refused
mkdir -p "$TMP/state5/activities"; cp -r "$TMP/state1/activities/$T" "$TMP/state5/activities/"
echo "Deployment --server=https://192.0.2.1 1" >>"$TMP/state5/activities/$T/$c/$A.backup"
if out=$(KUBESLEEP_DIR=$TMP/state5 "$KS" "$A" --restore --activity "$T" --cluster "$c" --dry-run 2>&1); then fail "restore accepted a backup with a flag as a name"
else grep -q "bad line" <<<"$out" && ok "restore refuses bad names in a backup" || fail "bad-name check: $out"; fi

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
  check "CNPG data kept" "$(kubectl -n "$A" exec pg-1 -c postgres -- psql -qtAc 'select x from t')" 42
  check "CNPG Pooler back to 1" "$(get "$A" pooler/pg-pool '{.spec.instances}')" 1
  check "CNPG ScheduledBackup active" "$(get "$A" scheduledbackup/pg-daily '{.spec.suspend}')" false
fi
if [[ ${TEST_HPA:-0} == 1 ]]; then
  check "HPA app back to 2" "$(get "$A" deploy/hpa-app '{.spec.replicas}')" 2
fi
if [[ ${TEST_KEDA:-0} == 1 ]]; then
  check "KEDA ScaledObject unpaused" "$(get "$A" scaledobject/keda-app '{.metadata.annotations.autoscaling\.keda\.sh/paused-replicas}')" ""
  check "KEDA ScaledJob unpaused" "$(get "$A" scaledjob/keda-job '{.metadata.annotations.autoscaling\.keda\.sh/paused}')" ""
  check "KEDA app back to 1" "$(get "$A" deploy/keda-app '{.spec.replicas}')" 1
fi
out=$(KUBESLEEP_DIR=$TMP/state3 "$KS" --status --activity "$T" --cluster "$c"); grep -q "all .* objects as saved" <<<"$out" && ok "--status all OK after restore" || fail "--status not all OK after restore: $out"

echo "PASS ($pass checks)"
