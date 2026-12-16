#!/usr/bin/env bash
# kubesleep: back up, shut down (scale to zero) and restore Kubernetes namespaces,
# on one or more clusters. Needs bash 4+, kubectl, tar; git only for --push/--pull.
set -euo pipefail

VERSION=0.3.0
SYSTEM_NS=" kube-system kube-public kube-node-lease "

usage() {
  cat <<'EOF'
kubesleep - put Kubernetes namespaces to sleep (scale to zero) and wake them up exactly as they were.

Usage:
  kubesleep [NAMESPACE...] COMMAND [OPTIONS]

Cluster commands (use the current kubectl context, or --context):
  --backup              Save the state of NAMESPACE(s). Changes nothing in the cluster.
  --shutdown            Save the state, then: suspend CronJobs and running Jobs,
                        scale Deployments and StatefulSets to 0, hibernate CNPG clusters.
                        Safe to re-run: an existing backup is reused, never overwritten.
  --restore             Put back the saved state, namespaces in the order given. Without
                        NAMESPACE: every namespace in the activity, alphabetically. Order: CNPG -> StatefulSets -> Deployments -> Jobs -> CronJobs.
  --status              Compare the live state with the saved state.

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
  --dry-run             Show what would change; write and change nothing.
  --yes                 Do not ask for confirmation (for scripts).
  --force               Allow: system or infrastructure namespaces (CSI, CNPG operator,
                        Argo CD, ingress, CNI...), overwriting a --backup or --import,
                        using a folder saved from a different cluster (rebuilt cluster).
  -h, --help            Show this help.
  --version             Show the version.

Examples:
  kubesleep app1 app2 --shutdown --activity 2026-12-20-maint --wait
  kubesleep --push --activity 2026-12-20-maint --repo git@github.com:me/k8s-state.git
  kubesleep --restore --activity 2026-12-20-maint --wait
  kubesleep sample --restore
  kubesleep app1 --shutdown --context prod --cluster prod-n1

Exit codes: 0 ok, 1 error, 2 usage error.
EOF
}

die() { echo "kubesleep: $*" >&2; exit 1; }
usage_err() { echo "kubesleep: $*" >&2; echo "Try 'kubesleep --help'." >&2; exit 2; }
warn() { echo "WARN: $*" >&2; }
need() { [[ $# -ge 2 && $2 != --* ]] || usage_err "$1 needs a value"; }

CMD= ACTIVITY= CONTEXT= KCFG= CLUSTER= IMPORT_FILE=
DIR=${KUBESLEEP_DIR:-} REPO=${KUBESLEEP_REPO:-}
WAIT=0 TIMEOUT=300 DRY=0 FORCE=0 YES=0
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
    --wait) WAIT=1 ;;
    --dry-run) DRY=1 ;;
    --yes|-y) YES=1 ;;
    --force) FORCE=1 ;;
    -h|--help) usage; exit 0 ;;
    --version) echo "kubesleep $VERSION"; exit 0 ;;
    -*) usage_err "unknown option: $1" ;;
    *) NAMESPACES+=("$1") ;;
  esac
  shift
done

