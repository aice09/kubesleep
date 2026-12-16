#!/usr/bin/env bash
# kubesleep: back up, shut down (scale to zero) and restore Kubernetes namespaces,
# on one or more clusters. Needs bash 4.2+, kubectl, tar; git only for --push/--pull.
set -euo pipefail

VERSION=0.4.0
SYSTEM_NS=" kube-system kube-public kube-node-lease "

usage() {
  cat <<'EOF'
kubesleep - put Kubernetes namespaces to sleep (scale to zero) and wake them up exactly as they were.

Usage:
  kubesleep [NAMESPACE...] COMMAND [OPTIONS]

Cluster commands (use the current kubectl context, or --context):
  --backup              Save the state of NAMESPACE(s). Changes nothing in the cluster.
  --shutdown            Save the state, show the plan, ask, then put everything to sleep.
                        Safe to re-run: an existing backup is reused, never overwritten.
  --restore             Put back the saved state, namespaces in the order given. Without
                        NAMESPACE: every namespace in the activity, alphabetically.
  --status              Compare the live state with the saved state.

  What sleeps, in this order (restore goes the other way round):
    CronJobs, CNPG ScheduledBackups  -> suspended
    KEDA ScaledObjects, ScaledJobs   -> paused
    running Jobs                     -> suspended
    Deployments, StatefulSets        -> 0 replicas
    CNPG Poolers                     -> 0 instances
    CNPG Clusters (PostgreSQL)       -> hibernated (data kept)

Archive commands (no cluster access):
  --list                List activities, clusters, namespaces and archives.
  --tar                 Pack the activity folder into archives/<activity>.tar.gz.
  --push                --tar, then commit and push the archive to the state repo.
  --pull                Download archives/<activity>.tar.gz from the state repo and unpack it.
  --import FILE         Unpack an archive you copied another way (scp, USB, other repo).

Options:
  --activity NAME       Activity (maintenance session) name. Default for --backup and
                        --shutdown: YYYYMMDD-maintenance. Default for --restore/--status:
                        the newest activity of this cluster that has the namespace.
  --all                 With --backup/--shutdown: every namespace that has something to
                        put to sleep, except system and infrastructure namespaces.
  --exclude NS[,NS]     With --all: leave these namespaces out.
  --context CTX         kubectl context to use (default: current context).
  --kubeconfig FILE     kubeconfig to use (default: kubectl's own default).
  --cluster NAME        Folder name for this cluster (default: the context name).
                        Set it when two clusters share a context name, e.g. kubespray's
                        kubernetes-admin@cluster.local.
  --dir DIR             Base directory (default: $KUBESLEEP_DIR, else /var/lib/kubesleep
                        if writable, else ~/.local/state/kubesleep).
  --repo URL            Git repo for archives (default: $KUBESLEEP_REPO).
  --wait                Wait until pods are gone (shutdown) or ready (restore).
  --timeout SECONDS     Per-wait timeout (default: 300).
  --dry-run             Show the plan; write and change nothing.
  --yes                 Do not ask for confirmation (for scripts).
  --force               Allow: system or infrastructure namespaces (CSI, CNPG operator,
                        Argo CD, ingress, CNI...), overwriting a --backup or --import,
                        using a folder saved from a different cluster (rebuilt cluster).
  --no-color            No colours (also: NO_COLOR=1, or when output is not a terminal).
  --completion          Print a bash completion script:
                          source <(kubesleep --completion)
  -h, --help            Show this help.
  --version             Show the version.

Examples:
  kubesleep app1 app2 --shutdown --activity 2026-12-20-maint --wait
  kubesleep --all --exclude monitoring --shutdown --dry-run
  kubesleep --push --activity 2026-12-20-maint --repo git@github.com:me/k8s-state.git
  kubesleep --restore --activity 2026-12-20-maint --wait
  kubesleep sample --restore
  kubesleep app1 --shutdown --context prod --cluster prod-n1

Exit codes: 0 ok, 1 error, 2 usage error.
More examples with output: EXAMPLES.md
EOF
}

# ---------- output ----------

C_RED= C_GRN= C_YEL= C_BLU= C_DIM= C_B= C_0=
setup_colors() {
  if [[ -t 1 && -z ${NO_COLOR:-} && $NOCOLOR == 0 ]]; then
    C_RED=$'\e[31m' C_GRN=$'\e[32m' C_YEL=$'\e[33m' C_BLU=$'\e[34m' C_DIM=$'\e[2m' C_B=$'\e[1m' C_0=$'\e[0m'
  fi
}
die() { echo "${C_RED}✖ kubesleep: $*${C_0}" >&2; exit 1; }
usage_err() { echo "kubesleep: $*" >&2; echo "Try 'kubesleep --help'." >&2; exit 2; }
warn() { echo "${C_YEL}⚠ $*${C_0}" >&2; }
info() { echo "${C_DIM}$*${C_0}"; }
head1() { echo; echo "${C_B}${C_BLU}▸ $*${C_0}"; }
okline() { echo "  ${C_GRN}✔${C_0} $*"; }
failline() { echo "  ${C_RED}✖${C_0} $*" >&2; }
need() { [[ $# -ge 2 && $2 != --* ]] || usage_err "$1 needs a value"; }

completion() {
  cat <<'EOF'
_kubesleep() {
  local cur=${COMP_WORDS[COMP_CWORD]} prev=${COMP_WORDS[COMP_CWORD-1]}
  case $prev in
    --context) COMPREPLY=($(compgen -W "$(kubectl config get-contexts -o name 2>/dev/null)" -- "$cur")); return ;;
    --kubeconfig|--import|--dir) COMPREPLY=($(compgen -f -- "$cur")); return ;;
    --activity) COMPREPLY=($(compgen -W "$(kubesleep --list 2>/dev/null | awk 'NR>2 && NF>1 && $1 != "ACTIVITY" {print $1}')" -- "$cur")); return ;;
    --timeout|--cluster|--repo|--exclude) return ;;
  esac
  if [[ $cur == -* ]]; then
    COMPREPLY=($(compgen -W "--backup --shutdown --restore --status --list --tar --push --pull --import --activity --all --exclude --context --kubeconfig --cluster --dir --repo --wait --timeout --dry-run --yes --force --no-color --completion --help --version" -- "$cur"))
  else
    COMPREPLY=($(compgen -W "$(kubectl get namespaces -o name 2>/dev/null | cut -d/ -f2)" -- "$cur"))
  fi
}
complete -F _kubesleep kubesleep kubesleep.sh
EOF
}

