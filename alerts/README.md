**Confidentiality:** Public
**Status:** DRAFT - REVIEWED BY AI

# Alerts to issues

Alerts become GitHub issues for the Claude agent, which investigates them and fixes them with pull requests. There is
no service to run in the cluster and no repository in between: alerts go straight to the configuration repository of
the cluster they are about.

```text
Grafana alert rules ──webhook, custom payload, contact point chosen by the cluster label──┐
                                                                                            ├─> repository_dispatch on
Flux notification-controller ──githubdispatch, to its own cluster's repository────────────┘   the configuration repository
                                                                                                    │
                  .github/workflows/alerts.yaml ─> mac-k8s .github/workflows/alert-issues.yaml       │
                  (the repository's self-hosted runners, on the Kind cluster)  <────────────────────┘
                                                                    │  the Claude agent's GitHub App
                                                                    v
                  issue on the configuration repository, labelled alert and claude ─> the Claude agent there,
                  which raises issues on other repositories, e.g. pc-dae-voters/voters, when the fix belongs there
```

- **Grafana** does the detection, and the timing: a rule's pending period and the notification policy's `group_wait`
  delay raising an alert, `repeat_interval` repeats it while it fires, a rule's keep firing for delays its resolution.
- **Flux** reports failed reconciliations directly, with no metrics needed.
- **The workflow** turns each alert into an issue on the repository the event was sent to: it opens one for a new
  alert, comments while the alert is still firing, and closes the issue when it resolves.
- **The agent** does the diagnosis, and decides what to do: fix the configuration, or raise an issue on the repository
  the fix belongs in, e.g. an application's. Its workflow starts on issues its own App opens, and ignores its App's
  later comments and closing, so the status updates don't restart it.

## Which repository an alert goes to

Every metric and log already has a `cluster` label: VictoriaMetrics' `externalLabels` and Loki's `clusterName` in
pc-dae/observability, from the OTel `k8s.cluster.name` attribute. So nothing needs adding to the telemetry. The mapping
from cluster to configuration repository is in Grafana's notification policy, not in the payload template: there is one
contact point per configuration repository, whose URL names it, and the notification policy routes each
`cluster`, or each environment with a regular expression, to its repository's contact point. Alerts without a
`cluster` label, e.g. a rule's No data or Error alerts, go to the policy's default, e.g. a dev environment's
repository. Flux needs no mapping: each cluster's `Provider` points at its own configuration repository.

## Files

| File | Purpose |
| --- | --- |
| [`grafana/contact-point.yaml`](grafana/contact-point.yaml) | Grafana provisioning: the `github-aws-eks-voters` webhook contact point, whose custom payload is the `repository_dispatch` request. Copy it for each configuration repository. Needs Grafana 12 or later |
| [`grafana/notification-policy.yaml`](grafana/notification-policy.yaml) | Grafana provisioning: routes each cluster's alerts to its configuration repository's contact point, grouped by `cluster`, with the raise, repeat and resolve timings |
| [`flux/provider.yaml`](flux/provider.yaml) | A Flux `githubdispatch` `Provider` and `Alert` for the sources, Kustomizations and HelmReleases, sending to the cluster's own configuration repository |
| [`config-repo-workflow.yaml`](config-repo-workflow.yaml) | A configuration repository's alerts workflow, `.github/workflows/alerts.yaml` there |
| [`payload-test`](payload-test) | Renders the contact point's payload with Grafana's alerting library, the code Grafana runs |
| [`../.github/workflows/alert-issues.yaml`](../.github/workflows/alert-issues.yaml) | The reusable workflow a configuration repository's alerts workflow calls |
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

The issue asks the agent to investigate and fix the cause, or raise an issue on the repository the fix belongs in, and
allows it to judge: to say the alert is transient, already being fixed or not worth a change, or to remove the `claude`
label when a human should look at it.

**Duplicates.** The workflow's concurrency group is the Grafana notification group, or the Flux object, so two
notifications for the same alert are handled one after the other and the second finds the first's issue. GitHub keeps
at most one pending run per group: a newer notification replaces a pending one, which is safe because Grafana's
notification for a group carries the latest state of all its alerts.

## Set up

These are for a human, the agent can't create secrets or tokens. For each configuration repository, e.g.
`pc-dae-gitops/aws-eks-voters`:

1. **The alerts workflow.** Add `config-repo-workflow.yaml` as `.github/workflows/alerts.yaml`. The repository already
   has the `CLAUDE_AGENT_APP_ID` and `CLAUDE_AGENT_APP_PRIVATE_KEY` secrets for the agent, and the Claude agent App,
   with Issues read and write and Pull requests read, which the workflow needs.
2. **The runner scale set.** The workflow runs on the repository's own self-hosted runners,
   `<owner>-<repository>-runners`, e.g. `pc-dae-gitops-aws-eks-voters-runners`, or the scale set in its `runner`
   input, never on GitHub-hosted runners. That scale set already runs on the Kind cluster, which runs the agent's
   runners and isn't a cluster being watched. The job only calls the GitHub API, so it needs no `clusterReader`,
   `envFromSecrets` or BuildKit.
3. **The token for Grafana and Flux.** A fine-grained personal access token, or one owned by a machine user, with
   Contents read and write on the configuration repositories only, which `repository_dispatch` needs. App tokens
   expire after an hour, so Grafana can't hold one. Put it in Vault, and from there in the `GITHUB_ALERTS_TOKEN`
   environment variable of Grafana and the `token` key of the `github-alerts` secret in `flux-system`. **Contents
   write also lets the token push branches and tags to those repositories**, not only send events: the default
   branch's ruleset still stops it changing the default branch, and every change still needs a human's review, but
   keep the token to the repositories alerts go to, and rotate it like any other credential. A separate repository
   for the events would avoid this, at the cost of another repository and workflow.
4. **Grafana.** Provision `grafana/contact-point.yaml`, one contact point per configuration repository, with its
   `url`, and `grafana/notification-policy.yaml`, with a route per cluster or environment, and alert rules, see below.
5. **Flux.** In each cluster, apply `flux/provider.yaml` with the cluster's configuration repository as the
   `Provider`'s `address`. `${clusterName}` is substituted from `cluster-config`.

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
and on the rendered payloads, checks the Flux manifests with `kubeconform` and the configuration repositories' alerts
workflow with `actionlint`. CI runs it when any of these files change. `payload-test` pins Grafana's alerting library in its
`go.mod`, update it with Grafana.