[[ -n $CMD ]] || { usage; exit 2; }
[[ $TIMEOUT =~ ^[0-9]+$ ]] || usage_err "--timeout must be a number of seconds"
# names become directory names: keep them to a safe character set
safe_name() { [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._@-]*$ ]]; }
[[ -z $ACTIVITY ]] || safe_name "$ACTIVITY" || usage_err "bad --activity name: $ACTIVITY (letters, digits, . _ @ -)"
[[ -z $CLUSTER ]] || safe_name "$CLUSTER" || usage_err "bad --cluster name: $CLUSTER (letters, digits, . _ @ -)"
for ns in ${NAMESPACES[@]+"${NAMESPACES[@]}"}; do
  [[ $ns =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] || usage_err "bad namespace name: $ns"
done

if [[ -z $DIR ]]; then
  if [[ -w /var/lib/kubesleep ]]; then DIR=/var/lib/kubesleep; else DIR=${XDG_STATE_HOME:-$HOME/.local/state}/kubesleep; fi
fi
ACT_ROOT=$DIR/activities ARCH=$DIR/archives

kc() { kubectl ${CONTEXT:+--context "$CONTEXT"} ${KCFG:+--kubeconfig "$KCFG"} "$@"; }

# Mutating kubectl call: logged to the activity, or only printed with --dry-run.
run() {
  if ((DRY)); then echo "  [dry-run] kubectl $*"; return 0; fi
  echo "$(date -u +%FT%TZ) ${USER:-$(id -un)} kubectl $*" >>"$CDIR/log.txt"
  kc "$@"
}

confirm() {
  ((DRY || YES)) && return 0
  [[ -t 0 ]] || die "no terminal to confirm on; pass --yes"
  local a; read -r -p "$1 [y/N] " a
  [[ $a == [yY] || $a == [yY][eE][sS] ]] || die "aborted"
}

# ---------- cluster identity ----------

resolve_cluster() {
  local ctx
  ctx=${CONTEXT:-$(kc config current-context 2>/dev/null || true)}
  [[ -n $ctx ]] || die "no kubectl context: set one or pass --context"
  SERVER=$(kc config view --minify -o jsonpath='{.clusters[0].cluster.server}')
  # the kube-system UID is the same from every machine and unique per cluster; the URL is not
  CLUSTER_ID=$(kc get namespace kube-system -o jsonpath='{.metadata.uid}') || die "cannot reach the cluster (context $ctx)"
  [[ -n $CLUSTER ]] || CLUSTER=$(printf '%s' "$ctx" | tr -c 'A-Za-z0-9._@-' '_')
  CTX_NAME=$ctx
  HAS_CNPG=0
  kc api-resources --api-group=postgresql.cnpg.io -o name 2>/dev/null | grep -q '^clusters\.' && HAS_CNPG=1 || true
}

# The same folder must never mix two clusters: compare the cluster ID (kube-system UID).
check_server() {
  local saved
  [[ -f $CDIR/meta.txt ]] || return 0
  saved=$(sed -n 's/^cluster_id=//p' "$CDIR/meta.txt")
  [[ $saved == "$CLUSTER_ID" ]] && return 0
  ((FORCE)) && { warn "folder belongs to cluster ID $saved, this is $CLUSTER_ID (--force given)"; return 0; }
  die "folder $CDIR belongs to another cluster (ID $saved, saved server $(sed -n 's/^server=//p' "$CDIR/meta.txt")),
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

# One line per object: KIND NAME VALUE
snapshot() {
  local ns=$1
  echo "# kubesleep $VERSION backup of namespace $ns on $CLUSTER ($SERVER), $(date -u +%FT%TZ)"
  echo "# kind name value"
  kc -n "$ns" get deployments,statefulsets -o jsonpath='{range .items[*]}{.kind} {.metadata.name} {.spec.replicas}{"\n"}{end}' || return 1
  # suspend is unset (= false) on most objects
  kc -n "$ns" get cronjobs,jobs -o jsonpath='{range .items[*]}{.kind} {.metadata.name} {.spec.suspend}{"\n"}{end}' \
    | awk 'NF==2 {$3="false"} {print}' || return 1
  if ((HAS_CNPG)); then
    kc -n "$ns" get clusters.postgresql.cnpg.io -o jsonpath='{range .items[*]}CNPGCluster {.metadata.name} {.metadata.annotations.cnpg\.io/hibernation}{"\n"}{end}' \
      | awk 'NF==2 {$3="off"} {print}' || return 1
  fi
}

# Namespaces that run what kubesleep itself (or the restore) depends on.
INFRA_IMAGES='csi-provisioner|cloudnative-pg/cloudnative-pg|argocd|ingress-nginx/controller|emissary|metallb|cert-manager|calico|cilium|coredns|kube-proxy|rook/ceph|kyverno|gatekeeper'
infra_guard() {
  local hit
  hit=$(kc -n "$1" get deployments,statefulsets,daemonsets -o jsonpath='{range .items[*]}{range .spec.template.spec.containers[*]}{.image}{"\n"}{end}{end}' | { grep -oE "$INFRA_IMAGES" || true; } | sort -u | tr '\n' ' ')
  [[ -z $hit ]] && return 0
  ((FORCE)) && { warn "$1 runs cluster infrastructure ($hit) (--force given)"; return 0; }
  die "$1 runs cluster infrastructure ($hit). Sleeping it can break storage, networking,
operators or the restore itself. Leave it running, or pass --force if you are sure."
}

of_kind() { awk -v k="$2" '$1==k' "$1"; }

# Read-only warnings about things kubesleep cannot hold down.
preflight() {
  local ns=$1 out
  local app auto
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
  out=$(kc -n "$ns" get deployments,statefulsets -o jsonpath='{range .items[*]}{.kind}/{.metadata.name} {.metadata.ownerReferences[0].kind}{"\n"}{end}' | awk 'NF==2 {print "    " $1 "  (owner: " $2 ")"}')
  [[ -z $out ]] || warn "$ns: owned by an operator, which may undo the scale:
$out"
  out=$(kc -n "$ns" get pods --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.ownerReferences[0].kind}{"\n"}{end}' \
    | awk '$2 !~ /^(ReplicaSet|StatefulSet|Job|DaemonSet|Node|Cluster)$/ {print "    pod/" $1 "  (owner: " ($2 == "" ? "none" : $2) ")"}')
  [[ -z $out ]] || warn "$ns: pods kubesleep cannot stop (they keep running):
$out"
  out=$(kc -n "$ns" get jobs -o jsonpath='{range .items[*]}{.metadata.name} {.status.active}{"\n"}{end}' | awk '$2>0 {print "    job/" $1}')
  [[ -z $out ]] || warn "$ns: running Jobs will be suspended; their pods stop and the Job starts over on restore. Better: let them finish first.
$out"
  if kc -n "$ns" get scaledobjects.keda.sh -o name 2>/dev/null | grep -q .; then
    warn "$ns: has KEDA ScaledObjects, which will scale workloads back up; pause them (autoscaling.keda.sh/paused-replicas)."
  fi
}

# ---------- shutdown / restore of one namespace ----------

shutdown_ns() {
  local ns=$1 f=$2 rc=0 kind name value k
  # CronJobs first so nothing new starts while we scale down; databases last
  while read -r kind name value; do
    [[ $value == true ]] || run -n "$ns" patch cronjob "$name" --type=merge -p '{"spec":{"suspend":true}}' || rc=1
  done < <(of_kind "$f" CronJob)
  while read -r kind name value; do
    # finished Jobs have nothing to stop
    [[ $value == true ]] && continue
    [[ $(kc -n "$ns" get job "$name" -o jsonpath='{.status.active}' 2>/dev/null) =~ ^[1-9] ]] || continue
    run -n "$ns" patch job "$name" --type=merge -p '{"spec":{"suspend":true}}' || rc=1
  done < <(of_kind "$f" Job)
  for k in Deployment StatefulSet; do
    while read -r kind name value; do
      [[ $value == 0 ]] || run -n "$ns" scale "$kind/$name" --replicas=0 || rc=1
    done < <(of_kind "$f" "$k")
  done
  while read -r kind name value; do
    [[ $value == on ]] || run -n "$ns" annotate clusters.postgresql.cnpg.io "$name" cnpg.io/hibernation=on --overwrite || rc=1
  done < <(of_kind "$f" CNPGCluster)
  return $rc
}

wait_down() {
  local ns=$1 end=$((SECONDS + TIMEOUT)) n
  while :; do
    n=$(kc -n "$ns" get pods --field-selector=status.phase!=Succeeded,status.phase!=Failed \
          -o jsonpath='{range .items[*]}{.metadata.ownerReferences[0].kind}{"\n"}{end}' | grep -cE '^(ReplicaSet|StatefulSet|Cluster)$' || true)
    if ((n == 0)); then echo "  $ns: all Deployment, StatefulSet and CNPG pods are gone"; return 0; fi
    if ((SECONDS >= end)); then warn "$ns: $n pod(s) still running after ${TIMEOUT}s"; return 1; fi
    sleep 3
  done
}

wait_ready() { # ns kind name replicas
  local res=$2
  [[ $2 == CNPGCluster ]] && res=clusters.postgresql.cnpg.io
  if [[ $2 == CNPGCluster ]]; then
    kc -n "$1" wait "$res/$3" --for=condition=Ready --timeout="${TIMEOUT}s" >/dev/null
  else
    kc -n "$1" wait "$res/$3" --for=jsonpath='{.status.readyReplicas}'="$4" --timeout="${TIMEOUT}s" >/dev/null
  fi && echo "  $1: $2/$3 ready" || { warn "$1: $2/$3 not ready after ${TIMEOUT}s"; return 1; }
}

restore_ns() {
  local ns=$1 f=$2 rc=0 kind name value k
  while read -r kind name value; do
    case $value in
      on) run -n "$ns" annotate clusters.postgresql.cnpg.io "$name" cnpg.io/hibernation=on --overwrite || rc=1 ;;
      off) run -n "$ns" annotate clusters.postgresql.cnpg.io "$name" cnpg.io/hibernation- || rc=1
           if ((WAIT && !DRY)); then wait_ready "$ns" CNPGCluster "$name" || rc=1; fi ;;
      *) warn "$ns: bad value for CNPGCluster/$name: $value"; rc=1 ;;
    esac
  done < <(of_kind "$f" CNPGCluster)
  for k in StatefulSet Deployment; do
    while read -r kind name value; do
      [[ $value =~ ^[0-9]+$ ]] || { warn "$ns: bad value for $kind/$name: $value"; rc=1; continue; }
      run -n "$ns" scale "$kind/$name" --replicas="$value" || rc=1
    done < <(of_kind "$f" "$k")
    if ((WAIT && !DRY)); then
      while read -r kind name value; do
        if ((value > 0)); then wait_ready "$ns" "$kind" "$name" "$value" || rc=1; fi
      done < <(of_kind "$f" "$k")
    fi
  done
  for k in Job CronJob; do
    while read -r kind name value; do
      [[ $value == true || $value == false ]] || { warn "$ns: bad value for $kind/$name: $value"; rc=1; continue; }
      # a Job that finished and was cleaned up meanwhile is not an error
      if kc -n "$ns" get "$kind/$name" >/dev/null 2>&1; then
        run -n "$ns" patch "$kind/$name" --type=merge -p "{\"spec\":{\"suspend\":$value}}" || rc=1
      else
        echo "  skipped $kind/$name: no longer exists"
      fi
    done < <(of_kind "$f" "$k")
  done
  return $rc
}

