# Add a cluster

Save each cluster once under a short name. After that, `--cluster NAME` is the only thing you type: kubesleep uses that cluster's kubeconfig, context, SSH jump host and login command, and keeps its backups in a folder of the same name.

## The sequence

```sh
# 1. get the kubeconfig onto this machine (see "Where to run it")
scp ops@10.0.0.1:.kube/config ~/.kube/prod.yaml && chmod 600 ~/.kube/prod.yaml

# 2. save the cluster; this also runs --check
kubesleep --add-cluster prod --kubeconfig ~/.kube/prod.yaml
#    ...or through SSH, when only SSH is open
kubesleep --add-cluster prod --kubeconfig ~/.kube/prod.yaml --ssh ops@bastion.example.com
#    ...or with a login command, for clusters with expiring tokens
kubesleep --add-cluster prod --kubeconfig ~/.kube/eks.yaml --login "aws sso login --profile prod"

# 3. see your clusters
kubesleep --clusters

# 4. use it
kubesleep shop --shutdown --cluster prod --dry-run
kubesleep shop --shutdown --cluster prod --wait
kubesleep --restore --cluster prod --wait

# check it again any time (network, login, permissions)
kubesleep --check --cluster prod

# change it: add again with --force; forget it (backups stay)
kubesleep --add-cluster prod --kubeconfig ~/.kube/prod-new.yaml --force
kubesleep --remove-cluster prod
```

| Option for `--add-cluster` | Required | Meaning |
|----------------------------|----------|---------|
| `--kubeconfig FILE` | no (default: kubectl's default kubeconfig) | The kubeconfig for this cluster. kubesleep stores only its **path**, never the credentials. |
| `--context CTX` | no (default: that file's current context) | Which context in the file |
| `--ssh USER@HOST` | no | Go through an SSH tunnel via this host |
| `--login "CMD"` | no | Command that renews the login when it has expired |
| `--force` | no | Replace an existing cluster with the same name |

Saved clusters live in `$KUBESLEEP_DIR/clusters/NAME.conf`, which is a small text file you can read.

## What `--check` tests

```
▸ Checking cluster prod
  ✔ kubectl v1.36.4
  ✔ kubeconfig /home/me/.kube/prod.yaml · context kubernetes-admin@cluster.local
  ✔ SSH tunnel via ops@bastion.example.com (127.0.0.1:22393 → 10.0.0.1:6443)
  ✔ logged in as kubernetes-admin · cluster ID 3f1c9a2e-…
  ✔ may list namespaces
  ✔ may list pods in every namespace
  ✔ may update deployments.apps (scale) in every namespace
  ...
✔ ready to use
```

With NAMESPACE names (`kubesleep shop --check --cluster prod`), the rights are tested in those namespaces instead of everywhere. Use this when your user, or the Helm chart's service account, has RoleBindings in some namespaces only.

Every failing step says what to do next:

| Message | Cause | Fix |
|---------|-------|-----|
| `cannot open TCP host:6443 from here` | Firewall, VPN, or a different network or region | Open the port, connect the VPN, use `--ssh`, or run kubesleep next to the cluster |
| `SSH tunnel to … failed` | SSH itself fails, or the SSH host can't reach the API server | Try `ssh USER@HOST` by hand; check that the host can reach the `server:` address |
| `Login problem` | Expired or refused credentials | Log in again, or save `--login "CMD"` |
| `TLS problem` | The `server:` address isn't in the API certificate | Use the name or IP that is in the certificate. SSH tunnels handle this themselves. |
| `may not …` | The user lacks a permission | Grant it (see [RBAC](helm.md#permissions)) or use another user |

## Many clusters, one maintenance

One activity can hold several clusters. Each gets its own folder:

```sh
kubesleep shop --shutdown --activity 2026-12-20-maint --cluster prod
kubesleep shop --shutdown --activity 2026-12-20-maint --cluster staging
kubesleep --push --activity 2026-12-20-maint             # both clusters in one archive
kubesleep --restore --activity 2026-12-20-maint --cluster prod
kubesleep --restore --activity 2026-12-20-maint --cluster staging
```

Each cluster folder records the cluster's ID (the UID of its `kube-system` namespace). kubesleep refuses to restore a folder onto a different cluster, even if the context names are the same, which they are on every kubespray cluster.

## Without saving the cluster

You can also pass everything on each command line: `--kubeconfig`, `--context`, `--ssh`, `--login`. `--cluster NAME` then only names the backup folder. Saving the cluster is just shorter and harder to get wrong.
