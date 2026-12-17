# Install

There are three ways to run kubesleep. Pick the one that fits where you run it:

| Method | Best for | You need |
|--------|----------|----------|
| [Script (manual binary)](#script-manual-binary) | Your laptop, WSL, a jump host, a control-plane node | bash 4.2+, kubectl, tar; git and ssh for `--push`/`--pull`/`--ssh` |
| [Docker image](#docker) | Running without installing anything but Docker | Docker or Podman |
| [Helm chart](#helm-chart) | Sleeping namespaces on a schedule, from inside the cluster | Helm 3.8+, a cluster with a default StorageClass |

## Prerequisites

Whichever method you choose:

- **Access to the cluster:** a kubeconfig that works (`kubectl get ns` succeeds). See [Where to run it](where-to-run.md) when the cluster is in another network or region.
- **Permissions:** the user in the kubeconfig must be allowed to list namespaces and pods, and to patch and scale Deployments, StatefulSets, CronJobs and Jobs (plus CNPG and KEDA objects if you use them). `kubesleep --check` lists exactly what's missing.
- **Supported versions:** Kubernetes 1.24 or later (suspending Jobs). Tested on 1.36.

## Script (manual binary)

kubesleep is a single bash script.

=== "Linux / WSL"

    ```sh
    # 1. tools (Debian/Ubuntu shown; use your package manager)
    sudo apt-get install -y bash git tar openssh-client curl
    # kubectl, if you don't have it: https://kubernetes.io/docs/tasks/tools/
    curl -fsSLO "https://dl.k8s.io/release/$(curl -fsSL https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl"
    sudo install -m 755 kubectl /usr/local/bin/kubectl

    # 2. kubesleep
    curl -fsSLo kubesleep https://github.com/aice09/kubesleep/releases/latest/download/kubesleep.sh
    sudo install -m 755 kubesleep /usr/local/bin/kubesleep

    # 3. optional: shared state folder for a team, and tab completion
    sudo install -d -m 2775 -g "$(id -gn)" /var/lib/kubesleep
    echo 'source <(kubesleep --completion)' >> ~/.bashrc
    ```

=== "macOS"

    macOS ships bash 3.2, which is too old. Install a current bash first:

    ```sh
    brew install bash kubectl git
    curl -fsSLo kubesleep https://github.com/aice09/kubesleep/releases/latest/download/kubesleep.sh
    sudo install -m 755 kubesleep /usr/local/bin/kubesleep
    ```

    The script starts with `#!/usr/bin/env bash`, so the Homebrew bash is used once it is first in `PATH`.

=== "From a git clone"

    ```sh
    git clone https://github.com/aice09/kubesleep.git
    sudo install -m 755 kubesleep/kubesleep.sh /usr/local/bin/kubesleep
    ```

Check it:

```sh
kubesleep --version
kubesleep --check        # tests the current kubectl context
```

## Docker

The image `ghcr.io/aice09/kubesleep` contains bash, kubectl, git, ssh and kubesleep. It runs as user 1000, and its entrypoint is `kubesleep`.

```sh
docker run --rm -it \
  -v ~/.kube:/home/kubesleep/.kube:ro \
  -v kubesleep-state:/var/lib/kubesleep \
  ghcr.io/aice09/kubesleep:latest shop --shutdown --dry-run
```

- `~/.kube` is mounted **read-only**: the container only reads your kubeconfig.
- The named volume `kubesleep-state` keeps the backups between runs. **Without it the backups are lost when the container exits.**
- For `--ssh` or `--push` over SSH, also mount your keys: `-v ~/.ssh:/home/kubesleep/.ssh:ro`.
- If the API server is only reachable from the host network (VPN, `127.0.0.1`), add `--network host`.
- Your kubeconfig is usually readable by you only (mode 600), and the image runs as uid 1000. If your uid is not 1000, add `--user $(id -u):$(id -g)`. With **rootless Podman**, add `--userns=keep-id` instead.

A shell alias makes it feel like the script:

```sh
alias kubesleep='docker run --rm -it -v ~/.kube:/home/kubesleep/.kube:ro -v kubesleep-state:/var/lib/kubesleep ghcr.io/aice09/kubesleep:latest'
```

Tags: `latest`, `0.5`, `0.5.0`. Images are built for amd64 and arm64, and include an SBOM and provenance attestation.

## Helm chart

The chart runs kubesleep **inside the cluster** as two CronJobs: one puts namespaces to sleep, the other wakes them up. Use it for "dev and staging sleep at night and on weekends". For a one-off maintenance window, use the script.

```sh
helm install kubesleep oci://ghcr.io/aice09/charts/kubesleep \
  --namespace kubesleep --create-namespace \
  --set namespaces='{shop,blog}' \
  --set sleep.schedule='0 20 * * 1-5' --set wake.schedule='0 7 * * 1-5' \
  --set timeZone=Asia/Manila
```

See [Scheduled sleep (Helm)](helm.md) for all values.

!!! note "Not released yet"
    The image and chart are published by the release workflow when a version tag is pushed. Until the first release, build the image yourself: `docker build -t kubesleep .` in a clone.
