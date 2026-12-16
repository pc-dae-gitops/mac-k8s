**Confidentiality:** Public
**Status:** DRAFT - REVIEWED BY AI

# Alerts to issues

Alerts become GitHub issues for the Claude agent, which investigates them and fixes them with pull requests. There is
no service to run in the cluster:

```text
Grafana alert rules ──webhook, custom payload──┐
                                                ├─> repository_dispatch on the alerts repository
Flux notification-controller ──githubdispatch──┘        │
                                                        v
        alerts.yaml ─> mac-k8s .github/workflows/alert-issues.yaml (the alerts repository's self-hosted runners)
                                                        │  the Claude agent's GitHub App
                                                        v
                         issue on aws-eks-voters, voters, ... labelled alert and claude ─> the Claude agent
```

- **Grafana** does the detection, and the timing: a rule's pending period and the notification policy's `group_wait`
  delay raising an alert, `repeat_interval` repeats it while it fires, a rule's keep firing for delays its resolution.
- **Flux** reports failed reconciliations directly, with no metrics needed.
- **The workflow** turns each alert into an issue: it opens one for a new alert, comments while the alert is still
  firing, and closes the issue when it resolves.
- **The agent** does the diagnosis. Its workflow starts on issues its own App opens, and ignores its App's later
  comments and closing, so the status updates don't restart it.

## Files

| File | Purpose |
| --- | --- |
| [`grafana/contact-point.yaml`](grafana/contact-point.yaml) | Grafana provisioning: the `github-alerts` webhook contact point, whose custom payload is the `repository_dispatch` request. Needs Grafana 12 or later |
| [`grafana/notification-policy.yaml`](grafana/notification-policy.yaml) | Grafana provisioning: sends every alert to `github-alerts`, grouped by `repo`, with the raise, repeat and resolve timings |
| [`flux/provider.yaml`](flux/provider.yaml) | A Flux `githubdispatch` `Provider` and `Alert` for the sources, Kustomizations and HelmReleases |
| [`alerts-repo-workflow.yaml`](alerts-repo-workflow.yaml) | The alerts repository's workflow, `.github/workflows/alerts.yaml` there |
| [`payload-test`](payload-test) | Renders the contact point's payload with Grafana's alerting library, the code Grafana runs |
| [`../.github/workflows/alert-issues.yaml`](../.github/workflows/alert-issues.yaml) | The reusable workflow the alerts repository calls |
| [`../.github/actions/alert-issues`](../.github/actions/alert-issues) | Its action, `alert_issues.py`, and the script's tests |

## What happens to an alert

Each issue's body holds the alert's fingerprint, Grafana's, or for Flux a hash of the object's kind, namespace and
name, in an HTML comment. The workflow finds an alert's issue among the open issues labelled `alert`, rather than with
the search API, which lags.

| Alert | Open issue | Action |
| --- | --- | --- |
| firing | none | Opens an issue labelled `alert` and `claude`, with the alert's labels, annotations, values and links, and a link to the last closed issue for the same alert |
| firing | yes | Comments "Still firing." |
| resolved | yes | Comments and closes it, unless an open pull request refers to the issue, the `claude` label has been removed, so a human is looking at it, or `close-on-resolve` is false. Then it comments and leaves the issue open |
| resolved | none | Nothing |

No new issue is opened while `max-open-issues`, 10 by default, alert issues are open, so an alert storm can't flood
the agent. The workflow logs a warning for each alert it skips, and raises it on its next notification once there is
room.

Flux error events fire, and its info events with a reason ending `Succeeded` or `Ready`, e.g.
`ReconciliationSucceeded`, resolve. Other Flux info events are ignored.

The issue asks the agent to investigate and fix the cause, and allows it to judge: to say the alert is transient,
already being fixed or not worth a change, or to remove the `claude` label when a human should look at it.

**Duplicates.** The workflow's concurrency group is the Grafana notification group, or the Flux object, so two
notifications for the same alert are handled one after the other and the second finds the first's issue. GitHub keeps
at most one pending run per group: a newer notification replaces a pending one, which is safe because Grafana's
notification for a group carries the latest state of all its alerts.

