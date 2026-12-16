# kubesleep

Put Kubernetes namespaces to sleep for a maintenance window, then wake them up exactly as they were.

kubesleep saves the state of each namespace, then scales the workloads to zero. It never deletes anything. Later it restores the saved state, in a safe order. Backups are plain text, grouped into **activities** (one maintenance session, with any number of namespaces and clusters). An activity can be packed into a tar file, pushed to a Git repo, and pulled on another machine.

```sh
kubesleep app1 app2 --shutdown --activity 2026-12-20-maint --wait   # sleep
kubesleep --push --activity 2026-12-20-maint                        # copy the backup off the host
# ... maintenance ...
kubesleep --restore --activity 2026-12-20-maint --wait              # wake everything up
kubesleep --status --activity 2026-12-20-maint                      # check it all says OK
```

## Install

```sh
git clone https://github.com/aice09/kubesleep.git
sudo install -m 755 kubesleep/kubesleep.sh /usr/local/bin/kubesleep
# shared state folder for the ops team (optional; otherwise ~/.local/state/kubesleep is used)
sudo install -d -m 2775 -g ops /var/lib/kubesleep
```

Requirements: bash 4.2+, kubectl, tar, plus git for `--push` and `--pull`. jq is not needed. Run it where kubectl can reach the cluster: a control-plane node or an admin host with a kubeconfig.

## Commands

| Command | Purpose | Changes the cluster? |
|---------|---------|----------------------|
| `NS... --backup` | Save the state of the namespaces | No |
| `NS... --shutdown` | Save the state, then scale to zero (see table below). Safe to re-run: an existing backup is reused, never overwritten. | **Yes** |
| `[NS...] --restore` | Put the saved state back, namespaces **in the order given**. Without NS, restores every namespace in the activity, alphabetically. | **Yes** |
| `[NS...] --status` | Show saved and live state side by side (`OK` / `ASLEEP` / `DIFFERENT` / `MISSING`) | No |
| `--list` | List activities, clusters, namespaces and archives | No |
| `--tar` | Pack the activity into `archives/<activity>.tar.gz` | No |
| `--push` | `--tar`, then commit and push the archive to the state repo | No (writes to Git) |
| `--pull` | Get `archives/<activity>.tar.gz` from the state repo and unpack it | No |
| `--import FILE` | Unpack an archive you copied by other means (scp, USB, another repo) | No |

`--shutdown` and `--restore` ask for confirmation. Pass `--yes` in scripts. Run `kubesleep --help` for every option.

### Options

| Option | Default | Purpose |
|--------|---------|---------|
| `--activity NAME` | `YYYYMMDD-maintenance` for backup and shutdown; for restore and status, the newest activity that contains the namespace | Name of the maintenance session |
| `--context CTX` | current context | kubectl context, i.e. which cluster |
| `--kubeconfig FILE` | kubectl default | kubeconfig file |
| `--cluster NAME` | the context name | Folder name for the cluster (see Multiple clusters) |
| `--dir DIR` | `$KUBESLEEP_DIR`, then `/var/lib/kubesleep` if writable, then `~/.local/state/kubesleep` | Where activities and archives live |
| `--repo URL` | `$KUBESLEEP_REPO` | Git repo for archives |
| `--wait` | off | Wait until pods are gone (shutdown) or ready (restore) |
| `--timeout SEC` | 300 | Timeout for each wait |
| `--dry-run` | off | Print what would change; write and change nothing |
| `--yes` | off | Skip the confirmation prompt |
| `--force` | off | Allow system or infrastructure namespaces, overwriting a `--backup` or `--import`, or using a folder saved from a different cluster (for example a rebuilt one) |

## What happens to each kind of object

| Kind | `--shutdown` | `--restore` | Notes |
|------|--------------|-------------|-------|
| CronJob | `suspend: true` (done **first**, so nothing new starts) | saved value (done **last**) | A CronJob that was already paused stays paused. On resume, Kubernetes may run **one missed schedule** right away. |
| Job (running) | `suspend: true`, which stops its pods | saved value | The Job starts over. Better to let it finish before the window; kubesleep warns about running Jobs. |
| Job (finished) | left alone | left alone | |
| Deployment | `replicas: 0` | saved count, after StatefulSets | |
| StatefulSet | `replicas: 0` | saved count, **before** Deployments | PVCs are kept. |
| CNPG `Cluster` | annotation `cnpg.io/hibernation=on` (done **last**) | annotation removed (done **first**) | The pods stop, and the data PVCs are kept. Only handled when the CNPG CRD exists. ⚠ **Not yet tested end to end** (see Test). Try it on a scratch CNPG cluster before a real window. |
| DaemonSet, bare Pod, Service, PVC, Secret, Ingress | left alone | left alone | Data and configuration are never touched. |

Restore order inside a namespace: **CNPG → StatefulSets → Deployments → Jobs → CronJobs**, so databases are up before the apps that use them. With `--wait`, each step waits until it is ready.

### Infrastructure namespaces are refused

`--backup` and `--shutdown` refuse, unless you pass `--force`:
- `kube-system`, `kube-public` and `kube-node-lease`
- any namespace that runs cluster infrastructure: CSI provisioners, the CNPG operator, Argo CD, ingress or Emissary, MetalLB, cert-manager, Calico or Cilium, CoreDNS, Rook, Kyverno or Gatekeeper

