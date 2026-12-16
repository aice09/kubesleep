# kubesleep

[![CI](https://github.com/aice09/kubesleep/actions/workflows/ci.yml/badge.svg)](https://github.com/aice09/kubesleep/actions/workflows/ci.yml)
[![Docs](https://img.shields.io/badge/docs-aice09.github.io%2Fkubesleep-blue)](https://aice09.github.io/kubesleep/)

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
✔ 2 namespace(s) awake (6 changes, 4s)
```

- **Nothing is deleted.** Deployments and StatefulSets go to 0, CronJobs and running Jobs are suspended, CNPG PostgreSQL is hibernated, and KEDA autoscalers are paused. Data and config stay.
- **The state is saved first**, in plain text, and restored exactly, in a safe order: databases first, CronJobs last.
- **Activities** group a maintenance window across namespaces and clusters. Push them to any Git repo, or pull them on another machine.
- **Many clusters:** save each one once with `--add-cluster`, and reach far-away clusters through SSH. kubesleep never restores onto the wrong cluster.
- **Safe by default:** plan first, confirmation, dry-run. It refuses system and infrastructure namespaces, warns about GitOps and operators that would undo the sleep, and re-runs are safe.

📖 **Documentation: https://aice09.github.io/kubesleep/** · [Examples with real output](EXAMPLES.md)

## Prerequisites

| | Script | Docker | Helm chart |
|---|---|---|---|
| **Needs** | bash 4.2+, kubectl, tar; git and ssh for `--push`/`--ssh` | Docker or Podman | Helm 3.8+, a default StorageClass |
| **Runs** | on your machine, a jump host or a control-plane node | anywhere Docker runs | inside the cluster, on a schedule |
| **Good for** | maintenance windows | trying it without installing anything | "dev sleeps every night" |

All three also need:

- **A working kubeconfig:** `kubectl get ns` works.
- **A network path to the API server:** TCP 6443, either directly or through SSH. See [Where to run it](https://aice09.github.io/kubesleep/where-to-run/).
- **Permissions:** to list namespaces and pods, and to patch and scale the workloads. `kubesleep --check` shows exactly what's missing.

## Install

**Script (manual binary)**

```sh
curl -fsSLo kubesleep https://github.com/aice09/kubesleep/releases/latest/download/kubesleep.sh
sudo install -m 755 kubesleep /usr/local/bin/kubesleep
echo 'source <(kubesleep --completion)' >> ~/.bashrc      # optional tab completion
```

**Docker**

```sh
docker run --rm -it -v ~/.kube:/home/kubesleep/.kube:ro -v kubesleep-state:/var/lib/kubesleep \
  ghcr.io/aice09/kubesleep:latest shop --shutdown --dry-run
```

**Helm** (sleep at 20:00, wake at 07:00 on weekdays)

```sh
helm install kubesleep oci://ghcr.io/aice09/charts/kubesleep -n kubesleep --create-namespace \
  --set namespaces='{shop,blog}' --set timeZone=Asia/Manila
```

Details: [Install](https://aice09.github.io/kubesleep/install/) · [Scheduled sleep (Helm)](https://aice09.github.io/kubesleep/helm/)

## Add a cluster

```sh
kubesleep --add-cluster prod --kubeconfig ~/.kube/prod.yaml                                # direct
kubesleep --add-cluster prod --kubeconfig ~/.kube/prod.yaml --ssh ops@bastion.example.com  # via SSH
kubesleep --add-cluster eks  --kubeconfig ~/.kube/eks.yaml --login "aws sso login"         # login that expires
kubesleep --clusters
kubesleep shop --shutdown --cluster prod
```

`--add-cluster` checks network, SSH, login and permissions, and says what to fix. See [Add a cluster](https://aice09.github.io/kubesleep/clusters/).

## Where to run it

| Situation | How |
|-----------|-----|
| **Same network** (or VPN, or firewall allows TCP 6443) | Copy the kubeconfig to your machine or WSL, then `--add-cluster`. |
| **Cluster in another network or region, only SSH open** | Copy the kubeconfig, and add `--ssh user@jump-host`. kubesleep tunnels the API through SSH for each run. |
| **Keep kubeconfigs off laptops** | Install kubesleep on a host next to the cluster (a control-plane node or admin VM), SSH in, and run it there. Push the backups to Git. |

See [Where to run it](https://aice09.github.io/kubesleep/where-to-run/).

## Usage

```sh
kubesleep shop blog --shutdown --activity 2026-12-20-maint --dry-run   # preview
kubesleep shop blog --shutdown --activity 2026-12-20-maint --wait      # sleep (asks first)
kubesleep --push --activity 2026-12-20-maint                           # copy the backup to Git
kubesleep --restore --activity 2026-12-20-maint --wait                 # wake up
kubesleep --status --activity 2026-12-20-maint                         # all as saved?
kubesleep --all --exclude monitoring --shutdown --dry-run              # whole cluster
kubesleep --help                                                       # every option
```

Backups go to any Git repo you choose:

```sh
kubesleep --set-repo git@gitlab.com:ops/k8s-state.git --repo-branch backups --repo-path k8s
```

See [Commands](https://aice09.github.io/kubesleep/usage/) · [Runbook](https://aice09.github.io/kubesleep/runbook/) · [Backups and Git](https://aice09.github.io/kubesleep/backups-git/)

## Development

`test/e2e.sh` runs against a real cluster. CI runs shellcheck, helm lint, Trivy (repo, image, chart, secrets), CodeQL, and an end-to-end test on kind with CNPG, KEDA and the Helm chart. See [Development and CI](https://aice09.github.io/kubesleep/development/) and [SECURITY.md](SECURITY.md).
