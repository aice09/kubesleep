# kubesleep examples

All the output below is real. It was captured on 2026-12-16 with kubesleep 0.4.0 on a homelab kubespray cluster, using two demo namespaces:

- **shop:** Deployments `web` (3 replicas) and `worker` (1), StatefulSet `redis` (1), CronJobs `nightly-report` (active) and `old-cleanup` (already suspended), and a running Job `import-run`.
- **blog:** Deployment `blog` (2 replicas), plus a bare pod `debug-shell`.

Two edits were made to the output: the command path is shown as `kubesleep`, and the API server address is replaced with `10.0.0.1`. The state folder was `KUBESLEEP_DIR=/tmp/ks-demo`; your default is `/var/lib/kubesleep` or `~/.local/state/kubesleep`. Colours and symbols appear in a terminal; plain text (as here) when output goes to a pipe or file, or with `--no-color`.

## 1. Preview a shutdown (`--dry-run`)

Always start with this. Warnings come first: here a running Job, and a pod with no owner that kubesleep can't stop. Then the plan for each namespace. Nothing is written or changed.

```console
$ kubesleep shop blog --shutdown --activity 2026-12-20-maint --dry-run
kubesleep 0.4.0  cluster kubernetes-admin@cluster.local (https://10.0.0.1:6443)  activity 2026-12-20-maint
folder /tmp/ks-demo/activities/2026-12-20-maint/kubernetes-admin@cluster.local
DRY RUN: nothing will be written or changed
⚠ shop: running Jobs will be suspended; their pods stop and the Job starts over on restore. Better: let them finish first.
    job/import-run
⚠ blog: pods kubesleep cannot stop (they keep running):
    pod/debug-shell  (owner: none)

▸ shop
  CronJob              nightly-report                   active → suspended
  Job                  import-run                       active → suspended
  Deployment           web                              3 → 0
  Deployment           worker                           1 → 0
  StatefulSet          redis                            1 → 0

▸ blog
  Deployment           blog                             2 → 0

Dry run: 6 change(s) would be made.
```

## 2. Shut down two namespaces

`--yes` skips the question; without it kubesleep shows the plan and asks `[y/N]`. `--wait` waits until the pods are gone. The backup is written before anything changes.

```console
$ kubesleep shop blog --shutdown --activity 2026-12-20-maint --yes --wait
kubesleep 0.4.0  cluster kubernetes-admin@cluster.local (https://10.0.0.1:6443)  activity 2026-12-20-maint
folder /tmp/ks-demo/activities/2026-12-20-maint/kubernetes-admin@cluster.local
⚠ shop: running Jobs will be suspended; their pods stop and the Job starts over on restore. Better: let them finish first.
    job/import-run
⚠ blog: pods kubesleep cannot stop (they keep running):
    pod/debug-shell  (owner: none)

▸ shop
  ✔ backup saved: /tmp/ks-demo/activities/2026-12-20-maint/kubernetes-admin@cluster.local/shop.backup
  ✔ CronJob              nightly-report                   active → suspended
  ✔ Job                  import-run                       active → suspended
  ✔ Deployment           web                              3 → 0
  ✔ Deployment           worker                           1 → 0
  ✔ StatefulSet          redis                            1 → 0
  ✔ all pods stopped

▸ blog
  ✔ backup saved: /tmp/ks-demo/activities/2026-12-20-maint/kubernetes-admin@cluster.local/blog.backup
  ✔ Deployment           blog                             2 → 0
  ✔ all pods stopped

✔ 2 namespace(s) asleep (6 changes, 8s)
Wake up with: kubesleep shop blog --restore --activity 2026-12-20-maint --cluster kubernetes-admin@cluster.local
Copy the backup off this host: kubesleep --push --activity 2026-12-20-maint
```

## 3. Run it again (safe)

A second shutdown reuses the first backup, so the real counts are never replaced by zeros. It only acts on what is still awake. That makes it safe to just re-run after a half-failed shutdown.