**Routing.** An alert goes to the repository in its `repo` label, or the contact point's `repo` variable, or for Flux
the `Alert`'s `eventMetadata.repo`, else the workflow's `default-repo`. The repository must be `default-repo` or one of
`allowed-repos`, so whoever can send events can't raise issues anywhere else. The notification policy groups by `repo`,
so a notification is for one repository.

## Set up

These are for a human, the agent can't create repositories, secrets or tokens.

1. **The alerts repository.** Create an empty repository, e.g. `pc-dae-gitops/alerts`, and add
   `alerts-repo-workflow.yaml` as `.github/workflows/alerts.yaml`. Set its `default-repo` and `allowed-repos`.
   Give it the `CLAUDE_AGENT_APP_ID` and `CLAUDE_AGENT_APP_PRIVATE_KEY` secrets, as for the agent's repositories. A
   separate repository means the token Grafana and Flux hold can only write to it, not to the configuration repository.
2. **The runner scale set.** The workflow runs on the alerts repository's self-hosted runners,
   `<owner>-<repository>-runners`, e.g. `pc-dae-gitops-alerts-runners`, or the scale set in its `runner` input, never
   on GitHub-hosted runners. Add the scale set to the `apps.yaml` of the cluster that runs the agent's runners, the
   Kind cluster, like the other repositories' `*-local-runners` apps, with the alerts repository as `githubConfigUrl`,
   and install the runners' GitHub App on the alerts repository. The job only calls the GitHub API, so the scale set
   needs no `clusterReader`, `envFromSecrets` or BuildKit.
3. **The Claude agent App** must be installed on every repository alerts are raised on, with Issues read and write and
   Pull requests read, as it is for the agent. The workflow mints a token for one repository per run.
4. **The token for Grafana and Flux.** A fine-grained personal access token, or one owned by a machine user, with
   Contents read and write on the alerts repository only, which `repository_dispatch` needs. App tokens expire after
   an hour, so Grafana can't hold one. Put it in Vault, and from there in the `GITHUB_ALERTS_TOKEN` environment
   variable of Grafana and the `token` key of the `github-alerts` secret in `flux-system`.
5. **Grafana.** Provision `grafana/contact-point.yaml` and `grafana/notification-policy.yaml`, with the alerts
   repository in the contact point's `url`, and alert rules, see below. Add a `repo` label to rules whose alerts belong
   to another repository, e.g. the voters app's.
6. **Flux.** Apply `flux/provider.yaml` with the alerts repository's `address` and the `repo` for the cluster's
   configuration repository.

The Grafana, Flux and rule changes belong in the configuration repository, and the observability charts.

## Alert rules

Detection is only as good as the rules:

- **Kubernetes state:** kube-state-metrics, with the kubernetes-mixin rules as Grafana-managed rules, covers crash
  loops, image pull errors, OOM kills, pending pods and PVCs, stuck Deployments, StatefulSets and DaemonSets, failed
  Jobs and unhealthy nodes.
- **A broken pipeline makes no alerts:** set the rules to alert on No data and Error, and add a rule for metrics
  stopping arriving.
- **If Grafana is down nothing is raised.** Acceptable for a development cluster. If not, have Grafana ping an external
  heartbeat service.
- **The responding cluster is separate from the watched ones.** The workflow and the agent run on the Kind cluster's
  runners, which read the watched clusters and the observability backends. Alerts about a watched cluster are handled
  while it is broken, but while the Kind cluster is down no alert is handled: the runs queue until its runners are
  back, and GitHub cancels a job that waits more than 24 hours for a runner.

## Kind clusters

A Kind cluster has few resources to spare. Flux's notification-controller already runs on it, so the `Provider` and
`Alert` give it issues for failed reconciliations with no extra pods. For Kubernetes state alerts, it can send its
telemetry to the EKS cluster's VictoriaMetrics and Loki, see the README's Observability apps, and use that cluster's
Grafana, rather than running a stack of its own.

## Tests

```bash
bin/ci-alert-issues.sh
```

renders the payload with Grafana's library, `alerts/payload-test`, tests `alert_issues.py` against a stub GitHub API
and on the rendered payloads, checks the Flux manifests with `kubeconform` and the alerts repository's workflow with
`actionlint`. CI runs it when any of these files change. `payload-test` pins Grafana's alerting library in its
`go.mod`, update it with Grafana.
