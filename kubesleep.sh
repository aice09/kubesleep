#!/usr/bin/env bash
# kubesleep: back up, shut down (scale to zero) and restore Kubernetes namespaces,
# on one or more clusters. Needs bash 4.2+, kubectl, tar; git only for --push/--pull.
set -euo pipefail
# backups, logs and cluster files may hold hostnames and login commands: keep them private
umask 077

VERSION=0.5.0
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

Cluster setup (do this once per cluster, then use --cluster NAME everywhere):
  --add-cluster NAME    Save a cluster under a short name: its kubeconfig (--kubeconfig),
                        context (--context), optional SSH jump host (--ssh) and optional
                        login command (--login). Then runs --check.
  --clusters            List the saved clusters.
  --remove-cluster NAME Forget a saved cluster (its activities stay).
  --check               Test the connection: kubeconfig, network/firewall, SSH tunnel,
                        login, and the permissions kubesleep needs (in the NAMESPACEs
                        given, else in every namespace).

Archive commands (no cluster access):
  --list                List activities, clusters, namespaces and archives.
  --tar                 Pack the activity folder into archives/<activity>.tar.gz.
  --push                --tar, then commit and push the archive to the state repo.
  --pull                Download archives/<activity>.tar.gz from the state repo and unpack it.
  --import FILE         Unpack an archive you copied another way (scp, USB, other repo).

Options:
  --activity NAME       Activity (maintenance session) name; date patterns allowed
                        (sleep-%Y%m%d). Default for --backup and
                        --shutdown: YYYYMMDD-maintenance. Default for --restore/--status:
                        the newest activity of this cluster that has the namespace.
  --all                 With --backup/--shutdown: every namespace that has something to
                        put to sleep, except system and infrastructure namespaces.
  --exclude NS[,NS]     With --all: leave these namespaces out.
  --context CTX         kubectl context to use (default: current context).
  --kubeconfig FILE     kubeconfig to use (default: kubectl's own default).
  --cluster NAME        Which cluster: a name saved with --add-cluster (its kubeconfig,
                        context, SSH and login are used). Also the folder name for its
                        backups (default: the context name).
  --ssh USER@HOST       Reach the API server through an SSH tunnel via this host (a jump
                        host or a control-plane node). Uses your ssh keys and ~/.ssh/config.
  --login CMD           Command that logs in to the cluster (e.g. "aws sso login",
                        "kubelogin ..."). Run when the cluster says the login has expired.
  --dir DIR             Base directory (default: $KUBESLEEP_DIR, else /var/lib/kubesleep
                        if writable, else ~/.local/state/kubesleep).
  --repo URL            Git repo for archives: any git remote (GitHub, GitLab, Gitea,
                        Bitbucket, your own server), ssh (git@host:me/repo.git) or https.
                        Default: --set-repo, else $KUBESLEEP_REPO.
  --repo-branch BRANCH  Branch to push to / pull from (default: the repo's default branch).
  --repo-path DIR       Folder inside the repo (default: archives).
  --set-repo URL        Save --repo (and --repo-branch, --repo-path) as your default.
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
  kubesleep --add-cluster prod --kubeconfig ~/.kube/prod.yaml --ssh ops@bastion.example.com
  kubesleep app1 --shutdown --cluster prod

Exit codes: 0 ok, 1 error, 2 usage error.
More examples with output: EXAMPLES.md
EOF
}

# ---------- output ----------

C_RED='' C_GRN='' C_YEL='' C_BLU='' C_DIM='' C_B='' C_0=''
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
    --cluster|--remove-cluster) COMPREPLY=($(compgen -W "$(kubesleep --clusters 2>/dev/null | awk 'NR>1 {print $1}')" -- "$cur")); return ;;
    --timeout|--repo|--exclude|--ssh|--login|--add-cluster) return ;;
  esac
  if [[ $cur == -* ]]; then
    COMPREPLY=($(compgen -W "--backup --shutdown --restore --status --list --tar --push --pull --import --set-repo --repo-branch --repo-path --activity --all --exclude --context --kubeconfig --cluster --add-cluster --clusters --remove-cluster --check --ssh --login --dir --repo --wait --timeout --dry-run --yes --force --no-color --completion --help --version" -- "$cur"))
  else
    COMPREPLY=($(compgen -W "$(kubectl get namespaces -o name 2>/dev/null | cut -d/ -f2)" -- "$cur"))
  fi
}
complete -F _kubesleep kubesleep kubesleep.sh
EOF
}

# ---------- arguments ----------

CMD='' ACTIVITY='' CONTEXT='' KCFG='' CLUSTER='' IMPORT_FILE='' EXCLUDE='' SSH_TARGET='' LOGIN_CMD='' NEW_CLUSTER=''
DIR=${KUBESLEEP_DIR:-} REPO='' REPO_BRANCH='' REPO_PATH=''
WAIT=0 TIMEOUT=300 DRY=0 FORCE=0 YES=0 ALL=0 NOCOLOR=0
NAMESPACES=()