# ---------- arguments ----------

CMD= ACTIVITY= CONTEXT= KCFG= CLUSTER= IMPORT_FILE= EXCLUDE=
DIR=${KUBESLEEP_DIR:-} REPO=${KUBESLEEP_REPO:-}
WAIT=0 TIMEOUT=300 DRY=0 FORCE=0 YES=0 ALL=0 NOCOLOR=0
NAMESPACES=()

set_cmd() { [[ -z $CMD ]] || usage_err "one command at a time (--$CMD and --$1)"; CMD=$1; }

while (($#)); do
  case $1 in
    --backup|--shutdown|--restore|--status|--list|--tar|--push|--pull) set_cmd "${1#--}" ;;
    --import) need "$@"; set_cmd import; IMPORT_FILE=$2; shift ;;
    --activity) need "$@"; ACTIVITY=$2; shift ;;
    --context) need "$@"; CONTEXT=$2; shift ;;
    --kubeconfig) need "$@"; KCFG=$2; shift ;;
    --cluster) need "$@"; CLUSTER=$2; shift ;;
    --dir) need "$@"; DIR=$2; shift ;;
    --repo) need "$@"; REPO=$2; shift ;;
    --timeout) need "$@"; TIMEOUT=$2; shift ;;
    --exclude) need "$@"; EXCLUDE=$2; shift ;;
    --all) ALL=1 ;;
    --wait) WAIT=1 ;;
    --dry-run) DRY=1 ;;
    --yes|-y) YES=1 ;;
    --force) FORCE=1 ;;
    --no-color) NOCOLOR=1 ;;
    --completion) completion; exit 0 ;;
    -h|--help) usage; exit 0 ;;
    --version) echo "kubesleep $VERSION"; exit 0 ;;
    -*) usage_err "unknown option: $1" ;;
    *) NAMESPACES+=("$1") ;;
  esac
  shift
done
setup_colors