Sleeping these can break storage, networking, or the restore itself. For example, CNPG can't hibernate or wake a database while its operator is asleep.

If one application namespace depends on another, restore them in order, for example `kubesleep shared-db app1 app2 --restore --activity A`.

### Warnings before a shutdown

kubesleep only reads the cluster for these checks and prints a `WARN` line for anything that can undo the shutdown or that kubesleep can't stop:

- **Argo CD** apps that have automated sync turned on, since they can scale workloads back up. Apps on manual sync produce no warning.
- workloads managed by **Flux**
- workloads **owned by an operator**
- **pods it can't stop**: bare pods, or pods owned by something other than a ReplicaSet, StatefulSet, Job, DaemonSet or CNPG
- **running Jobs**
- **KEDA ScaledObjects**

## Files

```
/var/lib/kubesleep/
├── activities/
│   └── 2026-12-20-maint/                  one maintenance session
│       ├── prod-n1/                       one folder per cluster
│       │   ├── meta.txt                   context, API server, user, host, date
│       │   ├── log.txt                    every kubectl change made, with time and user
│       │   ├── app1.backup                one file per namespace
│       │   └── app2.backup
│       └── lab-n2/ ...
├── archives/2026-12-20-maint.tar.gz       made by --tar / --push
└── repo/                                  clone of the state repo (--push / --pull)
```

A `.backup` file is plain text, one object per line, so you can read it and restore by hand in an emergency:

```
# kubesleep 0.3.0 backup of namespace app1 on prod-n1 (https://10.0.0.1:6443), 2026-12-20T01:00:00Z
# kind name value
Deployment web 3
StatefulSet db 1
CronJob nightly-report false
Job migrate-42 false
CNPGCluster app1-db off
```

Don't use `/tmp`: it is often cleared on reboot, and maintenance usually means a reboot.

## Multiple clusters

Each cluster gets its own folder inside the activity, so one activity can cover a whole maintenance across several clusters.

```sh
kubesleep app1 --shutdown --activity 2026-12-20-maint --context prod --cluster prod-n1
kubesleep app9 --shutdown --activity 2026-12-20-maint --context lab  --cluster lab-n2
kubesleep --restore --activity 2026-12-20-maint --context prod --cluster prod-n1
```

- **Safety:** `meta.txt` records the cluster's identity: the UID of its `kube-system` namespace. That UID is the same from every machine and every API server address, and it is unique per cluster. kubesleep refuses to use a folder that belongs to another cluster, so a wrong context can't wake the wrong cluster. A restore from another host or through another API endpoint still works. Use `--force` only to restore onto a rebuilt cluster on purpose.
- **Use `--cluster`** when contexts share a name. Every kubespray cluster's context is called `kubernetes-admin@cluster.local`.

## Archives and Git

```sh
export KUBESLEEP_REPO=git@github.com:me/k8s-maintenance-state.git   # a private repo, separate from this one
kubesleep --push --activity 2026-12-20-maint     # before the shutdown starts, too
kubesleep --pull --activity 2026-12-20-maint     # on any machine
kubesleep --import ./2026-12-20-maint.tar.gz     # or from a copied file
```

- **Push right away:** push straight after `--shutdown`, so the state survives even if the host doesn't.
- **What's in the archive:** only names and counts, never Secrets. Keep the repo private anyway.
- **Import safety:** `--import` accepts only one activity folder of plain files. It refuses absolute paths, `..`, and links, and won't overwrite an existing activity without `--force`.

## Maintenance runbook

1. **Prepare:** let running Jobs finish. Pause Argo CD/Flux automated sync for affected apps if it's on.
2. **Check:** `kubesleep NS... --shutdown --activity A --dry-run` and read the WARN lines.
3. **Shut down:** `kubesleep NS... --shutdown --activity A --wait`. The state is saved before anything is scaled.
4. **Copy off the host:** `kubesleep --push --activity A` (or `--tar` and copy the file).
5. Do the maintenance.
6. **Restore:** `kubesleep --restore --activity A --wait`. Use `--pull` first if you're on another machine.
7. **Verify:** `kubesleep --status --activity A`. Every line should be `OK`.
8. **Re-enable:** turn GitOps auto-sync back on if you paused it.

`--backup` alone is for a snapshot without shutting down. A later `--shutdown` needs a different activity, because a shutdown never overwrites an existing backup.

## Limits

- **DaemonSets and bare Pods** are not stopped.
- **Argo CD, Flux and KEDA** are detected and warned about, not paused.
- **Other database operators** (Zalando, Crunchy, MongoDB…) are only flagged by the "owned by an operator" warning.
- **CNPG:** hibernation is not yet tested end to end; the test cluster could not create volumes at the time.
- **Re-running a shutdown** reuses the first backup, so objects created after it are not stopped by the re-run.
- **HPA:** at 0 replicas an HPA does nothing; after restore it takes over again.
- **Restore count:** restore sets the saved count, even if someone changed it in Git during the window.

## Test

`./test.sh` runs an end-to-end test against the current cluster. It creates two scratch namespaces, runs every command (including push and pull through a local Git repo, a path-traversal import, a wrong-cluster restore, another context name, and the infrastructure guard), checks 33 results, then deletes everything. `TEST_CNPG=1 TEST_STORAGE_CLASS=<sc> ./test.sh` adds a CNPG hibernation round trip.
