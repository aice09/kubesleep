# kubesleep

Put Kubernetes namespaces to sleep for a maintenance window, then wake them up exactly as they were.

```console
$ kubesleep shop blog --shutdown --activity 2026-12-20-maint --wait
▸ shop
  ✔ backup saved: /var/lib/kubesleep/activities/2026-12-20-maint/prod/shop.backup
  ✔ CronJob              nightly-report                   active → suspended
  ✔ Deployment           web                              3 → 0
  ✔ StatefulSet          redis                            1 → 0
  ✔ all pods stopped
✔ 2 namespace(s) asleep (6 changes, 8s)

$ kubesleep --restore --activity 2026-12-20-maint --wait
$ kubesleep --status  --activity 2026-12-20-maint
✔ all 7 objects as saved
```

- **Nothing is deleted.** Workloads are scaled to 0, CronJobs suspended, databases hibernated. PVCs, Services, Secrets and config stay as they are.
- **The state is saved first**, in plain text. The restore puts back the exact replica counts, and leaves alone what was already off before the shutdown.
- **Activities** group one maintenance window: any number of namespaces and clusters. An activity can be packed, pushed to Git, and pulled on another machine.
- **Safe by default:** it shows the plan and asks before changing anything. It refuses system and infrastructure namespaces, refuses to restore onto the wrong cluster, and can be re-run safely.

See **[EXAMPLES.md](EXAMPLES.md)** for every command with real output.

## Install

```sh
git clone https://github.com/aice09/kubesleep.git
sudo install -m 755 kubesleep/kubesleep.sh /usr/local/bin/kubesleep
sudo install -d -m 2775 -g ops /var/lib/kubesleep        # optional shared state folder for a team
echo 'source <(kubesleep --completion)' >> ~/.bashrc      # optional tab completion
```

Requirements: bash 4.2+, kubectl, tar, plus git for `--push` and `--pull`. jq is not needed. Run it where kubectl reaches the cluster: an admin host or a control-plane node.

## Commands

| Command | Purpose | Changes the cluster? |
|---------|---------|----------------------|
| `NS... --backup` | Save the state of the namespaces | No |
| `NS... --shutdown` | Save, show the plan, ask, then put to sleep. Re-running is safe: the first backup is kept. | **Yes** |
| `--all --shutdown` | The same for every namespace that has something to stop, except system and infrastructure namespaces | **Yes** |
| `[NS...] --restore` | Put the saved state back, namespaces **in the order given**. Without NS, every namespace in the activity, alphabetically. | **Yes** |
| `[NS...] --status` | Saved and live state side by side: `OK`, `ASLEEP`, `DIFFERENT`, `MISSING` | No |
| `--list` | Activities, clusters, namespaces and archives | No |
| `--tar` | Pack the activity into `archives/<activity>.tar.gz` | No |
| `--push` | `--tar`, then commit and push the archive to the state repo | No (writes to Git) |
| `--pull` | Get `archives/<activity>.tar.gz` from the state repo and unpack it | No |
| `--import FILE` | Unpack an archive copied by other means (scp, USB, another repo) | No |

### Options

| Option | Default | Purpose |
|--------|---------|---------|
| `--activity NAME` | `YYYYMMDD-maintenance` for backup/shutdown; for restore/status, the newest activity that has the namespace | Name of the maintenance session |
| `--all` | | With `--backup`/`--shutdown`: every eligible namespace |
| `--exclude NS[,NS]` | | With `--all`: leave these out |
| `--context CTX` | current context | Which cluster (kubectl context) |
| `--kubeconfig FILE` | kubectl default | kubeconfig file |
| `--cluster NAME` | the context name | Folder name for the cluster (see Multiple clusters) |
| `--dir DIR` | `$KUBESLEEP_DIR`, then `/var/lib/kubesleep` if writable, then `~/.local/state/kubesleep` | Where activities and archives live |
| `--repo URL` | `$KUBESLEEP_REPO` | Git repo for archives |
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

## Files

