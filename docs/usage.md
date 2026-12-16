# Commands

| Command | Purpose | Changes the cluster? |
|---------|---------|----------------------|
| `NS... --backup` | Save the state of the namespaces | No |
| `NS... --shutdown` | Save, show the plan, ask, then put to sleep. Re-running is safe: the first backup is kept. | **Yes** |
| `--all --shutdown` | The same for every namespace that has something to stop, except system and infrastructure namespaces | **Yes** |
| `[NS...] --restore` | Put the saved state back, namespaces **in the order given**. Without NS, every namespace in the activity, alphabetically. | **Yes** |
| `[NS...] --status` | Saved and live state side by side: `OK`, `ASLEEP`, `DIFFERENT`, `MISSING` | No |
| `--list` | Activities, clusters, namespaces and archives | No |
| `--add-cluster NAME` | Save a cluster (kubeconfig, context, SSH, login), then check it | No |
| `--clusters` | List saved clusters | No |
| `--remove-cluster NAME` | Forget a saved cluster (its backups stay) | No |
| `--check` | Test network, SSH, login and permissions | No |
| `--set-repo URL` | Save the default Git repo (with `--repo-branch`, `--repo-path`) | No |
| `--tar` | Pack the activity into `archives/<activity>.tar.gz` | No |
| `--push` | `--tar`, then commit and push the archive to the state repo | No (writes to Git) |
| `--pull` | Get `archives/<activity>.tar.gz` from the state repo and unpack it | No |
| `--import FILE` | Unpack an archive copied by other means (scp, USB, another repo) | No |

### Options

| Option | Default | Purpose |
|--------|---------|---------|
| `--activity NAME` | `YYYYMMDD-maintenance` for backup/shutdown (date patterns like `maint-%Y%m%d` work); for restore/status, the newest activity that has the namespace | Name of the maintenance session |
| `--all` | | With `--backup`/`--shutdown`: every eligible namespace |
| `--exclude NS[,NS]` | | With `--all`: leave these out |
| `--context CTX` | current context | Which cluster (kubectl context) |
| `--kubeconfig FILE` | kubectl default | kubeconfig file |
| `--cluster NAME` | the context name | Which cluster: a name saved with `--add-cluster` ([Add a cluster](clusters.md)). Also the folder name for its backups. |
| `--dir DIR` | `$KUBESLEEP_DIR`, then `/var/lib/kubesleep` if writable, then `~/.local/state/kubesleep` | Where activities and archives live |
| `--repo URL` | `--set-repo`, then `$KUBESLEEP_REPO` | Git repo for archives (see [Backups and Git](backups-git.md)) |
| `--repo-branch BRANCH` | the repo's default branch | Branch for archives |
| `--repo-path DIR` | `archives` | Folder inside the repo |
| `--ssh USER@HOST` | | Reach the API server through an SSH tunnel |
| `--login CMD` | | Run this when the login has expired |
| `--wait` | off | Wait until pods are gone (shutdown) or ready (restore) |
| `--timeout SEC` | 300 | Timeout for each wait |
| `--dry-run` | off | Show the plan; write and change nothing |
| `--yes` | off | Don't ask (for scripts and cron) |
| `--force` | off | Allow system or infrastructure namespaces, overwriting a `--backup` or `--import`, or a folder from another cluster (e.g. a rebuilt one) |
| `--no-color` | colours in a terminal | Plain output. `NO_COLOR=1` works too. |
| `--completion` | | Print a bash completion script |

Exit codes: `0` ok, `1` error, `2` wrong usage.

## What happens to each kind of object

Shutdown goes top to bottom; restore goes bottom to top, so databases are up before the apps that use them. With `--wait`, each step waits until it is ready.

| Kind | Asleep state | Restored to | Notes |
|------|--------------|-------------|-------|
| CronJob | `suspend: true` | saved value | Suspended first, so nothing new starts during the shutdown. On resume, Kubernetes may run **one missed schedule** right away. |
| CNPG ScheduledBackup | `suspend: true` | saved value | No backups attempted against a hibernated database. |
| KEDA ScaledObject | annotation `autoscaling.keda.sh/paused-replicas: "0"` | saved annotation (usually none) | KEDA keeps the target at 0 instead of scaling it back up. |
| KEDA ScaledJob | annotation `autoscaling.keda.sh/paused: "true"` | saved annotation | |
| Job (running) | `suspend: true` (its pods stop) | saved value | The Job starts over. Better to let it finish first; kubesleep warns. Finished Jobs are left alone. |
| Deployment | `replicas: 0` | saved count | |
| StatefulSet | `replicas: 0` | saved count | PVCs kept. |
| CNPG Pooler (PgBouncer) | `instances: 0` | saved count | Scaled through the Pooler, since the operator owns its Deployment. |
| CNPG Cluster | annotation `cnpg.io/hibernation: "on"` | annotation removed | PostgreSQL pods stop; the data PVCs are kept. With `--wait`, the restore waits until all instances are ready again. |
| HorizontalPodAutoscaler | left alone | | An HPA does nothing while its target is at 0 replicas, and takes over again after restore. |
| DaemonSet, bare Pod, Service, PVC, Secret, Ingress | left alone | | |

The CNPG and KEDA rows are used only when their CRDs exist on the cluster.

> **Test status:** Deployments, StatefulSets, CronJobs and Jobs are tested end to end on a real cluster. The HPA, KEDA and CNPG paths have a full test (`test/sandbox.sh`) that hasn't been run yet. Try them on a scratch namespace first.

### Refused namespaces

`--backup`, `--shutdown` and `--all` won't touch these unless you pass `--force`:

- **System:** `kube-system`, `kube-public`, `kube-node-lease`
- **Infrastructure:** any namespace running CSI provisioners, the CNPG operator, KEDA, Argo CD, ingress-nginx or Emissary, MetalLB, cert-manager, Calico or Cilium, CoreDNS, Rook, Kyverno or Gatekeeper, local-path, NFS, Longhorn or OpenEBS, or metrics-server

Sleeping those can break storage, networking or the restore itself. For example, CNPG can't wake a database while its operator is asleep.

### Warnings before a shutdown

These are read-only checks. kubesleep prints a `⚠` line for anything that can undo the shutdown or that it can't stop:

- **Argo CD** apps with automated sync. Apps on manual sync are fine.
- **Flux** Kustomizations or HelmReleases
- **Unknown operators** owning a Deployment or StatefulSet, e.g. the Prometheus operator. They will scale it back up.
- **Pods kubesleep can't stop:** bare pods, or pods with unknown owners
- **Running Jobs**
