# Changelog

## 0.5.0 - 2026-12-18

### Added
- Named clusters: `--add-cluster NAME` saves a kubeconfig path, context, optional SSH jump host and login command, then checks them. Also `--clusters`, `--remove-cluster`, and `--cluster NAME` to use one.
- `--check` tests kubectl, the kubeconfig, network reach to the API server, the SSH tunnel, the login and every permission kubesleep needs, with a fix for each failure.
- `--ssh USER@HOST` reaches an API server through an SSH tunnel, opened and closed by kubesleep, with TLS still checked against the real server name.
- `--login CMD` runs when the cluster refuses an expired login, then retries.
- Connection errors are explained: network or firewall, login, TLS, permissions.
- Git options: `--repo-branch`, `--repo-path`, and `--set-repo` to save a default repo. Works with any Git server over SSH or HTTPS.
- `--activity` accepts date patterns (`sleep-%Y%m%d`).
- In-cluster mode, using the pod's service account.
- Docker image (Alpine, kubectl checked by SHA-256, non-root) and a Helm chart that sleeps and wakes namespaces on a schedule, with least-privilege RBAC.
- Documentation site (MkDocs) on GitHub Pages, and SECURITY.md.
- CI: shellcheck, helm lint, mkdocs, Trivy (repo, Dockerfile, chart, secrets, image), CodeQL for workflows, and an end-to-end test on kind with CNPG, KEDA, metrics-server and the Helm chart. Dependabot for actions, the base image and docs tools. Release workflow publishes the image and chart to ghcr.io.

### Security
- Backup files from `--import` or `--pull` are checked line by line: a known kind, a valid Kubernetes name, a valid value. A name such as `--server=...` could become a kubectl option.
- `--import` refused links only in small archives; a big archive with a link listed first got through. Fixed.
- Saved cluster and repo settings are checked like the command-line options (SSH target, branch, path).
- Files are created readable by the owner only (umask 077). `meta.txt` and `log.txt` hold host and user names: push them to a private repo.
- Docker: the kubectl SHA-256 is pinned in the Dockerfile, not downloaded next to the binary.
- Helm chart: workload rights are bound per namespace (RoleBinding) unless `all: true`. Deployment and StatefulSet `patch` dropped (only `/scale` is changed). `watch` added for `--wait`.

### Fixed
- A shutdown into a new activity of a namespace that was already asleep saved the zeros, so the next `--restore` kept it asleep. It is now refused (use `--force` to save it anyway).
- The Helm sleep job used one activity per minute, so a retry saved half-asleep counts. It now uses one per day (`sleep-YYYYMMDD`) and a retry reuses the first backup.
- A kubectl error (network, permission) while reading an object was taken as "not found" and the object was skipped silently. It now counts as a failure.
- `--wait` reported "all pods stopped" when listing the pods failed.
- A failed write of a backup or archive (disk full, read-only) was not noticed before workloads were scaled.
- Permission errors in the pre-flight checks ended kubesleep with no message of its own.
- `--all` skipped a namespace silently when its state could not be read; it now warns.
- A re-run of a shutdown warns about objects created after the first run (they are not in the backup).
- KEDA objects are unpaused before workloads are scaled on restore, so `paused-replicas` no longer holds them at 0.
- `--check` tests the rights in the NAMESPACEs given (RoleBindings), and tests `watch` and `scale` instead of `patch`.
- The `--login` retry failed when there was no terminal (`/dev/tty`).
- `--all` stopped at the first namespace that was already asleep. It now skips it.
- The Deployment that a CNPG Pooler owns was saved and scaled too, next to the Pooler itself. It is now left to the Pooler.
- In a container, an unreadable kubeconfig was reported as "no context". It now says the file cannot be read and how to run the container as your own user.
- `--pull` printed Git hints when the remote's default branch did not exist.
- kubectl could stop and ask for a username and password when a kubeconfig had no credentials. kubesleep now reports it as a login problem.
- `--backup --dry-run` of a namespace with nothing to save exited with an error.

### Changed
- Git clones are kept per repo URL in `$KUBESLEEP_DIR/repos/` (was `repo/`).

## 0.4.0 - 2026-12-17

### Added
- KEDA: ScaledObjects are paused at 0 (`autoscaling.keda.sh/paused-replicas`) and ScaledJobs paused, then restored to their saved annotation.
- CNPG: Poolers are scaled to 0 instances, and ScheduledBackups are suspended along with Cluster hibernation. The restore waits for `readyInstances`, not the Ready condition.
- The plan is shown before every shutdown or restore, with a `[y/N]` question (skipped with `--yes`).
- `--all` and `--exclude` to put every eligible namespace to sleep. System and infrastructure namespaces are skipped.
- Colours, ✔/✖/⚠ marks, progress while waiting, and a summary with the next command to run. Plain output with `--no-color`, `NO_COLOR=1` or a pipe.
- `--completion` prints a bash completion script.
- EXAMPLES.md with real output of every command.
- `test/sandbox.sh`: the full suite (HPA, KEDA, CNPG, `--all`) inside a throwaway k3s pod.

### Changed
- Tests moved to `test/e2e.sh`.
- A re-run of `--shutdown` plans from the live state, so it acts only on what is still awake.
- KEDA, local-path, NFS, Longhorn, OpenEBS and metrics-server count as infrastructure.
- The "unknown operator" warning no longer fires for CNPG Pooler Deployments, which kubesleep now handles.

### Known issues
- The HPA, KEDA and CNPG paths are not yet run end to end: `test/sandbox.sh` needs a privileged pod.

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
