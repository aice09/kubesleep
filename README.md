# k8s-ns-scale

Shut down one Kubernetes namespace by scaling it to zero, then bring it back exactly as it was.

```sh
./k8s-ns-scale.sh <namespace> --backup   [file]   # save state only
./k8s-ns-scale.sh <namespace> --shutdown [file]   # save state, then scale to 0
./k8s-ns-scale.sh <namespace> --restore  [file]   # scale up / resume from the file
```

The default file is `./<namespace>-backup.txt`. You need only `kubectl` with access to the namespace.

| Kind        | Saved             | `--shutdown`                  | `--restore`             |
|-------------|-------------------|-------------------------------|-------------------------|
| Deployment  | `spec.replicas`   | scale to 0                    | scale to the saved count |
| StatefulSet | `spec.replicas`   | scale to 0                    | scale to the saved count |
| CronJob     | `spec.suspend`    | suspend                       | saved value (resumes only the ones that were running) |
| Job         | `spec.suspend`    | suspend if running (its pods stop) | saved value (resumes the Job) |

The script deletes nothing. `--shutdown` will not overwrite an existing backup file, so if you run it twice the second run cannot replace your real replica counts with zeros.

Backup file format (plain text, one object per line):

```
# kind name value
Deployment web 3
StatefulSet db 1
CronJob nightly false
```

## Whole cluster

```sh
for ns in app1 app2 app3; do ./k8s-ns-scale.sh "$ns" --shutdown "backups/$ns.txt"; done
for ns in app1 app2 app3; do ./k8s-ns-scale.sh "$ns" --restore  "backups/$ns.txt"; done
```

Leave system namespaces (kube-system, CNI, storage, MetalLB, Argo CD) running.

## Caveats

- **Argo CD / Flux with self-heal** will scale workloads back up if `replicas` is in Git. Pause auto-sync for the app first.
- **Operators** (CloudNativePG, etc.) own their pods. Use the operator's own hibernate setting rather than this script.
- **HPA**: a Deployment scaled to 0 is not autoscaled until restored.
- **DaemonSets** and bare Pods are not handled.

## Test

`./test.sh` creates a scratch namespace on the current cluster, runs shutdown → second-shutdown → restore, checks every value, and deletes the namespace.