```console
$ kubesleep shop --shutdown --activity 2026-12-20-maint --yes
kubesleep 0.4.0  cluster kubernetes-admin@cluster.local (https://10.0.0.1:6443)  activity 2026-12-20-maint
folder /tmp/ks-demo/activities/2026-12-20-maint/kubernetes-admin@cluster.local
  ✔ Everything is already asleep.

▸ shop
  ✔ using the saved backup: /tmp/ks-demo/activities/2026-12-20-maint/kubernetes-admin@cluster.local/shop.backup
  nothing to change: already asleep

✔ 1 namespace(s) asleep (0 changes, 2s)
Wake up with: kubesleep shop --restore --activity 2026-12-20-maint --cluster kubernetes-admin@cluster.local
Copy the backup off this host: kubesleep --push --activity 2026-12-20-maint
```

## 4. Check the state (`--status`)

`old-cleanup` was suspended before the shutdown, so it is `OK`: it will stay suspended after restore.

```console
$ kubesleep --status --activity 2026-12-20-maint
kubesleep 0.4.0  cluster kubernetes-admin@cluster.local (https://10.0.0.1:6443)  activity 2026-12-20-maint
folder /tmp/ks-demo/activities/2026-12-20-maint/kubernetes-admin@cluster.local

NAMESPACE        KIND                 NAME                           SAVED        LIVE         STATE
blog             Deployment           blog                           2            0            ASLEEP
shop             StatefulSet          redis                          1            0            ASLEEP
shop             Deployment           web                            3            0            ASLEEP
shop             Deployment           worker                         1            0            ASLEEP
shop             Job                  import-run                     active       suspended    ASLEEP
shop             CronJob              nightly-report                 active       suspended    ASLEEP
shop             CronJob              old-cleanup                    suspended    suspended    OK

1 OK, 6 not as saved
```

## 5. The backup file

Plain text, one object per line (`kind name value`). You can read it, and restore by hand in an emergency.

```console
$ cat /tmp/ks-demo/activities/2026-12-20-maint/kubernetes-admin@cluster.local/shop.backup
# kubesleep 0.4.0 backup of namespace shop on kubernetes-admin@cluster.local (https://10.0.0.1:6443), 2026-12-16T16:43:06Z
# kind name value
StatefulSet redis 1
Deployment web 3
Deployment worker 1
Job import-run false
CronJob nightly-report false
CronJob old-cleanup true
```

## 6. Copy the backup off the host (`--push`)

Packs the activity into a tar file and pushes it to a Git repo. A local bare repo is used here; normally `--repo git@github.com:you/k8s-maintenance-state.git` or `KUBESLEEP_REPO`.

```console
$ kubesleep --push --activity 2026-12-20-maint --repo file:///tmp/ks-state.git
  ✔ archive: /tmp/ks-demo/archives/2026-12-20-maint.tar.gz
  ✔ pushed archives/2026-12-20-maint.tar.gz to file:///tmp/ks-state.git
```

## 7. Get it on another machine (`--pull`)

```console
$ KUBESLEEP_DIR=/tmp/ks-demo2 kubesleep --pull --activity 2026-12-20-maint --repo file:///tmp/ks-state.git
  ✔ imported activity 2026-12-20-maint -> /tmp/ks-demo2/activities/2026-12-20-maint
```

## 8. See what is saved (`--list`)

```console
$ KUBESLEEP_DIR=/tmp/ks-demo2 kubesleep --list
Directory: /tmp/ks-demo2
ACTIVITY                     CLUSTER                          NAMESPACES
2026-12-20-maint             kubernetes-admin@cluster.local   blog shop 

Archives:
  (none)
```

## 9. Preview the restore

Without namespace names, every namespace in the activity is restored, alphabetically. Name them to choose the order, as in the next step.

```console
$ kubesleep --restore --activity 2026-12-20-maint --dry-run
kubesleep 0.4.0  cluster kubernetes-admin@cluster.local (https://10.0.0.1:6443)  activity 2026-12-20-maint
folder /tmp/ks-demo/activities/2026-12-20-maint/kubernetes-admin@cluster.local
DRY RUN: nothing will be written or changed

▸ blog
  Deployment           blog                             0 → 2

▸ shop
  StatefulSet          redis                            0 → 1
  Deployment           web                              0 → 3
  Deployment           worker                           0 → 1
  Job                  import-run                       suspended → active
  CronJob              nightly-report                   suspended → active

Dry run: 6 change(s) would be made.
```

