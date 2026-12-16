# Changelog

## 0.3.0 - 2026-12-17

### Changed
- Cluster identity is the `kube-system` namespace UID, not the API server URL. Restores from another host or API endpoint now work, and two clusters with the same URL can no longer be mixed up. Folders from 0.2.0 must be restored with `--force`.
- A repeated `--shutdown` reuses the existing backup instead of refusing, so a half-failed shutdown can simply be run again.
- The Argo CD warning appears only for apps with automated sync.

### Added
- Infrastructure namespaces (CSI, CNPG operator, Argo CD, ingress, CNI, CoreDNS...) are refused without `--force`.
- `--restore NS...` restores namespaces in the order given.

### Fixed
- A failed `kubectl get` while saving now stops the command instead of writing a partial backup.
- Works on bash 4.2 (empty arrays under `set -u`).
- A namespace with no workloads no longer makes `--backup`/`--shutdown` exit silently.

### Known issues
- CNPG hibernation is not yet tested end to end.

## 0.2.0 - 2026-12-17

Renamed from k8s-ns-scale to kubesleep.

### Added
- Activities: one folder per maintenance session, holding any number of namespaces and clusters (`--activity`).
- Multiple clusters: `--context`, `--kubeconfig`, `--cluster`. Each cluster folder records its API server, and kubesleep refuses to use a folder with a different server unless `--force`.
- `--status`, `--list`, `--tar`, `--push`, `--pull`, `--import FILE`, `--help`, `--version`.
- `--wait` / `--timeout`, `--dry-run`, `--yes` (confirmation prompt otherwise), `--force`.
- CNPG clusters are hibernated on shutdown and woken up on restore.
- Warnings before a shutdown: GitOps-managed or operator-owned workloads, pods that can't be stopped, running Jobs, KEDA.
- `log.txt` in each cluster folder records every change made.
- Default state directory `/var/lib/kubesleep` (or `~/.local/state/kubesleep`).

### Changed
- Several namespaces per command.
- Restore order: CNPG, StatefulSets, Deployments, Jobs, CronJobs. Shutdown suspends CronJobs first.
- Script is now bash (was POSIX sh). Exit code 2 for usage errors.
- Backup files are `<activity>/<cluster>/<namespace>.backup`, with the same line format as before.

## 0.1.0 - 2026-12-16
- First version: `NAMESPACE --backup | --shutdown | --restore` with one backup file.
