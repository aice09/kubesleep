# Development and CI

## Layout

| Path | What |
|------|------|
| `kubesleep.sh` | The whole tool (bash) |
| `chart/kubesleep/` | Helm chart (scheduled sleep and wake CronJobs) |
| `Dockerfile` | Image: Alpine, kubectl (checksum-verified), git, ssh; runs as uid 1000 |
| `test/e2e.sh` | End-to-end test against the current cluster |
| `test/chart.sh` | Helm chart test on kind |
| `test/sandbox.sh` | Full test inside a throwaway k3s pod on an existing cluster. **Runs a privileged pod in your current kube context:** use a test cluster only |
| `docs/`, `mkdocs.yml` | This site |

## Tests

```sh
test/e2e.sh                                              # 2 scratch namespaces, ~1 min
TEST_HPA=1 TEST_KEDA=1 TEST_CNPG=1 TEST_ALL=1 test/e2e.sh  # needs metrics-server, KEDA, CNPG
test/chart.sh                                            # on a kind cluster named "kubesleep"
```

`e2e.sh` creates two scratch namespaces and works in temporary folders. It deletes everything at the end, and changes nothing else in the cluster. It covers:

- every command
- push and pull through a local Git repo, including branch and path
- a path-traversal import that must be refused
- a restore onto the wrong cluster that must be refused
- the cluster registry
- the infrastructure guard
- with the optional parts on: an HPA, a KEDA ScaledObject and ScaledJob, and a CNPG Cluster whose data must survive hibernation, plus a Pooler and a ScheduledBackup

## CI

Every push and pull request runs `.github/workflows/ci.yml`:

| Job | Checks |
|-----|--------|
| **Lint** | `shellcheck -S warning`, `bash -n`, the completion script, `helm lint --strict`, `helm template`, and that the versions agree (script, chart, changelog) |
| **Docs** | `mkdocs build --strict` |
| **Trivy (files)** | vulnerabilities, misconfigurations (Dockerfile, Helm chart, workflows) and secrets in the repo; fails on HIGH/CRITICAL; results in the *Security* tab |
| **Image** | builds the image, smoke-tests it (version, help, runs as uid 1000), and Trivy-scans it; fails on fixable HIGH/CRITICAL |
| **End-to-end** | a kind cluster with CNPG, KEDA and metrics-server; runs `test/e2e.sh` with every optional part on, then `test/chart.sh` |

Also:

- **CodeQL** scans the workflows.
- **Dependabot** keeps the GitHub Actions (pinned by commit SHA), the base image and the docs tools up to date.
- **Docs** are deployed to GitHub Pages on every change.

## Release

1. Set the version in `kubesleep.sh` (`VERSION=`) and in `chart/kubesleep/Chart.yaml` (`version`, `appVersion`), and add a `## x.y.z` section to `CHANGELOG.md`.
2. Tag and push: `git tag v0.5.0 && git push origin v0.5.0`

The release workflow then:

- checks that the tag matches the script
- builds and pushes `ghcr.io/aice09/kubesleep:{0.5.0,0.5,latest}` for amd64 and arm64, with SBOM and provenance
- pushes the chart to `oci://ghcr.io/aice09/charts/kubesleep`
- creates a GitHub release with `kubesleep.sh` and the chart package
