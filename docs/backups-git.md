# Backups and Git

## Where backups live

The default folder is the first of these that applies:

1. `--dir DIR` or `$KUBESLEEP_DIR`
2. `/var/lib/kubesleep`, if it exists and you can write to it. This is the standard Linux place for an app's persistent state, and good for a shared admin host.
3. `~/.local/state/kubesleep`, the per-user standard location. No sudo needed.

Don't use `/tmp`: it is often cleared on reboot, and maintenance usually includes a reboot.

## Files on disk

```
/var/lib/kubesleep/
├── activities/
│   └── 2026-12-20-maint/                  one maintenance session
│       ├── prod-n1/                       one folder per cluster
│       │   ├── meta.txt                   cluster ID, context, API server, user, host, date
│       │   ├── log.txt                    every kubectl change made, with time and user
│       │   ├── shop.backup                one file per namespace
│       │   └── blog.backup
│       └── lab-n2/ ...
├── archives/2026-12-20-maint.tar.gz       made by --tar / --push
└── repo/                                  clone of the state repo (--push / --pull)
```

!!! warning "What an archive shows"
    `meta.txt` and `log.txt` hold the API server address, your user and host names, and every kubectl command kubesleep ran. All of it goes into the archive that `--push` sends, so push to a **private** repo. kubesleep creates its files readable by you only (umask 077).

A `.backup` file is plain text, `kind name value` per line:

```
# kubesleep 0.4.0 backup of namespace shop on prod-n1 (https://10.0.0.1:6443), 2026-12-20T01:00:00Z
# kind name value
CNPGCluster shop-db off
StatefulSet redis 1
Deployment web 3
CronJob nightly-report false
CronJob old-cleanup true
```

Don't keep backups in `/tmp`: it is often cleared on reboot, and maintenance usually means a reboot.

## Copy backups to Git

`--push` packs the activity into `<activity>.tar.gz`, commits it and pushes it. `--pull` gets it back on any machine. Any Git server works, over SSH or HTTPS, with the access you already use for `git push`.

```sh
kubesleep --push --activity 2026-12-20-maint --repo git@github.com:me/k8s-maintenance-state.git
kubesleep --pull --activity 2026-12-20-maint --repo git@github.com:me/k8s-maintenance-state.git
```

### Choose where it goes

| Option | Default | Example |
|--------|---------|---------|
| `--repo URL` | `--set-repo`, then `$KUBESLEEP_REPO` | `git@gitlab.com:ops/state.git`, `https://git.example.com/ops/state.git` |
| `--repo-branch BRANCH` | the repo's default branch | `kubesleep-backups` (created on first push if missing) |
| `--repo-path DIR` | `archives` | `k8s/prod` puts archives in `k8s/prod/<activity>.tar.gz` |

Save your choice once, so `--push` and `--pull` need nothing more:

```sh
kubesleep --set-repo git@github.com:me/k8s-maintenance-state.git --repo-branch backups --repo-path k8s
kubesleep --push --activity 2026-12-20-maint
```

The setting is stored in `$KUBESLEEP_DIR/repo.conf`. `--repo` on the command line, then `KUBESLEEP_REPO`, still take precedence when given.

### Providers and access

| Provider | URL | Access |
|----------|-----|--------|
| GitHub | `git@github.com:me/state.git` or `https://github.com/me/state.git` | SSH key, or HTTPS with `gh auth setup-git` / a fine-grained token with *Contents: read and write* on that one repo |
| GitLab | `git@gitlab.com:group/state.git` | SSH key, or a project access token with `write_repository` |
| Gitea / Forgejo / Bitbucket | the clone URL | SSH key, or an access token |
| Your own server | `ssh://git@git.internal/srv/state.git`, `file:///mnt/nfs/state.git` | SSH, or a shared folder |

Tips:

- **Keep the state repo private.** Archives contain only names and counts, never Secrets, but they still describe your systems.
- **Branch protection:** if the default branch is protected, use `--repo-branch kubesleep-backups`.
- **Separate repo:** use a repo of its own for backups, not your application or GitOps repo, so pushes never trigger deployments.
- **Clones:** kubesleep keeps one clone per repo URL in `$KUBESLEEP_DIR/repos/`.

### Without Git

`--tar` writes `$KUBESLEEP_DIR/archives/<activity>.tar.gz`. Copy it any way you like (scp, USB, object storage), then on the other side:

```sh
kubesleep --import ./2026-12-20-maint.tar.gz
```

`--import` and `--pull` accept only one activity folder of plain files. They refuse absolute paths, `..` and links, and never overwrite an existing activity without `--force`.