## 10. Wake up

Order: StatefulSets, then Deployments, then Jobs and CronJobs. (CNPG databases, Poolers and KEDA come first or in between when present; see the README.) `--wait` waits until each one is ready.

```console
$ kubesleep shop blog --restore --activity 2026-12-20-maint --yes --wait
kubesleep 0.4.0  cluster kubernetes-admin@cluster.local (https://10.0.0.1:6443)  activity 2026-12-20-maint
folder /tmp/ks-demo/activities/2026-12-20-maint/kubernetes-admin@cluster.local

▸ shop
  ✔ StatefulSet          redis                            0 → 1
  ✔ Deployment           web                              0 → 3
  ✔ Deployment           worker                           0 → 1
  ✔ Job                  import-run                       suspended → active
  ✔ CronJob              nightly-report                   suspended → active
  ✔ StatefulSet/redis ready
  ✔ Deployment/web ready
  ✔ Deployment/worker ready

▸ blog
  ✔ Deployment           blog                             0 → 2
  ✔ Deployment/blog ready

✔ 2 namespace(s) awake (6 changes, 4s)
Check: kubesleep --status --activity 2026-12-20-maint --cluster kubernetes-admin@cluster.local
```

## 11. Confirm everything is back

```console
$ kubesleep --status --activity 2026-12-20-maint
kubesleep 0.4.0  cluster kubernetes-admin@cluster.local (https://10.0.0.1:6443)  activity 2026-12-20-maint
folder /tmp/ks-demo/activities/2026-12-20-maint/kubernetes-admin@cluster.local

NAMESPACE        KIND                 NAME                           SAVED        LIVE         STATE
blog             Deployment           blog                           2            2            OK
shop             StatefulSet          redis                          1            1            OK
shop             Deployment           web                            3            3            OK
shop             Deployment           worker                         1            1            OK
shop             Job                  import-run                     active       active       OK
shop             CronJob              nightly-report                 active       active       OK
shop             CronJob              old-cleanup                    suspended    suspended    OK

✔ all 7 objects as saved
```

## 12. A whole cluster (`--all`)

Every namespace with something to put to sleep, except system namespaces and the ones that run cluster infrastructure (CSI, CNPG operator, Argo CD, cert-manager, MetalLB, ingress…). `--exclude` leaves more out. Always use `--dry-run` first.

*Excerpt: the real list had many more namespaces.*

```console
$ kubesleep --all --exclude blog --shutdown --activity all-check --dry-run
kubesleep 0.4.0  cluster kubernetes-admin@cluster.local (https://10.0.0.1:6443)  activity all-check
folder /tmp/ks-demo/activities/all-check/kubernetes-admin@cluster.local
DRY RUN: nothing will be written or changed
Looking for namespaces to put to sleep…
  - argocd: infrastructure (argocd), skipped
  - blog: excluded
  - cert-manager: infrastructure (cert-manager), skipped
  - cnpg-system: infrastructure (cloudnative-pg/cloudnative-pg), skipped
  - metallb-system: infrastructure (metallb), skipped
...
▸ shop
  CronJob              nightly-report                   active → suspended
  Job                  import-run                       active → suspended
  Deployment           web                              3 → 0
  Deployment           worker                           1 → 0
  StatefulSet          redis                            1 → 0
...
```

## 13. Infrastructure namespaces are refused

```console
$ kubesleep ceph-csi --backup
kubesleep 0.4.0  cluster kubernetes-admin@cluster.local (https://10.0.0.1:6443)  activity 20261216-maintenance
folder /tmp/ks-demo/activities/20261216-maintenance/kubernetes-admin@cluster.local
✖ kubesleep: ceph-csi runs cluster infrastructure (csi-provisioner). Sleeping it can break storage, networking,
operators or the restore itself. Leave it running, or pass --force if you are sure.
```

Exit code: 1

## 14. System namespaces are refused