set_cmd() { [[ -z $CMD ]] || usage_err "one command at a time (--$CMD and --$1)"; CMD=$1; }

while (($#)); do
  case $1 in
    --backup|--shutdown|--restore|--status|--list|--tar|--push|--pull) set_cmd "${1#--}" ;;
    --import) need "$@"; set_cmd import; IMPORT_FILE=$2; shift ;;
    --add-cluster) need "$@"; set_cmd add-cluster; NEW_CLUSTER=$2; shift ;;
    --remove-cluster) need "$@"; set_cmd remove-cluster; NEW_CLUSTER=$2; shift ;;
    --clusters) set_cmd clusters ;;
    --check) set_cmd check ;;
    --ssh) need "$@"; SSH_TARGET=$2; shift ;;
    --login) need "$@"; LOGIN_CMD=$2; shift ;;
    --activity) need "$@"; ACTIVITY=$2; shift ;;
    --context) need "$@"; CONTEXT=$2; shift ;;
    --kubeconfig) need "$@"; KCFG=$2; shift ;;
    --cluster) need "$@"; CLUSTER=$2; shift ;;
    --dir) need "$@"; DIR=$2; shift ;;
    --repo) need "$@"; REPO=$2; shift ;;
    --repo-branch) need "$@"; REPO_BRANCH=$2; shift ;;
    --repo-path) need "$@"; REPO_PATH=$2; shift ;;
    --set-repo) need "$@"; set_cmd set-repo; REPO=$2; shift ;;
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
# --activity may hold date patterns, e.g. sched-%Y%m%d-%H%M (used by the Helm chart's CronJobs)
[[ $ACTIVITY != *%* ]] || ACTIVITY=$(date +"$ACTIVITY")
[[ -z $ACTIVITY ]] || safe_name "$ACTIVITY" || usage_err "bad --activity name: $ACTIVITY (letters, digits, . _ @ -)"
[[ -z $CLUSTER ]] || safe_name "$CLUSTER" || usage_err "bad --cluster name: $CLUSTER (letters, digits, . _ @ -)"
valid_branch() { [[ -z $1 || $1 =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]]; }
valid_repo_path() { [[ -z $1 || ( $1 =~ ^[A-Za-z0-9._/-]+$ && $1 != *..* && $1 != /* ) ]]; }
valid_ssh() { [[ -z $1 || $1 =~ ^[A-Za-z0-9._@-]+$ ]]; }
valid_branch "$REPO_BRANCH" || usage_err "bad --repo-branch: $REPO_BRANCH"
valid_repo_path "$REPO_PATH" || usage_err "bad --repo-path: $REPO_PATH (a relative folder)"
[[ -z $NEW_CLUSTER ]] || safe_name "$NEW_CLUSTER" || usage_err "bad cluster name: $NEW_CLUSTER (letters, digits, . _ @ -)"
valid_ssh "$SSH_TARGET" || usage_err "bad --ssh target: $SSH_TARGET (use user@host, or a Host alias from ~/.ssh/config)"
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

KC_EXTRA=()
kc() { kubectl ${CONTEXT:+--context "$CONTEXT"} ${KCFG:+--kubeconfig "$KCFG"} ${KC_EXTRA[@]+"${KC_EXTRA[@]}"} "$@"; }

# Things to undo when the script exits (temp files, the SSH tunnel).
CLEANUP=()
cleanup_all() { local c; for c in ${CLEANUP[@]+"${CLEANUP[@]}"}; do eval "$c" || true; done; }
trap cleanup_all EXIT
CLUSTERS_DIR=$DIR/clusters

# Repo settings: command line, then --set-repo file, then environment.
load_repo_conf() {
  local key val
  if [[ -f $DIR/repo.conf ]]; then
    while IFS='=' read -r key val; do
      case $key in
        url) [[ -n $REPO ]] || REPO=$val ;;
        branch) [[ -n $REPO_BRANCH ]] || REPO_BRANCH=$val ;;
        path) [[ -n $REPO_PATH ]] || REPO_PATH=$val ;;
      esac
    done <"$DIR/repo.conf"
  fi
  REPO=${REPO:-${KUBESLEEP_REPO:-}} REPO_PATH=${REPO_PATH:-archives}
  valid_branch "$REPO_BRANCH" || die "$DIR/repo.conf: bad branch: $REPO_BRANCH"
  valid_repo_path "$REPO_PATH" || die "$DIR/repo.conf: bad path: $REPO_PATH (a relative folder)"
}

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
# KEDA objects are unpaused before workloads are scaled: paused-replicas would hold them at 0
RESTORE_ORDER="CNPGCluster CNPGPooler ScaledObject ScaledJob StatefulSet Deployment Job CronJob CNPGScheduledBackup"

kind_available() { [[ -n ${AVAILABLE[$1]:-} ]]; }

# ---------- cluster identity ----------

# A cluster saved with --add-cluster: fill in what the command line did not give.
load_cluster_conf() {
  local f=$CLUSTERS_DIR/$CLUSTER.conf key val
  [[ -n $CLUSTER && -f $f ]] || return 0
  while IFS='=' read -r key val; do
    case $key in
      kubeconfig) [[ -n $KCFG ]] || KCFG=$val ;;
      context) [[ -n $CONTEXT ]] || CONTEXT=$val ;;
      ssh) [[ -n $SSH_TARGET ]] || SSH_TARGET=$val ;;
      login) [[ -n $LOGIN_CMD ]] || LOGIN_CMD=$val ;;
    esac
  done <"$f"
  valid_ssh "$SSH_TARGET" || die "$f: bad ssh target: $SSH_TARGET"
  [[ -z $KCFG || -f $KCFG ]] || die "cluster $CLUSTER: kubeconfig $KCFG not found (copy it there, or --add-cluster $CLUSTER --force with the new path)"
}

# Prints a message (and succeeds) when the kubeconfig exists but this user cannot read it.
unreadable_kubeconfig() {
  local f=${KCFG:-${KUBECONFIG:-}}
  f=${f%%:*}; f=${f:-$HOME/.kube/config}
  # a folder we cannot enter hides the file, so it looks missing rather than unreadable
  [[ ( -e $f && ! -r $f ) || ( -d ${f%/*} && ! -x ${f%/*} ) ]] || return 1
  echo "cannot read $f as user $(id -u) (file permissions). In a container, run it as your own user: Docker --user \$(id -u):\$(id -g), rootless Podman --userns=keep-id"
}

# Explain a kubectl connection error in plain words.
diagnose() {
  case $1 in
    *Unauthorized*|*"must be logged in"*|*"Please enter Username"*|*"provide credentials"*|*expired*|*"exec plugin"*|*"getting credentials"*|*"executable"*not*found*)
      echo "Login problem: the credentials in the kubeconfig were refused or have expired.${LOGIN_CMD:+ The login command '$LOGIN_CMD' did not fix it.}
Log in again (e.g. aws sso login / gcloud auth login / az login / kubelogin), or save a login
command for this cluster: kubesleep --add-cluster NAME ... --login \"<command>\"" ;;
    *Forbidden*|*forbidden*)
      echo "Permission problem: you are logged in, but this user may not do that. Run 'kubesleep --check' to see which permissions are missing." ;;
    *x509*|*certificate*)
      echo "TLS problem: the API server certificate does not match the address used. Through an SSH tunnel kubesleep sets the right name itself; otherwise check the server: line of the kubeconfig." ;;
    *"connection refused"*|*"i/o timeout"*|*"no route to host"*|*"dial tcp"*|*"TLS handshake timeout"*|*"Unable to connect"*|*"no such host"*)
      echo "Network problem: this machine cannot reach the API server.
- Is it on another network or region? Open the firewall for TCP $API_HOST:$API_PORT from here, use the VPN,
  or go through SSH: kubesleep --add-cluster NAME --kubeconfig FILE --ssh user@jump-host
- Or run kubesleep on a host next to the cluster (see README: Where to run it)." ;;
    *) echo "kubectl said: $1" ;;
  esac
}

# Parse host and port of the API server from the kubeconfig.
api_endpoint() {
  local hp
  SERVER=$(kc config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)
  if [[ -z $SERVER && -n ${KUBERNETES_SERVICE_HOST:-} ]]; then SERVER=https://$KUBERNETES_SERVICE_HOST:${KUBERNETES_SERVICE_PORT:-443}; fi
  hp=${SERVER#*://}; hp=${hp%%/*}
  API_HOST=${hp%:*} API_PORT=443
  [[ $hp == *:* ]] && API_PORT=${hp##*:}
  return 0
}

open_tunnel() {
  [[ -n $SSH_TARGET && ${#KC_EXTRA[@]} == 0 ]] || return 0
  local lport sock
  command -v ssh >/dev/null || die "--ssh needs the ssh client"
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    lport=$((20000 + RANDOM % 20000))
    (exec 3<>"/dev/tcp/127.0.0.1/$lport") 2>/dev/null || break
  done
  sock=$(mktemp -u "${TMPDIR:-/tmp}/kubesleep-ssh.XXXXXX")
  if ! ssh -f -N -M -S "$sock" -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ConnectTimeout=15 \
       -L "127.0.0.1:$lport:$API_HOST:$API_PORT" "$SSH_TARGET"; then
    die "SSH tunnel to $SSH_TARGET failed. Check that 'ssh $SSH_TARGET' works from here (keys, ~/.ssh/config,
firewall to port 22), and that $SSH_TARGET can reach $API_HOST:$API_PORT."
  fi
  CLEANUP+=("$(printf 'ssh -S %q -O exit %q' "$sock" "$SSH_TARGET") 2>/dev/null")
  # keep TLS checking: the certificate is for the real API address, not 127.0.0.1
  KC_EXTRA=(--server "https://127.0.0.1:$lport" --tls-server-name "$API_HOST")
  TUNNEL="via $SSH_TARGET (127.0.0.1:$lport → $API_HOST:$API_PORT)"
}

# Connect (tunnel, login) and read the cluster ID. Sets CTX_NAME SERVER CLUSTER_ID.
connect() {
  local ctx out
  load_cluster_conf
  ctx=${CONTEXT:-$(kc config current-context 2>/dev/null || true)}
  if [[ -z $ctx ]]; then
    [[ -n ${KUBERNETES_SERVICE_HOST:-} ]] || die "$(unreadable_kubeconfig || echo "no kubectl context: set one, pass --context, or use --cluster NAME (see --add-cluster)")"
    ctx=in-cluster   # running in a pod: kubectl uses the pod's service account
  fi
  CTX_NAME=$ctx
  api_endpoint
  open_tunnel
  # the kube-system UID is the same from every machine and unique per cluster; the URL is not
  if ! out=$(kc get namespace kube-system -o jsonpath='{.metadata.uid}' 2>&1 </dev/null); then
    if [[ -n $LOGIN_CMD && $(diagnose "$out") == Login* ]]; then
      info "Login expired; running: $LOGIN_CMD"
      bash -c "$LOGIN_CMD" || die "login command failed: $LOGIN_CMD"
      out=$(kc get namespace kube-system -o jsonpath='{.metadata.uid}' 2>&1 </dev/null) || die "cannot reach cluster ${CLUSTER:-$ctx} ($SERVER):
$(diagnose "$out")"
    else
      die "cannot reach cluster ${CLUSTER:-$ctx} ($SERVER):
$(diagnose "$out")"
    fi
  fi
  CLUSTER_ID=$out
}

resolve_cluster() {
  local k
  connect
  [[ -n $CLUSTER ]] || CLUSTER=$(printf '%s' "$CTX_NAME" | tr -c 'A-Za-z0-9._@-' '_')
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
    # name/owner-kind: a CNPG Pooler's Deployment belongs to the Pooler, which kubesleep scales itself
    kc -n "$ns" get "${RES[$k]}" -o jsonpath="{range .items[*]}{.metadata.name}/{.metadata.ownerReferences[0].kind}{\" \"}${FIELD[$k]}{\"\\n\"}{end}" \
      | awk -v k="$k" -v d="${UNSET[$k]}" 'NF { split($1, a, "/"); if (a[2] == "Pooler") next; print k, a[1], (NF < 2 ? d : $2) }' || return 1
  done
}

live_value() { # kind name -> value, "missing" (not found) or "error" (could not read)
  local v
  v=$(kc -n "$NS" get "${RES[$1]}" "$2" --ignore-not-found -o jsonpath="{.metadata.name}{\" \"}${FIELD[$1]}" 2>/dev/null) || { echo error; return; }
  [[ -n $v ]] || { echo missing; return; }
  v=${v#"$2"}; v=${v# }
  echo "${v:-${UNSET[$1]}}"
}

# A backup file can come from another machine (--import, --pull): check every line before use.
check_backup() { # file
  local kind name value extra
  while read -r kind name value extra; do
    [[ -z $kind || $kind == \#* ]] && continue
    [[ -n ${RES[$kind]:-} ]] || die "$1: kind $kind is unknown to this kubesleep (made by a newer version?)"
    if ! [[ $name =~ ^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$ && -z $extra ]] || ! valid_value "$kind" "$value"; then
      die "$1: bad line: $kind $name $value $extra"
    fi
  done <"$1"
}

# True when a snapshot has objects and every one is at its sleep value.
all_asleep() { # snapshot-text
  local kind name value n=0
  while read -r kind name value; do
    # a finished Job is never suspended, and is not "awake" either
    [[ -z $kind || $kind == \#* || $kind == Job ]] && continue
    [[ $value == "${ASLEEP[$kind]}" ]] || return 1
    n=$((n + 1))
  done <<<"$1"
  ((n > 0))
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
  # only kubectl's error text is wanted (shown on failure), not its normal output
  # shellcheck disable=SC2069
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
      [[ $live == error ]] && { echo "$k $name error ${ASLEEP[$k]}"; continue; }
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
    if [[ $from == error ]]; then failline "$kind/$name: could not read it (connection or permission?)"; FAILED=$((FAILED + 1)); continue; fi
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
  out=$(kc -n "$ns" get deployments,statefulsets -o jsonpath='{range .items[*]}{.kind}/{.metadata.name} {.metadata.labels.kustomize\.toolkit\.fluxcd\.io/name}{.metadata.labels.helm\.toolkit\.fluxcd\.io/name}{"\n"}{end}' | awk 'NF==2 {print "    " $1 "  (Flux: " $2 ")"}') || die "cannot read $ns (permission?)"
  [[ -z $out ]] || warn "$ns: managed by Flux. Suspend the Kustomization/HelmRelease first or it may scale back up:
$out"
  # CNPG Poolers own their Deployment; kubesleep scales the Pooler itself
  out=$(kc -n "$ns" get deployments,statefulsets -o jsonpath='{range .items[*]}{.kind}/{.metadata.name} {.metadata.ownerReferences[0].kind}{"\n"}{end}' | awk 'NF==2 && $2 != "Pooler" {print "    " $1 "  (owner: " $2 ")"}') || die "cannot read $ns (permission?)"
  [[ -z $out ]] || warn "$ns: owned by an operator kubesleep does not know, which may undo the scale:
$out"
  out=$(kc -n "$ns" get pods --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.ownerReferences[0].kind}{"\n"}{end}' \
    | awk '$2 !~ /^(ReplicaSet|StatefulSet|Job|DaemonSet|Node|Cluster)$/ {print "    pod/" $1 "  (owner: " ($2 == "" ? "none" : $2) ")"}') || die "cannot read $ns (permission?)"
  [[ -z $out ]] || warn "$ns: pods kubesleep cannot stop (they keep running):
$out"
  out=$(kc -n "$ns" get jobs -o jsonpath='{range .items[*]}{.metadata.name} {.status.active}{"\n"}{end}' | awk '$2>0 {print "    job/" $1}') || die "cannot read $ns (permission?)"
  [[ -z $out ]] || warn "$ns: running Jobs will be suspended; their pods stop and the Job starts over on restore. Better: let them finish first.
$out"
}

# ---------- waiting ----------

wait_down() {
  local end=$((SECONDS + TIMEOUT)) n out
  while :; do
    out=$(kc -n "$NS" get pods --field-selector=status.phase!=Succeeded,status.phase!=Failed \
          -o jsonpath='{range .items[*]}{.metadata.ownerReferences[0].kind}{"\n"}{end}') || { warn "$NS: could not list pods"; return 1; }
    n=$(grep -cE '^(ReplicaSet|StatefulSet|Cluster)$' <<<"$out" || true)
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
  local ns infra snap ex=",${EXCLUDE},"
  info "Looking for namespaces to put to sleep…"
  for ns in $(kc get namespaces -o jsonpath='{.items[*].metadata.name}'); do
    [[ $SYSTEM_NS == *" $ns "* ]] && continue
    if [[ $ex == *",$ns,"* ]]; then info "  - $ns: excluded"; continue; fi
    infra=$(infra_of "$ns") || { warn "$ns: cannot read it, skipped"; continue; }
    if [[ -n $infra ]]; then info "  - $ns: infrastructure ($infra), skipped"; continue; fi
    NS=$ns
    snap=$(snapshot "$ns") || { warn "$ns: could not read its state, skipped"; continue; }
    [[ $(grep -vc '^#' <<<"$snap") -gt 0 ]] || continue
    if all_asleep "$snap"; then info "  - $ns: already asleep, skipped"; continue; fi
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

  local f infra fresh added
  declare -A SNAP=() PLAN=()
  CHANGED=0 FAILED=0
  # read and validate everything before changing anything
  for NS in "${NAMESPACES[@]}"; do
    f=$CDIR/$NS.backup
    case $CMD in
      backup|shutdown)
        kc get namespace "$NS" >/dev/null 2>&1 || die "namespace $NS not found on $CLUSTER"
        [[ $SYSTEM_NS != *" $NS "* ]] || ((FORCE)) || die "$NS is a system namespace; use --force if you really mean it"
        infra=$(infra_of "$NS") || die "cannot read workloads in $NS (permission?)"
        if [[ -n $infra ]]; then
          ((FORCE)) || die "$NS runs cluster infrastructure ($infra). Sleeping it can break storage, networking,
operators or the restore itself. Leave it running, or pass --force if you are sure."
          warn "$NS runs cluster infrastructure ($infra) (--force given)"
        fi
        if [[ -e $f && $CMD == backup ]] && ! ((FORCE)); then die "$f already exists; use --force to overwrite"; fi
        if [[ $CMD == shutdown && -f $f ]]; then
          # a re-run (e.g. after a half-failed shutdown) must keep the first, real counts
          check_backup "$f"
          SNAP[$NS]=$(cat "$f")
          fresh=$(snapshot "$NS") || die "could not read the state of $NS; nothing changed"
          added=$(comm -13 <(awk '!/^#/ && NF {print $1 "/" $2}' "$f" | sort) <(awk '!/^#/ && NF {print $1 "/" $2}' <<<"$fresh" | sort))
          [[ -z $added ]] || warn "$NS: created after the first shutdown, not in the backup, left as they are:
$(sed 's/^/    /' <<<"$added")"
        else
          SNAP[$NS]=$(snapshot "$NS") || die "could not read the state of $NS; nothing changed"
          if all_asleep "${SNAP[$NS]}"; then
            if [[ $CMD == backup ]]; then warn "$NS looks asleep already: this backup saves the sleeping state"
            elif ! ((FORCE)); then die "$NS is already asleep. A new backup would save the sleeping state, and --restore would keep it asleep.
Wake it from the activity that put it to sleep (see --list), or pass --force to save it anyway."; fi
          fi
        fi
        preflight "$NS" ;;
      *) [[ -f $f ]] || die "no backup for $NS in $CDIR"
         check_backup "$f" ;;
    esac
  done

  case $CMD in
    backup)
      write_meta
      for NS in "${NAMESPACES[@]}"; do
        if ((DRY)); then head1 "$NS"; { grep -v '^#' <<<"${SNAP[$NS]}" || info "(nothing to save)"; } | sed 's/^/  /'; continue; fi
        { printf '%s\n' "${SNAP[$NS]}" >"$CDIR/$NS.backup.tmp" && mv "$CDIR/$NS.backup.tmp" "$CDIR/$NS.backup"; } \
          || die "could not write $CDIR/$NS.backup (disk full or read-only?); $NS was not changed"
        okline "$NS: $(grep -vc '^#' "$CDIR/$NS.backup") objects saved"
      done ;;
    shutdown)
      local tmp total=0 n
      tmp=$(mktemp); CLEANUP+=("rm -f $(printf %q "$tmp")")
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
          { printf '%s\n' "${SNAP[$NS]}" >"$CDIR/$NS.backup.tmp" && mv "$CDIR/$NS.backup.tmp" "$CDIR/$NS.backup"; } \
          || die "could not write $CDIR/$NS.backup (disk full or read-only?); $NS was not changed"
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
          elif [[ $live == error ]]; then state=ERROR col=$C_RED; bad=$((bad + 1))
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
{ tar -C "$ACT_ROOT" -czf "$ARCH/$ACTIVITY.tar.gz.tmp" "$ACTIVITY" && mv "$ARCH/$ACTIVITY.tar.gz.tmp" "$ARCH/$ACTIVITY.tar.gz"; } \
    || die "could not write $ARCH/$ACTIVITY.tar.gz"
  okline "archive: $ARCH/$ACTIVITY.tar.gz"
}

# Archives come from other machines: accept only one safe top folder with plain files.
cmd_import() {
  local file=$1 list vlist top
  [[ -f $file ]] || die "file not found: $file"
  list=$(tar -tzf "$file") || die "not a .tar.gz archive: $file"
  top=${list%%/*}
  safe_name "$top" || die "unexpected archive layout (top folder '$top')"
  if grep -qvE "^$top(/[A-Za-z0-9._@-]+)*/?$" <<<"$list" || grep -qE '(^|/)\.\.?(/|$)' <<<"$list"; then
    die "archive has unexpected paths; refusing to unpack"
  fi
  vlist=$(tar -tvzf "$file") || die "not a .tar.gz archive: $file"
  ! grep -q '^[^-d]' <<<"$vlist" || die "archive contains links or special files; refusing to unpack"
  if [[ -e $ACT_ROOT/$top ]] && ! ((FORCE)); then die "activity $top already exists in $ACT_ROOT; use --force to overwrite"; fi
  mkdir -p "$ACT_ROOT"
  tar -C "$ACT_ROOT" --no-same-owner --no-same-permissions -xzf "$file"
  okline "imported activity $top -> $ACT_ROOT/$top"
}

repo_sync() {
  load_repo_conf
  [[ -n $REPO ]] || usage_err "no repo: pass --repo URL, save one with --set-repo URL, or set KUBESLEEP_REPO"
  command -v git >/dev/null || die "--push/--pull need git"
  # one clone per repo URL, so switching repos never mixes them up
  local r
  r=$DIR/repos/$(printf '%s' "$REPO" | tr -c 'A-Za-z0-9._-' '_')
  REPO_DIR=$r
  if [[ ! -d $r/.git ]]; then
    mkdir -p "$DIR/repos"
    git -c init.defaultBranch=main -c advice.defaultBranchName=false clone -q "$REPO" "$r" \
      2> >(grep -vE 'cloned an empty repository|remote HEAD refers to nonexistent ref' >&2) \
      || die "could not clone $REPO. Check the URL and your access (ssh key or https token / credential helper)."
  fi
  if [[ -n $REPO_BRANCH ]]; then
    if git -C "$r" ls-remote --exit-code --heads origin "$REPO_BRANCH" >/dev/null; then
      git -C "$r" fetch -q origin "$REPO_BRANCH" && git -C "$r" checkout -q -B "$REPO_BRANCH" "origin/$REPO_BRANCH"
    else
      git -C "$r" checkout -q -B "$REPO_BRANCH"   # new branch, created on push
    fi
  elif [[ -n $(git -C "$r" ls-remote --heads origin) ]]; then
    git -C "$r" pull -q --rebase
  fi
}

cmd_push() {
  cmd_tar
  repo_sync
  local r=$REPO_DIR id=()
  mkdir -p "$r/$REPO_PATH"
  cp "$ARCH/$ACTIVITY.tar.gz" "$r/$REPO_PATH/"
  git -C "$r" add "$REPO_PATH/$ACTIVITY.tar.gz"
  if git -C "$r" diff --cached --quiet; then okline "repo already has this archive"; return 0; fi
  git -C "$r" config user.email >/dev/null || id=(-c user.name=kubesleep -c "user.email=kubesleep@$(hostname)")
  git -C "$r" ${id[@]+"${id[@]}"} commit -q -m "kubesleep: $ACTIVITY from $(hostname) at $(date -u +%FT%TZ)"
  git -C "$r" push -q origin "HEAD${REPO_BRANCH:+:refs/heads/$REPO_BRANCH}" \
    || die "push to $REPO failed. Check write access (ssh key / token) and branch protection."
  okline "pushed $REPO_PATH/$ACTIVITY.tar.gz to $REPO${REPO_BRANCH:+ (branch $REPO_BRANCH)}"
}

cmd_pull() {
  repo_sync
  local f=$REPO_DIR/$REPO_PATH/$ACTIVITY.tar.gz
  [[ -f $f ]] || die "no $REPO_PATH/$ACTIVITY.tar.gz in $REPO${REPO_BRANCH:+ (branch $REPO_BRANCH)}"
  cmd_import "$f"
}

cmd_set_repo() {
  mkdir -p "$DIR"
  { echo "url=$REPO"; echo "branch=$REPO_BRANCH"; echo "path=${REPO_PATH:-archives}"; } >"$DIR/repo.conf"
  okline "default repo: $REPO${REPO_BRANCH:+ · branch $REPO_BRANCH} · folder ${REPO_PATH:-archives}"
  info "check access with: git ls-remote $REPO"
}

# ---------- cluster setup commands ----------

cmd_add_cluster() {
  local f=$CLUSTERS_DIR/$NEW_CLUSTER.conf
  [[ ! -e $f ]] || ((FORCE)) || die "cluster $NEW_CLUSTER is already saved; use --force to replace it"
  if [[ -n $KCFG ]]; then
    [[ -f $KCFG ]] || die "kubeconfig not found: $KCFG"
    KCFG=$(cd "$(dirname "$KCFG")" && pwd)/$(basename "$KCFG")
  fi
  if [[ -n $CONTEXT ]]; then
    kc config get-contexts -o name | grep -qx "$CONTEXT" || die "context $CONTEXT is not in ${KCFG:-your kubeconfig}. Contexts there: $(kc config get-contexts -o name | paste -sd' ' -)"
  else
    CONTEXT=$(kc config current-context 2>/dev/null) || die "${KCFG:-your kubeconfig} has no current context; pass --context"
  fi
  mkdir -p "$CLUSTERS_DIR"
  # only the path to the kubeconfig is stored, never the credentials themselves
  { echo "# kubesleep cluster $NEW_CLUSTER, saved $(date -u +%FT%TZ)"
    echo "kubeconfig=$KCFG"; echo "context=$CONTEXT"
    echo "ssh=$SSH_TARGET"; echo "login=$LOGIN_CMD"; } >"$f.tmp"
  mv "$f.tmp" "$f"
  okline "saved cluster ${C_B}$NEW_CLUSTER${C_0}: context $CONTEXT${KCFG:+, kubeconfig $KCFG}${SSH_TARGET:+, via ssh $SSH_TARGET}${LOGIN_CMD:+, login: $LOGIN_CMD}"
  CLUSTER=$NEW_CLUSTER
  cmd_check
  echo
  info "Use it with: kubesleep NAMESPACE --shutdown --cluster $NEW_CLUSTER"
}

cmd_clusters() {
  local f n key val kc_ ctx ssh login
  printf '%-16s %-34s %-22s %-36s %s\n' NAME CONTEXT SSH KUBECONFIG LOGIN
  for f in "$CLUSTERS_DIR"/*.conf; do
    [[ -f $f ]] || continue
    n=$(basename "$f" .conf) kc_=- ctx=- ssh=- login=-
    while IFS='=' read -r key val; do
      case $key in kubeconfig) kc_=${val:--} ;; context) ctx=${val:--} ;; ssh) ssh=${val:--} ;; login) login=${val:--} ;; esac
    done <"$f"
    printf '%-16s %-34s %-22s %-36s %s\n' "$n" "$ctx" "$ssh" "$kc_" "$login"
  done
}

cmd_remove_cluster() {
  local f=$CLUSTERS_DIR/$NEW_CLUSTER.conf
  [[ -f $f ]] || die "no saved cluster $NEW_CLUSTER (see --clusters)"
  rm -f "$f"
  okline "forgot cluster $NEW_CLUSTER (its activities and backups are kept)"
}

cmd_check() {
  local bad=0 out v r what
  head1 "Checking cluster ${CLUSTER:-${CONTEXT:-(current context)}}"
  load_cluster_conf
  v=$(kubectl version --client -o yaml 2>/dev/null | sed -n 's/^ *gitVersion: //p' | head -1) || true
  [[ -n $v ]] && okline "kubectl $v" || { failline "kubectl not found"; return 1; }
  CTX_NAME=${CONTEXT:-$(kc config current-context 2>/dev/null || true)}
  if [[ -n $CTX_NAME ]]; then okline "kubeconfig ${KCFG:-default} · context $CTX_NAME"
  elif [[ -n ${KUBERNETES_SERVICE_HOST:-} ]]; then okline "running in a pod (service account)"; CTX_NAME=in-cluster
  else failline "$(unreadable_kubeconfig || echo "no context in ${KCFG:-the kubeconfig}: pass --context, or --kubeconfig with the file you copied")"; return 1; fi
  api_endpoint
  if [[ -n $SSH_TARGET ]]; then
    open_tunnel
    okline "SSH tunnel $TUNNEL"
  elif timeout 5 bash -c "exec 3<>/dev/tcp/$API_HOST/$API_PORT" 2>/dev/null; then
    okline "API server reachable: $API_HOST:$API_PORT"
  else
    failline "cannot open TCP $API_HOST:$API_PORT from here (firewall, VPN, other region?)"
    info "    open the port from this machine, or use --ssh user@jump-host, or run kubesleep next to the cluster"
    return 1
  fi
  if out=$(kc get namespace kube-system -o jsonpath='{.metadata.uid}' 2>&1 </dev/null); then
    who=$(kc auth whoami -o jsonpath='{.status.userInfo.username}' 2>/dev/null || true)
    okline "logged in${who:+ as $who} · cluster ID $out"
  else
    failline "$(diagnose "$out")"; return 1
  fi
  declare -gA AVAILABLE=()
  local apis k; apis=$(kc api-resources -o name 2>/dev/null || true)
  for k in "${!RES[@]}"; do grep -qx "${RES[$k]}" <<<"$apis" && AVAILABLE[$k]=1 || true; done
  if r=$(kc auth can-i list namespaces 2>/dev/null) && [[ $r == yes* ]]; then okline "may list namespaces"
  else failline "may not list namespaces"; bad=1; fi
  # rights may be per namespace (RoleBindings): test in the namespaces given, else everywhere
  local scope where scopes=(-A)
  ((${#NAMESPACES[@]})) && scopes=("${NAMESPACES[@]}")
  for scope in "${scopes[@]}"; do
    for what in "list pods" "watch deployments.apps" "update deployments.apps --subresource=scale" \
                "watch statefulsets.apps" "update statefulsets.apps --subresource=scale" "patch cronjobs.batch" "patch jobs.batch" \
                ${AVAILABLE[CNPGCluster]:+"patch clusters.postgresql.cnpg.io" "watch clusters.postgresql.cnpg.io" "patch poolers.postgresql.cnpg.io" "patch scheduledbackups.postgresql.cnpg.io"} \
                ${AVAILABLE[ScaledObject]:+"patch scaledobjects.keda.sh" "patch scaledjobs.keda.sh"}; do
      # shellcheck disable=SC2086
      if [[ $scope == -A ]]; then r=$(kc auth can-i $what -A 2>/dev/null) || true; else r=$(kc auth can-i $what -n "$scope" 2>/dev/null) || true; fi
      where="in $scope"; [[ $scope != -A ]] || where="in every namespace"
      if [[ $r == yes* ]]; then okline "may ${what/ --subresource=scale/ (scale)} $where"
      else failline "may not ${what/ --subresource=scale/ (scale)} $where"; bad=1; fi
    done
  done
  if ((bad)); then echo "${C_YEL}⚠ some permissions are missing: kubesleep will fail on those objects${C_0}"; return 1; fi
  echo "${C_GRN}${C_B}✔ ready to use${C_0}"
}

case $CMD in
  add-cluster) cmd_add_cluster ;;
  clusters) cmd_clusters ;;
  set-repo) cmd_set_repo ;;
  remove-cluster) cmd_remove_cluster ;;
  check) cmd_check ;;
  backup|shutdown|restore|status) cmd_cluster ;;
  list) cmd_list ;;
  tar) need_activity; cmd_tar ;;
  push) need_activity; cmd_push ;;
  pull) need_activity; cmd_pull ;;
  import) cmd_import "$IMPORT_FILE" ;;
esac