status_ns() {
  local ns=$1 f=$2 kind name value live ready state res
  while read -r kind name value; do
    res=$kind ready=-
    case $kind in
      Deployment|StatefulSet)
        if live=$(kc -n "$ns" get "$kind/$name" -o jsonpath='{.spec.replicas}' 2>/dev/null); then
          ready=$(kc -n "$ns" get "$kind/$name" -o jsonpath='{.status.readyReplicas}'); ready=${ready:-0}
        else live=missing; fi ;;
      CronJob|Job)
        live=$(kc -n "$ns" get "$kind/$name" -o jsonpath='{.spec.suspend}' 2>/dev/null) && live=${live:-false} || live=missing ;;
      CNPGCluster)
        live=$(kc -n "$ns" get clusters.postgresql.cnpg.io "$name" -o jsonpath='{.metadata.annotations.cnpg\.io/hibernation}' 2>/dev/null) && live=${live:-off} || live=missing ;;
      *) live=? ;;
    esac
    if [[ $live == "$value" ]]; then state=OK
    elif [[ $live == missing ]]; then state=MISSING
    elif [[ $live == 0 || $live == true || $live == on ]]; then state=ASLEEP
    else state=DIFFERENT; fi
    printf '%-16s %-12s %-34s %-7s %-7s %-6s %s\n' "$ns" "$kind" "$name" "$value" "$live" "$ready" "$state"
  done < <(grep -v '^#' "$f")
}