```console
$ kubesleep kube-system --shutdown
kubesleep 0.4.0  cluster kubernetes-admin@cluster.local (https://10.0.0.1:6443)  activity 20261216-maintenance
folder /tmp/ks-demo/activities/20261216-maintenance/kubernetes-admin@cluster.local
✖ kubesleep: kube-system is a system namespace; use --force if you really mean it
```

Exit code: 1

## 15. A typo in the activity name

```console
$ kubesleep shop --restore --activity nope
kubesleep 0.4.0  cluster kubernetes-admin@cluster.local (https://10.0.0.1:6443)  activity nope
folder /tmp/ks-demo/activities/nope/kubernetes-admin@cluster.local
✖ kubesleep: no backup for shop in /tmp/ks-demo/activities/nope/kubernetes-admin@cluster.local
```

Exit code: 1

## 16. Unknown option

```console
$ kubesleep shop --bogus
kubesleep: unknown option: --bogus
Try 'kubesleep --help'.
```

Exit code: 2

## 17. Add a cluster (`--add-cluster`)

Save a kubeconfig path and context under a short name. Only the path is saved, never the credentials. The check runs right after.

```console
$ kubesleep --add-cluster homelab --kubeconfig /home/me/.kube/config
  ✔ saved cluster homelab: context kubernetes-admin@cluster.local, kubeconfig /home/me/.kube/config

▸ Checking cluster homelab
  ✔ kubectl v1.36.4
  ✔ kubeconfig /home/me/.kube/config · context kubernetes-admin@cluster.local
  ✔ API server reachable: 10.0.0.1:6443
  ✔ logged in as kubernetes-admin · cluster ID 3f1c9a2e-7b41-4c8a-9e2d-5a6b7c8d9e0f
  ✔ may list namespaces
  ✔ may list pods in every namespace
  ✔ may watch deployments.apps in every namespace
  ✔ may update deployments.apps (scale) in every namespace
  ✔ may watch statefulsets.apps in every namespace
  ✔ may update statefulsets.apps (scale) in every namespace
  ✔ may patch cronjobs.batch in every namespace
  ✔ may patch jobs.batch in every namespace
  ✔ may patch clusters.postgresql.cnpg.io in every namespace
  ✔ may watch clusters.postgresql.cnpg.io in every namespace
  ✔ may patch poolers.postgresql.cnpg.io in every namespace
  ✔ may patch scheduledbackups.postgresql.cnpg.io in every namespace
✔ ready to use

Use it with: kubesleep NAMESPACE --shutdown --cluster homelab
```

## 18. A cluster you reach through SSH (`--ssh`)

The API server is only reachable from a jump host (another region, a private network). kubesleep opens an SSH tunnel for each run and closes it afterwards. TLS is still checked against the real API address.

```console
$ kubesleep --add-cluster edge --kubeconfig /home/me/.kube/config --ssh me@bastion
  ✔ saved cluster edge: context kubernetes-admin@cluster.local, kubeconfig /home/me/.kube/config, via ssh me@bastion

▸ Checking cluster edge
  ✔ kubectl v1.36.4
  ✔ kubeconfig /home/me/.kube/config · context kubernetes-admin@cluster.local
  ✔ SSH tunnel via me@bastion (127.0.0.1:29728 → 10.0.0.1:6443)
  ✔ logged in as kubernetes-admin · cluster ID 3f1c9a2e-7b41-4c8a-9e2d-5a6b7c8d9e0f
  ✔ may list namespaces
  ✔ may list pods in every namespace
  ✔ may watch deployments.apps in every namespace
  ✔ may update deployments.apps (scale) in every namespace
  ✔ may watch statefulsets.apps in every namespace
  ✔ may update statefulsets.apps (scale) in every namespace
  ✔ may patch cronjobs.batch in every namespace
  ✔ may patch jobs.batch in every namespace
  ✔ may patch clusters.postgresql.cnpg.io in every namespace
  ✔ may watch clusters.postgresql.cnpg.io in every namespace
  ✔ may patch poolers.postgresql.cnpg.io in every namespace
  ✔ may patch scheduledbackups.postgresql.cnpg.io in every namespace
✔ ready to use

Use it with: kubesleep NAMESPACE --shutdown --cluster edge
```

## 19. Saved clusters (`--clusters`)


