# Security

## Reporting a vulnerability

Please **don't open a public issue** for a security problem. Use GitHub's private reporting instead: *Security → Report a vulnerability* on this repository. You'll get an answer within a week.

## What kubesleep does and doesn't do

- **It changes only replica counts and suspend/pause fields.** It patches replicas, `spec.suspend`, `spec.instances` and the annotations `cnpg.io/hibernation` and `autoscaling.keda.sh/paused*`. It never creates or deletes cluster objects.
- **It stores no credentials.** `--add-cluster` saves the *path* to a kubeconfig, the context name, an SSH target and a login command. Keep the kubeconfig itself `chmod 600`.
- **Backups contain names and counts only.** They describe your workloads, so keep the Git repo you push them to private.
- **Archives from elsewhere are checked.** `--import` and `--pull` refuse absolute paths, `..`, links and special files. Each backup line is validated before any kubectl call.
- **The login command runs as you.** A `--login` command saved in `clusters/NAME.conf` is run with `bash -c` when a login expires. Only save commands you would type yourself, and protect `$KUBESLEEP_DIR` like your shell profile.
- **The Helm chart is least-privilege.** Its ClusterRole has only get, list, patch and scale on the kinds kubesleep handles. Its pods run non-root with a read-only root filesystem.

## Supply chain

- **GitHub Actions** are pinned to commit SHAs and updated by Dependabot.
- **Images** are built in CI, Trivy-scanned, and published with SBOM and provenance attestations.
- **kubectl** in the image is verified against its published SHA-256.