# ---------- commands ----------

cmd_cluster() {
  resolve_cluster
  case $CMD in
    backup|shutdown)
      ((${#NAMESPACES[@]})) || usage_err "--$CMD needs at least one NAMESPACE"
      ACTIVITY=${ACTIVITY:-$(date +%Y%m%d)-maintenance} ;;
    *)
      [[ -n $ACTIVITY ]] || ACTIVITY=$(newest_activity)
      [[ -n $ACTIVITY ]] || die "no saved activity for cluster $CLUSTER${NAMESPACES:+ with namespace ${NAMESPACES[0]}} in $ACT_ROOT; pass --activity" ;;
  esac
  CDIR=$ACT_ROOT/$ACTIVITY/$CLUSTER
  check_server
  if [[ $CMD == restore || $CMD == status ]] && ((${#NAMESPACES[@]} == 0)); then
    local f
    for f in "$CDIR"/*.backup; do [[ -f $f ]] && NAMESPACES+=("$(basename "$f" .backup)"); done
    ((${#NAMESPACES[@]})) || die "no namespaces saved in $CDIR"
  fi
  echo "Cluster: $CLUSTER ($SERVER)  Activity: $ACTIVITY"
  echo "Folder:  $CDIR"

  local ns f rc=0
  # validate everything before changing anything
  for ns in "${NAMESPACES[@]}"; do
    f=$CDIR/$ns.backup
    case $CMD in
      backup|shutdown)
        kc get namespace "$ns" >/dev/null 2>&1 || die "namespace $ns not found on $CLUSTER"
        [[ $SYSTEM_NS != *" $ns "* ]] || ((FORCE)) || die "$ns is a system namespace; use --force if you really mean it"
        infra_guard "$ns"
        if [[ -e $f && $CMD == backup ]] && ! ((FORCE)); then die "$f already exists; use --force to overwrite"; fi
        preflight "$ns" ;;
      *) [[ -f $f ]] || die "no backup for $ns in $CDIR" ;;
    esac
  done

  case $CMD in
    backup)
      write_meta
      for ns in "${NAMESPACES[@]}"; do
        if ((DRY)); then snapshot "$ns"; continue; fi
        snapshot "$ns" >"$CDIR/$ns.backup.tmp" || die "could not read the state of $ns"
        mv "$CDIR/$ns.backup.tmp" "$CDIR/$ns.backup"
        echo "Saved $ns: $(grep -vc '^#' "$CDIR/$ns.backup") objects -> $CDIR/$ns.backup"
      done ;;
    shutdown)
      confirm "Shut down ${NAMESPACES[*]} on $CLUSTER ($SERVER)?"
      write_meta
      for ns in "${NAMESPACES[@]}"; do
        f=$CDIR/$ns.backup
        if [[ -f $f ]]; then
          # a re-run (e.g. after a half-failed shutdown) must keep the first, real counts
          echo "== $ns: reusing existing backup ($(grep -vc '^#' "$f") objects)"
        else
          ((DRY)) && f=$(mktemp)
          snapshot "$ns" >"$f.tmp" && mv "$f.tmp" "$f" || die "could not read the state of $ns; nothing changed in it"
          echo "== $ns: saved $(grep -vc '^#' "$f") objects"
        fi
        shutdown_ns "$ns" "$f" || rc=1
        if ((DRY)) && [[ $f != "$CDIR/$ns.backup" ]]; then rm -f "$f"; fi
        if ((WAIT && !DRY)); then wait_down "$ns" || rc=1; fi
      done
      ((DRY)) || echo "Done. Restore with: kubesleep ${NAMESPACES[*]} --restore --activity $ACTIVITY${CONTEXT:+ --context $CONTEXT} --cluster $CLUSTER" ;;
    restore)
      confirm "Restore ${NAMESPACES[*]} on $CLUSTER ($SERVER) from activity $ACTIVITY?"
      for ns in "${NAMESPACES[@]}"; do
        echo "== $ns"
        restore_ns "$ns" "$CDIR/$ns.backup" || rc=1
      done ;;
    status)
      printf '%-16s %-12s %-34s %-7s %-7s %-6s %s\n' NAMESPACE KIND NAME SAVED LIVE READY STATE
      for ns in "${NAMESPACES[@]}"; do status_ns "$ns" "$CDIR/$ns.backup"; done ;;
  esac
  ((rc == 0)) || die "finished with errors (see above)"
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
  echo "Archive: $ARCH/$ACTIVITY.tar.gz"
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
  echo "Imported activity $top -> $ACT_ROOT/$top"
}

repo_sync() {
  [[ -n $REPO ]] || usage_err "no repo: pass --repo URL or set KUBESLEEP_REPO"
  local r=$DIR/repo
  if [[ -d $r/.git ]]; then
    [[ $(git -C "$r" remote get-url origin) == "$REPO" ]] || die "$r is a clone of $(git -C "$r" remote get-url origin), not $REPO; move it away or use another --dir"
    if git -C "$r" ls-remote --heads origin | grep -q .; then git -C "$r" pull -q --rebase; fi
  else
    mkdir -p "$DIR"
    git clone -q "$REPO" "$r"
  fi
}

cmd_push() {
  cmd_tar
  repo_sync
  local r=$DIR/repo id=()
  mkdir -p "$r/archives"
  cp "$ARCH/$ACTIVITY.tar.gz" "$r/archives/"
  git -C "$r" add "archives/$ACTIVITY.tar.gz"
  if git -C "$r" diff --cached --quiet; then echo "Repo already has this archive"; return 0; fi
  git -C "$r" config user.email >/dev/null || id=(-c user.name=kubesleep -c "user.email=kubesleep@$(hostname)")
  git -C "$r" ${id[@]+"${id[@]}"} commit -q -m "kubesleep: $ACTIVITY from $(hostname) at $(date -u +%FT%TZ)"
  git -C "$r" push -q origin HEAD
  echo "Pushed archives/$ACTIVITY.tar.gz to $REPO"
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
