# Maintenance runbook

1. **Prepare:** let running Jobs finish. Pause GitOps auto-sync if it's on for the apps.
2. **Preview:** `kubesleep NS... --shutdown --activity A --dry-run`, or `--all`. Read the ⚠ lines.
3. **Shut down:** `kubesleep NS... --shutdown --activity A --wait`
4. **Copy off the host:** `kubesleep --push --activity A`
5. Do the maintenance.
6. **Wake up:** `kubesleep --restore --activity A --wait` (after `--pull` if you're on another machine). Name the namespaces to set the order: `kubesleep shared-db app1 app2 --restore ...`
7. **Verify:** `kubesleep --status --activity A`. It should end with `✔ all N objects as saved`.
8. **Re-enable:** turn GitOps auto-sync back on.

## Limits

- **Re-running a shutdown** reuses the first backup, so objects created after it aren't stopped by the re-run. Use a new activity for that.
- **Restore** sets the saved counts, even if someone changed them in Git during the window.
- **Other database operators** (Zalando, Crunchy, MongoDB…) and other autoscalers are only flagged by the "unknown operator" warning.
