# Scheduled sleep (Helm)

The Helm chart runs kubesleep **inside the cluster** as two CronJobs:

- **sleep:** puts the namespaces to sleep, saving the state in a new activity, `sleep-YYYYMMDD-HHMM`
- **wake:** restores the newest activity

The backups are kept on a PVC, so wake-up uses exactly what the sleep saved.

```sh
helm install kubesleep oci://ghcr.io/aice09/charts/kubesleep \
  --namespace kubesleep --create-namespace \
  --set namespaces='{shop,blog}' \
  --set timeZone=Asia/Manila
```

Run it once by hand, without waiting for the schedule:

```sh
kubectl -n kubesleep create job --from=cronjob/kubesleep-sleep sleep-now
kubectl -n kubesleep logs -f job/sleep-now
kubectl -n kubesleep create job --from=cronjob/kubesleep-wake wake-now
```

## Values

| Value | Default | Meaning |
|-------|---------|---------|
| `namespaces` | `[]` | Namespaces to put to sleep. On wake-up they're restored in this order. |
| `all` | `false` | Every namespace with something to stop. System and infrastructure namespaces, and the chart's own namespace, are always skipped. |
| `exclude` | `[]` | With `all`: leave these out |
| `sleep.schedule` / `wake.schedule` | `0 20 * * 1-5` / `0 7 * * 1-5` | Cron schedules |
| `sleep.enabled` / `wake.enabled` | `true` | Turn either one off, e.g. sleep only |
| `timeZone` | `""` (the controller's, usually UTC) | e.g. `Europe/Berlin` (Kubernetes 1.27+) |
| `wait`, `timeout` | `true`, `600` | Wait for pods to stop or be ready, and for how long |
| `extraArgs` | `[]` | More kubesleep options, e.g. `[--force]` |
| `persistence.size`, `.storageClass`, `.accessMode`, `.existingClaim` | `100Mi`, default, `ReadWriteOnce`, `""` | Where backups are kept. The PVC survives `helm uninstall`. |
| `image.repository`, `.tag`, `.pullPolicy` | `ghcr.io/aice09/kubesleep`, chart appVersion, `IfNotPresent` | |
| `rbac.create`, `serviceAccount.create`, `serviceAccount.name` | `true`, `true`, `""` | |
| `resources`, `nodeSelector`, `tolerations`, `affinity` | small requests, empty | |

## Permissions

The chart creates a ClusterRole with only what kubesleep reads and changes. It never creates or deletes objects.

| API group | Resources | Verbs |
|-----------|-----------|-------|
| core | namespaces, pods | get, list |
| apps | deployments, statefulsets | get, list, patch |
| apps | deployments/scale, statefulsets/scale | get, update, patch |
| apps | daemonsets | list (infrastructure check) |
| batch | cronjobs, jobs | get, list, patch |
| postgresql.cnpg.io | clusters, poolers, scheduledbackups | get, list, patch |
| keda.sh | scaledobjects, scaledjobs | get, list, patch |
| argoproj.io | applications | get, list (warning check) |

The same list is what a human user of the script needs. `kubesleep --check` tests it.

## Security

The pods run as user 1000 with a read-only root filesystem, no privilege escalation, all capabilities dropped and the `RuntimeDefault` seccomp profile.