[[ -n $CMD ]] || { usage; exit 2; }
[[ $TIMEOUT =~ ^[0-9]+$ ]] || usage_err "--timeout must be a number of seconds"
# names become directory names: keep them to a safe character set
safe_name() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._@-]*$ ]]; }
[[ -z $ACTIVITY ]] || safe_name "$ACTIVITY" || usage_err "bad --activity name: $ACTIVITY (letters, digits, . _ @ -)"
[[ -z $CLUSTER ]] || safe_name "$CLUSTER" || usage_err "bad --cluster name: $CLUSTER (letters, digits, . _ @ -)"
for ns in ${NAMESPACES[@]+"${NAMESPACES[@]}"}; do
  [[ $ns =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || usage_err "bad namespace name: $ns"
done
if ((ALL)); then
  [[ $CMD == backup || $CMD == shutdown ]] || usage_err "--all works with --backup and --shutdown"
  ((${#NAMESPACES[@]} == 0)) || usage_err "give either NAMESPACE names or --all, not both"
fi
[[ -z $EXCLUDE ]] || ((ALL)) || usage_err "--exclude works with --all"

if [[ -z $DIR ]]; then
  if [[ -w /var/lib/kubesleep ]]; then DIR=/var/lib/kubesleep; else DIR=${XDG_STATE_HOME:-$HOME/.local/state}/kubesleep; fi
fi
ACT_ROOT=$DIR/activities ARCH=$DIR/archives

kc() { kubectl ${CONTEXT:+--context "$CONTEXT"} ${KCFG:+--kubeconfig "$KCFG"} "$@"; }

confirm() {
  ((DRY || YES)) && return 0
  [[ -t 0 ]] || die "no terminal to confirm on; pass --yes"
  local a; read -r -p "${C_B}$1 [y/N]${C_0} " a
  [[ $a == [yY] || $a == [yY][eE][sS] ]] || die "aborted, nothing changed"
}

# ---------- what kubesleep handles ----------
# Each kind: API resource, the field that holds its state, the value when the field
# is unset, and the value that means "asleep".
declare -A RES=(
  [Deployment]=deployments.apps [StatefulSet]=statefulsets.apps
  [CronJob]=cronjobs.batch [Job]=jobs.batch
  [CNPGCluster]=clusters.postgresql.cnpg.io [CNPGPooler]=poolers.postgresql.cnpg.io
  [CNPGScheduledBackup]=scheduledbackups.postgresql.cnpg.io
  [ScaledObject]=scaledobjects.keda.sh [ScaledJob]=scaledjobs.keda.sh
)
declare -A FIELD=(
  [Deployment]='{.spec.replicas}' [StatefulSet]='{.spec.replicas}'
  [CronJob]='{.spec.suspend}' [Job]='{.spec.suspend}'
  [CNPGCluster]='{.metadata.annotations.cnpg\.io/hibernation}'
  [CNPGPooler]='{.spec.instances}' [CNPGScheduledBackup]='{.spec.suspend}'
  [ScaledObject]='{.metadata.annotations.autoscaling\.keda\.sh/paused-replicas}'
  [ScaledJob]='{.metadata.annotations.autoscaling\.keda\.sh/paused}'
)
declare -A UNSET=(
  [Deployment]=1 [StatefulSet]=1 [CronJob]=false [Job]=false [CNPGCluster]=off
  [CNPGPooler]=1 [CNPGScheduledBackup]=false [ScaledObject]=none [ScaledJob]=none
)
declare -A ASLEEP=(
  [Deployment]=0 [StatefulSet]=0 [CronJob]=true [Job]=true [CNPGCluster]=on
  [CNPGPooler]=0 [CNPGScheduledBackup]=true [ScaledObject]=0 [ScaledJob]=true
)
SHUTDOWN_ORDER="CronJob CNPGScheduledBackup ScaledObject ScaledJob Job Deployment StatefulSet CNPGPooler CNPGCluster"
RESTORE_ORDER="CNPGCluster CNPGPooler StatefulSet Deployment ScaledObject ScaledJob Job CronJob CNPGScheduledBackup"

kind_available() { [[ -n ${AVAILABLE[$1]:-} ]]; }

# ---------- cluster identity ----------

resolve_cluster() {
  local ctx k
  ctx=${CONTEXT:-$(kc config current-context 2>/dev/null || true)}
  [[ -n $ctx ]] || die "no kubectl context: set one or pass --context"
  SERVER=$(kc config view --minify -o jsonpath='{.clusters[0].cluster.server}')
  # the kube-system UID is the same from every machine and unique per cluster; the URL is not
  CLUSTER_ID=$(kc get namespace kube-system -o jsonpath='{.metadata.uid}' 2>/dev/null) \
    || die "cannot reach the cluster of context $ctx ($SERVER)"
  [[ -n $CLUSTER ]] || CLUSTER=$(printf '%s' "$ctx" | tr -c 'A-Za-z0-9._@-' '_')
  CTX_NAME=$ctx
  declare -gA AVAILABLE=()
  local apis
  apis=$(kc api-resources -o name 2>/dev/null || true)
  for k in "${!RES[@]}"; do
    grep -qx "${RES[$k]}" <<<"$apis" && AVAILABLE[$k]=1
  done
  # core kinds are always there, even if discovery is partly broken
  AVAILABLE[Deployment]=1 AVAILABLE[StatefulSet]=1 AVAILABLE[CronJob]=1 AVAILABLE[Job]=1
}

# The same folder must never mix two clusters: compare the cluster ID (kube-system UID).
check_cluster() {
  local saved
  [[ -f $CDIR/meta.txt ]] || return 0
  saved=$(sed -n 's/^cluster_id=//p' "$CDIR/meta.txt")
  [[ $saved == "$CLUSTER_ID" ]] && return 0
  ((FORCE)) && { warn "folder belongs to cluster ID ${saved:-unknown}, this is $CLUSTER_ID (--force given)"; return 0; }
  die "folder $CDIR belongs to another cluster (ID ${saved:-unknown}, saved server $(sed -n 's/^server=//p' "$CDIR/meta.txt")),
but the context points to cluster ID $CLUSTER_ID ($SERVER).
Use --cluster NAME to pick another folder, or --force to restore onto a rebuilt cluster on purpose."
}

write_meta() {
  ((DRY)) && return 0
  mkdir -p "$CDIR"
  [[ -f $CDIR/meta.txt ]] || printf 'cluster=%s\ncluster_id=%s\ncontext=%s\nserver=%s\ncreated=%s\nuser=%s\nhost=%s\nkubesleep=%s\n' \
    "$CLUSTER" "$CLUSTER_ID" "$CTX_NAME" "$SERVER" "$(date -u +%FT%TZ)" "${USER:-$(id -un)}" "$(hostname)" "$VERSION" >"$CDIR/meta.txt"
}

newest_activity() {
  local m a
  # meta.txt is written once, when the cluster folder of an activity is created
  while read -r m; do
    a=${m%/"$CLUSTER"/meta.txt}; a=${a##*/}
    if ((${#NAMESPACES[@]} == 0)) || [[ -f $ACT_ROOT/$a/$CLUSTER/${NAMESPACES[0]}.backup ]]; then echo "$a"; return 0; fi
  done < <(ls -1t "$ACT_ROOT"/*/"$CLUSTER"/meta.txt 2>/dev/null)
}

# ---------- state ----------

# One line per object: KIND NAME VALUE. Fails (returns 1) rather than write a partial file.
snapshot() {
  local ns=$1 k
  echo "# kubesleep $VERSION backup of namespace $ns on $CLUSTER ($SERVER), $(date -u +%FT%TZ)"
  echo "# kind name value"
  for k in $RESTORE_ORDER; do
    kind_available "$k" || continue
    kc -n "$ns" get "${RES[$k]}" -o jsonpath="{range .items[*]}{.metadata.name}{\" \"}${FIELD[$k]}{\"\\n\"}{end}" \
      | awk -v k="$k" -v d="${UNSET[$k]}" 'NF {print k, $1, (NF < 2 ? d : $2)}' || return 1
  done
}

live_value() { # kind name -> value, or "missing"
  local v
  v=$(kc -n "$NS" get "${RES[$1]}" "$2" -o jsonpath="${FIELD[$1]}" 2>/dev/null) || { echo missing; return; }
  echo "${v:-${UNSET[$1]}}"
}

# Set one object to a value. Returns kubectl's error text on failure.
apply_value() { # kind name value
  local k=$1 n=$2 v=$3 r=${RES[$1]} args
  case $k in
    Deployment|StatefulSet) args=(scale "$r/$n" --replicas="$v") ;;
    CronJob|Job|CNPGScheduledBackup) args=(patch "$r" "$n" --type=merge -p "{\"spec\":{\"suspend\":$v}}") ;;
    CNPGPooler) args=(patch "$r" "$n" --type=merge -p "{\"spec\":{\"instances\":$v}}") ;;
    CNPGCluster)
      if [[ $v == off ]]; then args=(annotate "$r" "$n" cnpg.io/hibernation-); else args=(annotate --overwrite "$r" "$n" "cnpg.io/hibernation=$v"); fi ;;
    ScaledObject)
      if [[ $v == none ]]; then args=(annotate "$r" "$n" autoscaling.keda.sh/paused-replicas-); else args=(annotate --overwrite "$r" "$n" "autoscaling.keda.sh/paused-replicas=$v"); fi ;;
    ScaledJob)
      if [[ $v == none ]]; then args=(annotate "$r" "$n" autoscaling.keda.sh/paused-); else args=(annotate --overwrite "$r" "$n" "autoscaling.keda.sh/paused=$v"); fi ;;
  esac
  if ((DRY)); then return 0; fi
  echo "$(date -u +%FT%TZ) ${USER:-$(id -un)} kubectl -n $NS ${args[*]}" >>"$CDIR/log.txt"
  kc -n "$NS" "${args[@]}" 2>&1 >/dev/null
}

valid_value() { # kind value
  case $1 in
    Deployment|StatefulSet|CNPGPooler) [[ $2 =~ ^[0-9]+$ ]] ;;
    CronJob|Job|CNPGScheduledBackup) [[ $2 == true || $2 == false ]] ;;
    CNPGCluster) [[ $2 == on || $2 == off ]] ;;
    ScaledObject) [[ $2 == none || $2 =~ ^[0-9]+$ ]] ;;
    ScaledJob) [[ $2 == none || $2 == true || $2 == false ]] ;;
    *) return 1 ;;
  esac
}

pretty() { # kind value -> human text
  case $1:$2 in
    CronJob:true|Job:true|CNPGScheduledBackup:true) echo suspended ;;
    CronJob:false|Job:false|CNPGScheduledBackup:false) echo active ;;
    CNPGCluster:on) echo hibernated ;;
    CNPGCluster:off) echo running ;;
    ScaledObject:none|ScaledJob:none) echo active ;;
    ScaledObject:*) echo "paused at $2" ;;
    ScaledJob:true) echo paused ;;
    *) echo "$2" ;;
  esac
}

# Plan for one namespace: lines "kind name from to", only for objects that change.
plan_shutdown() { # file
  local kind name value k active live
  for k in $SHUTDOWN_ORDER; do
    while read -r kind name value; do
      [[ $value == "${ASLEEP[$k]}" ]] && continue
      # compare with the live state, so a re-run only does what is still awake
      live=$(live_value "$k" "$name")
      [[ $live == "${ASLEEP[$k]}" || $live == missing ]] && continue
      if [[ $k == Job ]]; then
        # finished Jobs have nothing to stop
        active=$(kc -n "$NS" get jobs.batch "$name" -o jsonpath='{.status.active}' 2>/dev/null || true)
        [[ $active =~ ^[1-9] ]] || continue
      fi
      echo "$k $name $live ${ASLEEP[$k]}"
    done < <(awk -v k="$k" '$1==k' "$1")
  done
}

plan_restore() { # file
  local kind name value k live
  for k in $RESTORE_ORDER; do
    while read -r kind name value; do
      live=$(live_value "$k" "$name")
      [[ $live == "$value" ]] && continue
      echo "$k $name $live $value"
    done < <(awk -v k="$k" '$1==k' "$1")
  done
}

show_plan() { # plan-text
  local kind name from to
  if [[ -z $1 ]]; then info "  nothing to change"; return; fi
  while read -r kind name from to; do
    printf '  %-20s %-32s %s → %s\n' "$kind" "$name" "$(pretty "$kind" "$from")" "${C_B}$(pretty "$kind" "$to")${C_0}"
  done <<<"$1"
}

# Run a plan. Counts go to CHANGED / FAILED.
run_plan() { # plan-text
  local kind name from to err
  [[ -n $1 ]] || return 0
  while read -r kind name from to; do
    if [[ $from == missing ]]; then
      if [[ $kind == Job ]]; then info "  - Job/$name: no longer exists (skipped)"; continue; fi
      failline "$kind/$name: not found in the cluster"; FAILED=$((FAILED + 1)); continue
    fi
    if ! valid_value "$kind" "$to"; then failline "$kind/$name: bad saved value '$to'"; FAILED=$((FAILED + 1)); continue; fi
    if err=$(apply_value "$kind" "$name" "$to"); then
      ((DRY)) || okline "$(printf '%-20s %-32s %s → %s' "$kind" "$name" "$(pretty "$kind" "$from")" "$(pretty "$kind" "$to")")"
      CHANGED=$((CHANGED + 1))
    else
      failline "$kind/$name: $err"; FAILED=$((FAILED + 1))
    fi
  done <<<"$1"
}

# ---------- checks ----------

# Namespaces that run what kubesleep itself (or the restore) depends on.
INFRA_IMAGES='csi-provisioner|cloudnative-pg/cloudnative-pg|argocd|ingress-nginx/controller|emissary|metallb|cert-manager|calico|cilium|coredns|kube-proxy|rook/ceph|kyverno|gatekeeper|keda|local-path-provisioner|nfs-subdir-external-provisioner|longhorn|openebs|metrics-server'
infra_of() {
  kc -n "$1" get deployments,statefulsets,daemonsets -o jsonpath='{range .items[*]}{range .spec.template.spec.containers[*]}{.image}{"\n"}{end}{end}' \
    | { grep -oE "$INFRA_IMAGES" || true; } | sort -u | paste -sd, -
}

# Read-only warnings about things kubesleep cannot hold down.
preflight() {
  local ns=$1 out app auto
  # Argo CD: warn only for apps with automated sync (those can undo the shutdown)
  for app in $(kc -n "$ns" get deployments,statefulsets -o jsonpath='{range .items[*]}{.metadata.annotations.argocd\.argoproj\.io/tracking-id}{"\n"}{end}' | cut -d: -f1 | sort -u); do
    if auto=$(kc get applications.argoproj.io -A --field-selector "metadata.name=${app#*_}" -o jsonpath='{.items[*].spec.syncPolicy.automated}' 2>/dev/null); then
      [[ -z $auto ]] || warn "$ns: Argo CD app $app has automated sync ($auto); pause it first or it may scale the workloads back up."
    else
      warn "$ns: managed by Argo CD app $app; could not read its sync policy. If it auto-syncs with self-heal, pause it first."
    fi
  done
  out=$(kc -n "$ns" get deployments,statefulsets -o jsonpath='{range .items[*]}{.kind}/{.metadata.name} {.metadata.labels.kustomize\.toolkit\.fluxcd\.io/name}{.metadata.labels.helm\.toolkit\.fluxcd\.io/name}{"\n"}{end}' | awk 'NF==2 {print "    " $1 "  (Flux: " $2 ")"}')
  [[ -z $out ]] || warn "$ns: managed by Flux. Suspend the Kustomization/HelmRelease first or it may scale back up:
$out"
  # CNPG Poolers own their Deployment; kubesleep scales the Pooler itself
  out=$(kc -n "$ns" get deployments,statefulsets -o jsonpath='{range .items[*]}{.kind}/{.metadata.name} {.metadata.ownerReferences[0].kind}{"\n"}{end}' | awk 'NF==2 && $2 != "Pooler" {print "    " $1 "  (owner: " $2 ")"}')
  [[ -z $out ]] || warn "$ns: owned by an operator kubesleep does not know, which may undo the scale:
$out"
  out=$(kc -n "$ns" get pods --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.ownerReferences[0].kind}{"\n"}{end}' \
    | awk '$2 !~ /^(ReplicaSet|StatefulSet|Job|DaemonSet|Node|Cluster)$/ {print "    pod/" $1 "  (owner: " ($2 == "" ? "none" : $2) ")"}')
  [[ -z $out ]] || warn "$ns: pods kubesleep cannot stop (they keep running):
$out"
  out=$(kc -n "$ns" get jobs -o jsonpath='{range .items[*]}{.metadata.name} {.status.active}{"\n"}{end}' | awk '$2>0 {print "    job/" $1}')
  [[ -z $out ]] || warn "$ns: running Jobs will be suspended; their pods stop and the Job starts over on restore. Better: let them finish first.
$out"
}

# ---------- waiting ----------

wait_down() {
  local end=$((SECONDS + TIMEOUT)) n
  while :; do
    n=$(kc -n "$NS" get pods --field-selector=status.phase!=Succeeded,status.phase!=Failed \
          -o jsonpath='{range .items[*]}{.metadata.ownerReferences[0].kind}{"\n"}{end}' | grep -cE '^(ReplicaSet|StatefulSet|Cluster)$' || true)
    if ((n == 0)); then
      [[ -t 1 ]] && printf '\r\e[K'
      okline "all pods stopped"; return 0
    fi
    if ((SECONDS >= end)); then [[ -t 1 ]] && printf '\r\e[K'; warn "$NS: $n pod(s) still running after ${TIMEOUT}s"; return 1; fi
    [[ -t 1 ]] && printf '\r  %s… waiting for %d pod(s) to stop (%ds)%s' "$C_DIM" "$n" $((SECONDS - end + TIMEOUT)) "$C_0"
    sleep 2
  done
}

wait_ready() { # kind name value
  local cond
  case $1 in
    Deployment|StatefulSet) (($3 > 0)) || return 0; cond="jsonpath={.status.readyReplicas}=$3" ;;
    CNPGPooler) (($3 > 0)) || return 0; cond="jsonpath={.status.readyReplicas}=$3"; set -- Deployment "$2" "$3" ;;
    # readyInstances is 0 while hibernated, so this never matches a stale Ready condition
    CNPGCluster) [[ $3 == off ]] || return 0
      cond="jsonpath={.status.readyInstances}=$(kc -n "$NS" get "${RES[CNPGCluster]}" "$2" -o jsonpath='{.spec.instances}')" ;;
    *) return 0 ;;
  esac
  [[ -t 1 ]] && printf '  %s… waiting for %s/%s%s' "$C_DIM" "$1" "$2" "$C_0"
  if kc -n "$NS" wait "${RES[$1]}/$2" --for="$cond" --timeout="${TIMEOUT}s" >/dev/null 2>&1; then
    [[ -t 1 ]] && printf '\r\e[K'
    okline "$1/$2 ready"
  else
    [[ -t 1 ]] && printf '\r\e[K'
    warn "$NS: $1/$2 not ready after ${TIMEOUT}s"; return 1
  fi
}

wait_plan_ready() { # file: wait for everything that has replicas, in restore order
  local kind name value k rc=0
  for k in $RESTORE_ORDER; do
    while read -r kind name value; do
      wait_ready "$k" "$name" "$value" || rc=1
    done < <(awk -v k="$k" '$1==k' "$1")
  done
  return $rc
}

# ---------- commands ----------

pick_all_namespaces() {
  local ns infra ex=",${EXCLUDE},"
  info "Looking for namespaces to put to sleep…"
  for ns in $(kc get namespaces -o jsonpath='{.items[*].metadata.name}'); do
    [[ $SYSTEM_NS == *" $ns "* ]] && continue
    if [[ $ex == *",$ns,"* ]]; then info "  - $ns: excluded"; continue; fi
    infra=$(infra_of "$ns")
    if [[ -n $infra ]]; then info "  - $ns: infrastructure ($infra), skipped"; continue; fi
    NS=$ns
    [[ $(snapshot "$ns" | grep -vc '^#') -gt 0 ]] || continue
    NAMESPACES+=("$ns")
  done
  ((${#NAMESPACES[@]})) || die "no namespaces with anything to put to sleep"
}

cmd_cluster() {
  local started=$SECONDS
  resolve_cluster
  case $CMD in
    backup|shutdown)
      ACTIVITY=${ACTIVITY:-$(date +%Y%m%d)-maintenance} ;;
    *)
      [[ -n $ACTIVITY ]] || ACTIVITY=$(newest_activity)
      [[ -n $ACTIVITY ]] || die "no saved activity for cluster $CLUSTER${NAMESPACES:+ with namespace ${NAMESPACES[0]}} in $ACT_ROOT; pass --activity" ;;
  esac
  CDIR=$ACT_ROOT/$ACTIVITY/$CLUSTER
  echo "${C_B}kubesleep $VERSION${C_0}  cluster ${C_B}$CLUSTER${C_0} ($SERVER)  activity ${C_B}$ACTIVITY${C_0}"
  info "folder $CDIR"
  ((DRY)) && echo "${C_YEL}DRY RUN: nothing will be written or changed${C_0}"
  check_cluster
  if [[ $CMD == backup || $CMD == shutdown ]]; then
    ((ALL)) && pick_all_namespaces
    ((${#NAMESPACES[@]})) || usage_err "--$CMD needs NAMESPACE names or --all"
  elif ((${#NAMESPACES[@]} == 0)); then
    local f
    for f in "$CDIR"/*.backup; do [[ -f $f ]] && NAMESPACES+=("$(basename "$f" .backup)"); done
    ((${#NAMESPACES[@]})) || die "no namespaces saved in $CDIR"
  fi

  local f infra
  declare -A SNAP=() PLAN=()
  CHANGED=0 FAILED=0
  # read and validate everything before changing anything
  for NS in "${NAMESPACES[@]}"; do
    f=$CDIR/$NS.backup
    case $CMD in
      backup|shutdown)
        kc get namespace "$NS" >/dev/null 2>&1 || die "namespace $NS not found on $CLUSTER"
        [[ $SYSTEM_NS != *" $NS "* ]] || ((FORCE)) || die "$NS is a system namespace; use --force if you really mean it"
        infra=$(infra_of "$NS")
        if [[ -n $infra ]]; then
          ((FORCE)) || die "$NS runs cluster infrastructure ($infra). Sleeping it can break storage, networking,
operators or the restore itself. Leave it running, or pass --force if you are sure."
          warn "$NS runs cluster infrastructure ($infra) (--force given)"
        fi
        if [[ -e $f && $CMD == backup ]] && ! ((FORCE)); then die "$f already exists; use --force to overwrite"; fi
        if [[ $CMD == shutdown && -f $f ]]; then
          # a re-run (e.g. after a half-failed shutdown) must keep the first, real counts
          SNAP[$NS]=$(cat "$f")
        else
          SNAP[$NS]=$(snapshot "$NS") || die "could not read the state of $NS; nothing changed"
        fi
        preflight "$NS" ;;
      *) [[ -f $f ]] || die "no backup for $NS in $CDIR"
         local bad
         bad=$(awk '!/^#/ && NF {print $1}' "$f" | sort -u | while read -r k; do [[ -n ${RES[$k]:-} ]] || echo "$k"; done)
         [[ -z $bad ]] || die "$f has kinds this kubesleep does not know: $bad (made by a newer version?)" ;;
    esac
  done

  case $CMD in
    backup)
      write_meta
      for NS in "${NAMESPACES[@]}"; do
        if ((DRY)); then head1 "$NS"; grep -v '^#' <<<"${SNAP[$NS]}" | sed 's/^/  /'; continue; fi
        printf '%s\n' "${SNAP[$NS]}" >"$CDIR/$NS.backup.tmp" && mv "$CDIR/$NS.backup.tmp" "$CDIR/$NS.backup"
        okline "$NS: $(grep -vc '^#' "$CDIR/$NS.backup") objects saved"
      done ;;
    shutdown)
      local tmp total=0 n
      tmp=$(mktemp); trap "rm -f '$tmp'" EXIT
      for NS in "${NAMESPACES[@]}"; do
        printf '%s\n' "${SNAP[$NS]}" >"$tmp"
        PLAN[$NS]=$(plan_shutdown "$tmp")
        if ((DRY || !YES)); then
          head1 "$NS$( [[ -f $CDIR/$NS.backup ]] && echo " ${C_DIM}(re-run: using the saved backup)" )"
          show_plan "${PLAN[$NS]}"
        fi
        n=$(grep -c . <<<"${PLAN[$NS]}" || true); total=$((total + n))
      done
      ((DRY || !YES)) && echo
      ((DRY)) && { info "Dry run: $total change(s) would be made."; return 0; }
      if ((total == 0)); then okline "Everything is already asleep."; else confirm "Put ${#NAMESPACES[@]} namespace(s) to sleep on $CLUSTER ($total changes)?"; fi
      write_meta
      for NS in "${NAMESPACES[@]}"; do
        head1 "$NS"
        if [[ -f $CDIR/$NS.backup ]]; then
          okline "using the saved backup: $CDIR/$NS.backup"
        else
          printf '%s\n' "${SNAP[$NS]}" >"$CDIR/$NS.backup.tmp" && mv "$CDIR/$NS.backup.tmp" "$CDIR/$NS.backup"
          okline "backup saved: $CDIR/$NS.backup"
        fi
        [[ -n ${PLAN[$NS]} ]] || info "  nothing to change: already asleep"
        run_plan "${PLAN[$NS]}"
        if ((WAIT)); then wait_down || FAILED=$((FAILED + 1)); fi
      done
      echo
      if ((FAILED)); then die "$FAILED change(s) failed, see above. Fix the cause and run the same command again."; fi
      echo "${C_GRN}${C_B}✔ ${#NAMESPACES[@]} namespace(s) asleep${C_0} ($CHANGED changes, $((SECONDS - started))s)"
      info "Wake up with: kubesleep ${NAMESPACES[*]} --restore --activity $ACTIVITY${CONTEXT:+ --context $CONTEXT} --cluster $CLUSTER"
      info "Copy the backup off this host: kubesleep --push --activity $ACTIVITY" ;;
    restore)
      local total=0 n
      for NS in "${NAMESPACES[@]}"; do
        PLAN[$NS]=$(plan_restore "$CDIR/$NS.backup")
        if ((DRY || !YES)); then head1 "$NS"; show_plan "${PLAN[$NS]}"; fi
        n=$(grep -c . <<<"${PLAN[$NS]}" || true); total=$((total + n))
      done
      ((DRY || !YES)) && echo
      ((DRY)) && { info "Dry run: $total change(s) would be made."; return 0; }
      ((total)) && confirm "Wake up ${#NAMESPACES[@]} namespace(s) on $CLUSTER ($total changes)?"
      for NS in "${NAMESPACES[@]}"; do
        head1 "$NS"
        [[ -n ${PLAN[$NS]} ]] || info "  nothing to change: already as saved"
        run_plan "${PLAN[$NS]}"
        if ((WAIT)); then wait_plan_ready "$CDIR/$NS.backup" || FAILED=$((FAILED + 1)); fi
      done
      echo
      if ((FAILED)); then die "$FAILED problem(s), see above. Fix the cause and run the same command again."; fi
      echo "${C_GRN}${C_B}✔ ${#NAMESPACES[@]} namespace(s) awake${C_0} ($CHANGED changes, $((SECONDS - started))s)"
      info "Check: kubesleep --status --activity $ACTIVITY --cluster $CLUSTER" ;;
    status)
      local kind name value live state col ok=0 bad=0
      printf '\n%-16s %-20s %-30s %-12s %-12s %s\n' NAMESPACE KIND NAME SAVED LIVE STATE
      for NS in "${NAMESPACES[@]}"; do
        while read -r kind name value; do
          [[ -n ${RES[$kind]:-} ]] || continue
          live=$(live_value "$kind" "$name")
          if [[ $live == "$value" ]]; then state=OK col=$C_GRN; ok=$((ok + 1))
          elif [[ $live == missing ]]; then state=MISSING col=$C_RED; bad=$((bad + 1))
          elif [[ $live == "${ASLEEP[$kind]}" ]]; then state=ASLEEP col=$C_YEL; bad=$((bad + 1))
          else state=DIFFERENT col=$C_RED; bad=$((bad + 1)); fi
          printf '%-16s %-20s %-30s %-12s %-12s %s\n' "$NS" "$kind" "$name" "$(pretty "$kind" "$value")" "$(pretty "$kind" "$live")" "$col$state$C_0"
        done < <(grep -v '^#' "$CDIR/$NS.backup")
      done
      echo
      if ((bad)); then echo "${C_YEL}$ok OK, $bad not as saved${C_0}"; else echo "${C_GRN}✔ all $ok objects as saved${C_0}"; fi ;;
  esac
}

cmd_list() {
  echo "Directory: $DIR"
  local a c found=0
  printf '%-28s %-32s %s\n' ACTIVITY CLUSTER NAMESPACES
  for a in "$ACT_ROOT"/*/; do
    for c in "$a"*/; do
      [[ -f $c/meta.txt ]] || continue
      found=1
      printf '%-28s %-32s %s\n' "$(basename "$a")" "$(basename "$c")" \
        "$(cd "$c" && ls -1 -- *.backup 2>/dev/null | sed 's/\.backup$//' | tr '\n' ' ')"
    done
  done
  ((found)) || echo "(no activities)"
  echo
  echo "Archives:"
  ls -1 "$ARCH"/*.tar.gz 2>/dev/null | sed 's/^/  /' || echo "  (none)"
}

need_activity() { [[ -n $ACTIVITY ]] || usage_err "--$CMD needs --activity NAME"; }

cmd_tar() {
  [[ -d $ACT_ROOT/$ACTIVITY ]] || die "no activity $ACTIVITY in $ACT_ROOT"
  mkdir -p "$ARCH"
  tar -C "$ACT_ROOT" -czf "$ARCH/$ACTIVITY.tar.gz.tmp" "$ACTIVITY" && mv "$ARCH/$ACTIVITY.tar.gz.tmp" "$ARCH/$ACTIVITY.tar.gz"
  okline "archive: $ARCH/$ACTIVITY.tar.gz"
}

# Archives come from other machines: accept only one safe top folder with plain files.
cmd_import() {
  local file=$1 list top
  [[ -f $file ]] || die "file not found: $file"
  list=$(tar -tzf "$file") || die "not a .tar.gz archive: $file"
  top=${list%%/*}
  safe_name "$top" || die "unexpected archive layout (top folder '$top')"
  if grep -qvE "^$top(/[A-Za-z0-9._@-]+)*/?$" <<<"$list" || grep -qE '(^|/)\.\.?(/|$)' <<<"$list"; then
    die "archive has unexpected paths; refusing to unpack"
  fi
  tar -tvzf "$file" | grep -q '^[^-d]' && die "archive contains links or special files; refusing to unpack"
  if [[ -e $ACT_ROOT/$top ]] && ! ((FORCE)); then die "activity $top already exists in $ACT_ROOT; use --force to overwrite"; fi
  mkdir -p "$ACT_ROOT"
  tar -C "$ACT_ROOT" --no-same-owner --no-same-permissions -xzf "$file"
  okline "imported activity $top -> $ACT_ROOT/$top"
}

repo_sync() {
  [[ -n $REPO ]] || usage_err "no repo: pass --repo URL or set KUBESLEEP_REPO"
  local r=$DIR/repo
  if [[ -d $r/.git ]]; then
    [[ $(git -C "$r" remote get-url origin) == "$REPO" ]] || die "$r is a clone of $(git -C "$r" remote get-url origin), not $REPO; move it away or use another --dir"
    if git -C "$r" ls-remote --heads origin | grep -q .; then git -C "$r" pull -q --rebase; fi
  else
    mkdir -p "$DIR"
    git clone -q "$REPO" "$r" 2> >(grep -v 'cloned an empty repository' >&2)
  fi
}

cmd_push() {
  cmd_tar
  repo_sync
  local r=$DIR/repo id=()
  mkdir -p "$r/archives"
  cp "$ARCH/$ACTIVITY.tar.gz" "$r/archives/"
  git -C "$r" add "archives/$ACTIVITY.tar.gz"
  if git -C "$r" diff --cached --quiet; then okline "repo already has this archive"; return 0; fi
  git -C "$r" config user.email >/dev/null || id=(-c user.name=kubesleep -c "user.email=kubesleep@$(hostname)")
  git -C "$r" ${id[@]+"${id[@]}"} commit -q -m "kubesleep: $ACTIVITY from $(hostname) at $(date -u +%FT%TZ)"
  git -C "$r" push -q origin HEAD
  okline "pushed archives/$ACTIVITY.tar.gz to $REPO"
}

cmd_pull() {
  repo_sync
  local f=$DIR/repo/archives/$ACTIVITY.tar.gz
  [[ -f $f ]] || die "no archives/$ACTIVITY.tar.gz in $REPO"
  cmd_import "$f"
}

case $CMD in
  backup|shutdown|restore|status) cmd_cluster ;;
  list) cmd_list ;;
  tar) need_activity; cmd_tar ;;
  push) need_activity; cmd_push ;;
  pull) need_activity; cmd_pull ;;
  import) cmd_import "$IMPORT_FILE" ;;
esac