```console
$ kubesleep --clusters
NAME             CONTEXT                            SSH                    KUBECONFIG                           LOGIN
edge             kubernetes-admin@cluster.local     me@bastion        /home/me/.kube/config               -
homelab          kubernetes-admin@cluster.local     -                      /home/me/.kube/config               -
```

## 20. Check the rights in one namespace

With NAMESPACE names, `--check` tests the rights there. This is what a user or service account with RoleBindings (like the Helm chart) has.

```console
$ kubesleep kube-public --check --cluster homelab
▸ Checking cluster homelab
  ✔ kubectl v1.36.4
  ✔ kubeconfig /home/me/.kube/config · context kubernetes-admin@cluster.local
  ✔ API server reachable: 10.0.0.1:6443
  ✔ logged in as kubernetes-admin · cluster ID 3f1c9a2e-7b41-4c8a-9e2d-5a6b7c8d9e0f
  ✔ may list namespaces
  ✔ may list pods in kube-public
  ✔ may watch deployments.apps in kube-public
  ✔ may update deployments.apps (scale) in kube-public
  ✔ may watch statefulsets.apps in kube-public
  ✔ may update statefulsets.apps (scale) in kube-public
  ✔ may patch cronjobs.batch in kube-public
  ✔ may patch jobs.batch in kube-public
  ✔ may patch clusters.postgresql.cnpg.io in kube-public
  ✔ may watch clusters.postgresql.cnpg.io in kube-public
  ✔ may patch poolers.postgresql.cnpg.io in kube-public
  ✔ may patch scheduledbackups.postgresql.cnpg.io in kube-public
✔ ready to use
```

## 21. The API server cannot be reached


```console
$ kubesleep --check --kubeconfig ./far-region.yaml
▸ Checking cluster (current context)
  ✔ kubectl v1.36.4
  ✔ kubeconfig ./far-region.yaml · context far
  ✖ cannot open TCP 10.9.0.1:6443 from here (firewall, VPN, other region?)
    open the port from this machine, or use --ssh user@jump-host, or run kubesleep next to the cluster
```

Exit code: 1

## 22. The login has expired


```console
$ kubesleep --check --kubeconfig ./expired.yaml
▸ Checking cluster (current context)
  ✔ kubectl v1.36.4
  ✔ kubeconfig ./expired.yaml · context real-nologin
  ✔ API server reachable: 10.0.0.1:6443
  ✖ Login problem: the credentials in the kubeconfig were refused or have expired.
Log in again (e.g. aws sso login / gcloud auth login / az login / kubelogin), or save a login
command for this cluster: kubesleep --add-cluster NAME ... --login "<command>"
```

Exit code: 1

## 23. A login command that runs first (`--login`)

When the API refuses the credentials, kubesleep runs the login command once and tries again. Here the command (a stand-in `echo`) does not fix the login, so it stops:

```console
$ kubesleep kube-public --status --kubeconfig ./expired.yaml --login "echo renewing the login..."
Login expired; running: echo renewing the login...
renewing the login...
✖ kubesleep: cannot reach cluster real-nologin (https://10.0.0.1:6443):
Login problem: the credentials in the kubeconfig were refused or have expired. The login command 'echo renewing the login...' did not fix it.
Log in again (e.g. aws sso login / gcloud auth login / az login / kubelogin), or save a login
command for this cluster: kubesleep --add-cluster NAME ... --login "<command>"
```

Exit code: 1

## 24. In Docker

```console
$ docker run --rm ghcr.io/aice09/kubesleep:0.5.0 --version
kubesleep 0.5.0
$ docker run --rm --network host -v ~/.kube:/home/kubesleep/.kube:ro \
    -v kubesleep:/var/lib/kubesleep ghcr.io/aice09/kubesleep:0.5.0 shop --check
```

The output is the same as in example 20. Mount a volume at `/var/lib/kubesleep`, or the backups are lost when the container exits.

## More

```sh
kubesleep app1 --shutdown --context prod --cluster prod-n1   # another cluster
kubesleep --import ./2026-12-20-maint.tar.gz                  # a tar copied by hand
source <(kubesleep --completion)                              # tab completion
kubesleep --help                                              # every option
```
