# Where to run it

kubesleep only needs what `kubectl` needs: a kubeconfig and a network path to the cluster's API server, usually TCP port **6443**. Where you run it decides how you get those.

```mermaid
flowchart LR
  A[Your laptop / WSL] -- "1. direct: port 6443 open" --> K[(API server :6443)]
  A -- "2. SSH tunnel: port 22 to a jump host" --> J[Jump host / control-plane node] --> K
  A -- "3. ssh in, run kubesleep there" --> H[Host next to the cluster] --> K
```

| Option | When | What you need |
|--------|------|---------------|
| **1. Direct** | The API server is reachable from your machine (same network, VPN, or a firewall rule) | The cluster's kubeconfig on your machine, and TCP 6443 allowed from your IP |
| **2. SSH tunnel** (`--ssh`) | The cluster is in another network or region; only SSH is open | The kubeconfig on your machine, and SSH access to a host that can reach the API server |
| **3. On a host next to the cluster** | You prefer to keep kubeconfigs off laptops | SSH to that host; install kubesleep and keep the backups there |

## 1. Direct (laptop or WSL, firewall open)

1. **Copy the kubeconfig** from the cluster to your machine. On kubeadm and kubespray clusters it's `/etc/kubernetes/admin.conf` on a control-plane node, or `~/.kube/config` of the admin user:

    ```sh
    mkdir -p ~/.kube
    scp ops@10.0.0.1:.kube/config ~/.kube/prod.yaml
    chmod 600 ~/.kube/prod.yaml
    ```

2. **Check the `server:` line** in that file. It must be an address your machine can reach. Kubespray sometimes writes `https://127.0.0.1:6443` or an internal name; change it to the control-plane IP, the load balancer, or a DNS name that is in the API certificate.
3. **Open the network path:** allow TCP 6443 from your IP to the API server (cloud security group, firewall, VPN). On WSL, the traffic leaves through Windows, so the Windows firewall and VPN client apply too.
4. **Save the cluster and test it:**

    ```sh
    kubesleep --add-cluster prod --kubeconfig ~/.kube/prod.yaml
    ```

    `--add-cluster` runs `--check`, which tells you whether the port is reachable, the login works, and which permissions are missing.

!!! warning "Treat the kubeconfig like a password"
    An admin kubeconfig gives full control of the cluster. Keep it `chmod 600`, never commit it, and prefer a dedicated user with only the permissions kubesleep needs (see [Helm chart RBAC](helm.md#permissions) for the exact list).

## 2. SSH tunnel (cluster in another region, only SSH open)

Nothing has to be opened except SSH. kubesleep opens a tunnel for each run and closes it afterwards. TLS is still checked against the real API server name.

```sh
# works when 'ssh ops@bastion.example.com' works (keys, ~/.ssh/config)
kubesleep --add-cluster prod --kubeconfig ~/.kube/prod.yaml --ssh ops@bastion.example.com
kubesleep shop --shutdown --cluster prod
```

- **Jump host:** the SSH host can be a bastion or any control-plane node, as long as *it* can reach the `server:` address in the kubeconfig.
- **SSH options:** ports, keys and ProxyJump go in `~/.ssh/config`, and `--ssh` takes the Host alias:

    ```
    Host prod-bastion
      HostName 203.0.113.10
      User ops
      Port 2222
      IdentityFile ~/.ssh/prod_ed25519
    ```

    Then use `--ssh prod-bastion`.
- **Firewall:** only TCP 22 (or your SSH port) to the bastion must be open.

## 3. Install it on a host next to the cluster

Good for teams: one place, shared backups in `/var/lib/kubesleep`, and no kubeconfigs on laptops.

```sh
ssh ops@10.0.0.1                    # a control-plane node or admin VM
sudo install -m 755 kubesleep.sh /usr/local/bin/kubesleep
sudo install -d -m 2775 -g ops /var/lib/kubesleep
kubesleep --check                   # uses the host's kubeconfig
kubesleep shop --shutdown --activity 2026-12-20-maint --wait
kubesleep --push --activity 2026-12-20-maint     # copy the backup off the host
```

The [Examples](examples.md) page was captured this way, on a control-plane node.

!!! tip "Rebooting the host you run kubesleep on"
    If the maintenance reboots that same host, push the backup first (`--push`) or keep it on another machine.

## Login

Clusters authenticate in one of two ways. kubesleep handles both.

| Kubeconfig type | Example | What to do |
|-----------------|---------|------------|
| **Static credentials** | client certificate (kubeadm/kubespray admin.conf), service-account token | Nothing. `--check` shows `logged in as ...`. |
| **Login plugin** (`exec:` in the kubeconfig) | EKS (`aws`), GKE (`gke-gcloud-auth-plugin`), AKS (`kubelogin`), OIDC (`kubectl oidc-login`) | The plugin must be installed on the machine running kubesleep. When the token has expired, kubesleep can run your login command for you: `--login "aws sso login --profile prod"`. |

```sh
kubesleep --add-cluster eks-prod --kubeconfig ~/.kube/eks.yaml --login "aws sso login --profile prod"
```

When a call fails with an expired or refused login, kubesleep runs that command (interactively, in your terminal), then tries again. Without `--login` it stops and says that the login has to be renewed.

In the Docker image, login plugins aren't installed. Use static credentials there, or build your own image `FROM ghcr.io/aice09/kubesleep` that adds the plugin.
