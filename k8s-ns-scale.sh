#!/bin/sh
# Back up, shut down (scale to zero) and restore the workloads of one namespace.
# Needs only kubectl (no jq). See README.md.
set -eu

usage() {
  cat <<'EOF'
Usage: k8s-ns-scale.sh <namespace> <command> [backup-file]

Commands:
  --backup     Save replica counts (Deployments, StatefulSets) and suspend
               state (CronJobs, Jobs) to the backup file. Changes nothing.
  --shutdown   Back up, then scale Deployments/StatefulSets to 0 and
               suspend CronJobs and running Jobs.
  --restore    Put back the replica counts and suspend state from the file.

Default backup file: ./<namespace>-backup.txt
A --shutdown refuses to overwrite an existing backup file, so a second
shutdown can never replace the real counts with zeros.
EOF
  exit "${1:-1}"
}

[ $# -ge 2 ] || usage
NS=$1 CMD=$2 FILE=${3:-./$1-backup.txt}
K="kubectl -n $NS"

backup() {
  tmp=$FILE.tmp
  {
    echo "# k8s-ns-scale backup of namespace $NS, $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "# kind name value"
    $K get deployments,statefulsets -o jsonpath='{range .items[*]}{.kind} {.metadata.name} {.spec.replicas}{"\n"}{end}'
    # suspend is unset (= false) on most objects
    $K get cronjobs,jobs -o jsonpath='{range .items[*]}{.kind} {.metadata.name} {.spec.suspend}{"\n"}{end}' \
      | awk 'NF==2 {print $0 " false"; next} {print}'
  } > "$tmp"
  mv "$tmp" "$FILE"
  echo "Backup written: $FILE ($(grep -vc '^#' "$FILE") objects)"
}

shutdown() {
  if [ -e "$FILE" ]; then
    echo "Refusing: $FILE already exists. Restore first or remove/rename it." >&2
    exit 1
  fi
  backup
  grep -v '^#' "$FILE" | while read -r kind name value; do
    case $kind in
      Deployment|StatefulSet) [ "$value" = 0 ] || $K scale "$kind/$name" --replicas=0 ;;
      CronJob) $K patch cronjob "$name" --type=merge -p '{"spec":{"suspend":true}}' ;;
      # finished Jobs have nothing to stop; suspending a running Job deletes its pods
      Job) $K get job "$name" -o jsonpath='{.status.active}' | grep -q '[1-9]' \
             && $K patch job "$name" --type=merge -p '{"spec":{"suspend":true}}' || true ;;
    esac
  done
  echo "Namespace $NS shut down. Restore with: $0 $NS --restore $FILE"
}

restore() {
  [ -f "$FILE" ] || { echo "Backup file not found: $FILE" >&2; exit 1; }
  rc=0
  # read from the file, not a pipe, so a failure can set rc
  while read -r kind name value; do
    case $kind in '#'*|'') continue ;; esac
    case $kind in
      Deployment|StatefulSet) $K scale "$kind/$name" --replicas="$value" || rc=1 ;;
      CronJob|Job)
        case $value in true|false) ;; *) echo "Bad value for $kind/$name: $value" >&2; rc=1; continue ;; esac
        # a Job that was deleted or finished meanwhile is not an error
        if $K get "$kind/$name" >/dev/null 2>&1; then
          $K patch "$kind/$name" --type=merge -p "{\"spec\":{\"suspend\":$value}}" || rc=1
        else
          echo "Skipped $kind/$name: no longer exists"
        fi ;;
      *) echo "Unknown kind in backup: $kind" >&2; rc=1 ;;
    esac
  done < "$FILE"
  [ $rc = 0 ] && echo "Namespace $NS restored from $FILE" || echo "Restore finished with errors (see above)" >&2
  return $rc
}

case $CMD in
  --backup) backup ;;
  --shutdown) shutdown ;;
  --restore) restore ;;
  -h|--help) usage 0 ;;
  *) usage ;;
esac
