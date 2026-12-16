# kubesleep

**Put Kubernetes namespaces to sleep for a maintenance window, then wake them up exactly as they were.**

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
✔ 2 namespace(s) awake (6 changes, 4s)
```

- **Nothing is deleted.** Workloads are scaled to 0, CronJobs suspended, PostgreSQL (CNPG) hibernated, KEDA paused. PVCs, Services, Secrets and config stay as they are.
- **The state is saved first**, in plain text. The restore puts back the exact replica counts, and leaves alone what was already off before.
- **Activities** group one maintenance window: any number of namespaces and clusters. Push them to Git and pull them on any machine.
- **Many clusters:** save each cluster once (`--add-cluster`), reach far-away ones through SSH, and kubesleep never restores onto the wrong cluster.
- **Safe by default:** it shows the plan and asks first. It refuses system and infrastructure namespaces, warns about things that would undo the sleep (GitOps, operators), and can be re-run safely.
- **Three ways to run it:** a single bash script, a Docker image, or a Helm chart that sleeps namespaces on a schedule.

## Quick start

```sh
curl -fsSLo kubesleep https://github.com/aice09/kubesleep/releases/latest/download/kubesleep.sh
sudo install -m 755 kubesleep /usr/local/bin/kubesleep

kubesleep --check                                   # can I reach the cluster, may I do this?
kubesleep shop --shutdown --dry-run                 # what would happen
kubesleep shop --shutdown --activity maint --wait   # sleep
kubesleep --restore --activity maint --wait         # wake up
kubesleep --status --activity maint                 # everything as saved?
```

Next: [Install](install.md) · [Where to run it](where-to-run.md) · [Add a cluster](clusters.md) · [Examples](examples.md)