```
/var/lib/kubesleep/
├── activities/
│   └── 2026-12-20-maint/                  one maintenance session
│       ├── prod-n1/                       one folder per cluster
│       │   ├── meta.txt                   cluster ID, context, API server, user, host, date
│       │   ├── log.txt                    every kubectl change made, with time and user
│       │   ├── shop.backup                one file per namespace
│       │   └── blog.backup
│       └── lab-n2/ ...
├── archives/2026-12-20-maint.tar.gz       made by --tar / --push
└── repo/                                  clone of the state repo (--push / --pull)
```

A `.backup` file is plain text, `kind name value` per line:

```
# kubesleep 0.4.0 backup of namespace shop on prod-n1 (https://10.0.0.1:6443), 2026-12-20T01:00:00Z
# kind name value
CNPGCluster shop-db off
StatefulSet redis 1
Deployment web 3
CronJob nightly-report false
CronJob old-cleanup true
```

Don't keep backups in `/tmp`: it is often cleared on reboot, and maintenance usually means a reboot.

## Multiple clusters

Each cluster gets its own folder inside the activity, so one activity can cover a maintenance across several clusters.

```sh
kubesleep shop --shutdown --activity 2026-12-20-maint --context prod --cluster prod-n1
kubesleep lab  --shutdown --activity 2026-12-20-maint --context lab  --cluster lab-n2
kubesleep --restore --activity 2026-12-20-maint --context prod --cluster prod-n1
```

- **Cluster identity:** `meta.txt` records the UID of the cluster's `kube-system` namespace. It is the same from every host and API address, and unique per cluster. kubesleep refuses a folder that belongs to another cluster, so a wrong context can't wake the wrong cluster. Use `--force` only to restore onto a rebuilt cluster on purpose.
- **Use `--cluster`** when contexts share a name. Every kubespray cluster's context is `kubernetes-admin@cluster.local`.

## Archives and Git

```sh
export KUBESLEEP_REPO=git@github.com:me/k8s-maintenance-state.git   # a private repo
kubesleep --push --activity 2026-12-20-maint     # right after the shutdown
kubesleep --pull --activity 2026-12-20-maint     # on any machine
kubesleep --import ./2026-12-20-maint.tar.gz     # or from a copied file
```

- **What's in an archive:** names and counts only, never Secrets. Keep the repo private anyway.
- **Import safety:** `--import` accepts only one activity folder of plain files. It refuses absolute paths, `..` and links, and won't overwrite an existing activity without `--force`.

## Maintenance runbook

1. **Prepare:** let running Jobs finish. Pause GitOps auto-sync if it's on for the apps.
2. **Preview:** `kubesleep NS... --shutdown --activity A --dry-run`, or `--all`. Read the ⚠ lines.
3. **Shut down:** `kubesleep NS... --shutdown --activity A --wait`
4. **Copy off the host:** `kubesleep --push --activity A`
5. Do the maintenance.
6. **Wake up:** `kubesleep --restore --activity A --wait` (after `--pull` if you're on another machine). Name the namespaces to set the order: `kubesleep shared-db app1 app2 --restore ...`
7. **Verify:** `kubesleep --status --activity A`. It should end with `✔ all N objects as saved`.
8. **Re-enable:** turn GitOps auto-sync back on.

## Limits

- **Re-running a shutdown** reuses the first backup, so objects created after it aren't stopped by the re-run. Use a new activity for that.
- **Restore** sets the saved counts, even if someone changed them in Git during the window.
- **Other database operators** (Zalando, Crunchy, MongoDB…) and other autoscalers are only flagged by the "unknown operator" warning.

## Tests

```sh
test/e2e.sh        # against the current cluster: 2 scratch namespaces, 33 checks, ~1 min
test/sandbox.sh    # the full suite including HPA, KEDA and CNPG, inside a throwaway k3s
```

`test/e2e.sh` covers every command, push and pull through a local Git repo, a path-traversal import, a wrong-cluster restore, another context name and the infrastructure guard.

`test/sandbox.sh` starts **one privileged pod** running k3s in a scratch namespace of your cluster, with its own local storage. It installs CNPG, KEDA and metrics-server *inside* that pod and runs `e2e.sh` there with `TEST_HPA=1 TEST_KEDA=1 TEST_CNPG=1 TEST_ALL=1`. The CNPG test writes a row, hibernates, wakes up and reads the row back. Your cluster must allow privileged pods in that namespace. Use `--keep` to try things by hand afterwards.
