**Classification:** Public
**Document Status:** Draft v0.8
**Review Status:** Unreviewed AI output

# Alerts to issues

Alerts become GitHub issues for the Claude agent, which investigates them and fixes them with pull requests. There is
no service to run in the cluster and no repository in between: alerts go straight to the configuration repository of
the cluster they are about.

```text
Grafana alert rules ──webhook, custom payload, contact point chosen by the cluster label──┐
vmalert rules ─> Alertmanager ──webhook data, alertmanager-alert──────────────────────────┤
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
- **Alertmanager**, with vmalert, which pc-dae/observability#11 adds to the `victoria-metrics` app, can send the
  alerts of rules evaluated outside Grafana, e.g. the kubernetes-mixin rules, the same way.
- **Flux** reports failed reconciliations directly, with no metrics needed. It has no pending period, so the workflow
  gives a Flux object a grace period before raising its issue, see below.
- **The workflow** turns each alert into an issue on the repository the event was sent to: it opens one for a new
  alert, keeps one comment up to date with when it last fired while the alert is still firing, and closes the issue
  when it resolves.
- **The agent** does the diagnosis, and decides what to do: fix the configuration, or raise an issue on the repository
  the fix belongs in, e.g. an application's. Its workflow starts on issues its own App opens, and ignores its App's
  later comments, edits to comments and closing, so the status updates don't restart it.

## Which repository an alert goes to

Every metric and log already has a `cluster` label: VictoriaMetrics' `externalLabels` and Loki's `clusterName` in
pc-dae/observability, from the OTel `k8s.cluster.name` attribute. So nothing needs adding to the telemetry. The mapping
from cluster to configuration repository is in Grafana's notification policy, not in the payload template: there is one
contact point per configuration repository, whose URL names it, and the notification policy routes each
`cluster`, or each environment with a regular expression, to its repository's contact point. Alerts without a
`cluster` label, e.g. a rule's No data or Error alerts, go to the policy's default, e.g. a dev environment's
repository. Flux needs no mapping: each cluster's `Provider` points at its own configuration repository, from the
cluster's `cluster-config`.

## Grafana's contact points and notification policy

These are Grafana configuration, so they belong in pc-dae/observability's `grafana` chart, which deploys Grafana, not
here. [pc-dae/observability#12](https://github.com/pc-dae/observability/issues/12) adds them as chart values: one
contact point per configuration repository, with its name, uid and repository, the clusters routed to each, the
default, and the grouping and timings. Each configuration repository's grafana app sets them for its environment, e.g.
from its `cluster-config`'s `GitHubOrg`, `GitHubRepo` and `clusterName`.

The contract between them is the dispatch request the contact point's custom payload renders: `event_type:
grafana-alert` and a `client_payload` with `source`, `group`, `receiver`, `status` and `alerts`.
[`../.github/actions/alert-issues/testdata`](../.github/actions/alert-issues/testdata) holds three requests that
Grafana's alerting library rendered from the template: firing, a grouped resolve and an alert without a `cluster`
label. `alert_issues.py` is tested on them, and the grafana chart's payload test renders the same cases.

## Alertmanager

Alertmanager's receiver, from pc-dae/observability#11, sends `event_type: alertmanager-alert` and a `client_payload`
with the same fields as Grafana's: `source: alertmanager`, `group`, the notification's group key, `receiver`, `status`
and `alerts`, each with Alertmanager's webhook fields, `status`, `fingerprint`, `labels`, `annotations`, `startsAt`,
`endsAt` and `generatorURL`. The issue's Source says Alertmanager and the receiver, and the alert's `runbook_url`
annotation, which the kubernetes-mixin rules set, is linked as its runbook, for Grafana's alerts too.

## New Relic

New Relic's workflows, whose webhook destination and payload template pc-dae/observability's `newrelic/terraform`
provisions, `templates/github-payload.hbs`, send `event_type: grafana-alert`, or the configured event type, and a
`client_payload` with the same fields as Grafana's and `source: newrelic`, issue #226. Each New Relic issue is one
alert: its `fingerprint` is the issue's ID, a UUID, its `labels` are the condition, `alertname`, the policy, the
severity and priority, and the issue's tags, with `cluster`, `namespace` and `pod` from the `k8s.*.name` tags, its
`generatorURL` is the issue's page, and `startsAt` and `endsAt` are epoch milliseconds. The issue's Source says New
Relic, it links the New Relic issue, and shows the times as RFC 3339. `testdata/newrelic-*.json` were rendered from
the template with Handlebars and New Relic's helpers, for the samples in the template's payload test: firing, resolved,
and an issue without tags. Update them together.

## Files

| File | Purpose |
| --- | --- |
| [`flux/secrets.yaml`](flux/secrets.yaml) | The ExternalSecret that makes the `github-alerts` secret from Vault's `${vaultSecretsPrefix}github-alerts` |
| [`flux/kustomization.yaml`](flux/kustomization.yaml) | The two, applied in every cluster by the `flux-alerts` Kustomization in `../local-cluster/release.yaml` |
| [`flux/provider.yaml`](flux/provider.yaml) | A Flux `githubdispatch` `Provider` and `Alert` for the sources, Kustomizations and HelmReleases. It sends to the cluster's own configuration repository, `https://${GitHubServer}/${GitHubOrg}/${GitHubRepo}`, substituted from `cluster-config` |
| [`../local-cluster/templates/namespace/flux-alerts.yaml`](../local-cluster/templates/namespace/flux-alerts.yaml) | An `Alert` in `flux-system` for each namespace's own sources, Kustomizations and HelmReleases, e.g. an app's `app-source-<app>` and `release-<release>` Kustomizations and HelmReleases, sending to the same `Provider`, see Every namespace's objects |
| [`config-repo-workflow.yaml`](config-repo-workflow.yaml) | A configuration repository's alerts workflow, `.github/workflows/alerts.yaml` there |
| [`../.github/workflows/alert-issues.yaml`](../.github/workflows/alert-issues.yaml) | The reusable workflow a configuration repository's alerts workflow calls |
| [`../.github/actions/alert-issues`](../.github/actions/alert-issues) | Its action, `alert_issues.py`, the script's tests and the Grafana and New Relic payloads in `testdata` |

## Every namespace's objects

An `Alert`'s event source without a `namespace` only matches objects in the `Alert`'s own namespace, and
notification-controller has no namespace wildcard, so the `Alert` in [`flux/provider.yaml`](flux/provider.yaml) only
covers `flux-system`, e.g. the `namespace-<namespace>` and `<app>-infra` Kustomizations. Each app's own objects are in
its namespace: the `app-source-<app>`, `app-config-<app>`, `app-<app>` and `release-<release>` Kustomizations, their
GitRepositories, OCIRepositories and HelmCharts, and the HelmReleases. So the namespace template,
`local-cluster/templates/namespace`, which every namespace's `namespace-<namespace>` Kustomization applies, also makes
an `Alert` named `github-alerts-<namespace>` in `flux-system`, with the same kinds, severity, `exclusionList` and
`eventMetadata`, whose event sources name the namespace, and which sends to the same `github-alerts` `Provider`. It
needs no `Provider`, secret or Vault policy in the namespace, and relies on notification-controller running without
`--no-cross-namespace-refs`, as it does here. `bin/ci-alert-issues.sh` checks the two `Alert`s match, and that every
namespace the apps ResourceSet makes Flux objects in has a namespace Kustomization applying the template. To check it
on a cluster:

```bash
kubectl get alerts.notification.toolkit.fluxcd.io -n flux-system
```

## What happens to an alert

Each issue's body holds the alert's fingerprint, Grafana's, Alertmanager's or New Relic's, or for Flux a hash of the object's kind, namespace and
name, in an HTML comment. The workflow finds an alert's issue among the open issues labelled `alert`, rather than with
the search API, which lags.

The body also holds the alert's key, which is the same for every notification of the same alert even when its
fingerprint changes: New Relic's fingerprint is its issue's ID, which is new for every incident. A New Relic alert's key
is a hash of the source and every label that is set, except those that change between incidents of the same alert:

- `severity`, `priority`, `id`, `state`, `status` and `reason`
- any whose name contains `incident`, `issue`, `containerId` or `containerImage`, e.g. `k8s.containerId`, which changes
  when the same pod's container restarts
- any whose name ends in `uid`, `state`, `status` or `reason` after a `.`, `_`, `/` or `-`, e.g. `k8s.status`,
  `container.state` and `controller-uid`
- any whose name ends in `agentVersion`, `integrationVersion`, `pod-template-hash`, `controller-revision-hash` or
  `pod-template-generation`, which New Relic copies from the entity's tags. Only these names, so a label such as
  `app.kubernetes.io/version`, which may tell alerts apart, stays in the key

So alerts with the same name that differ in any other label, e.g. their node, pod, deployment or mountpoint, have
different keys. A Grafana, Alertmanager or Flux alert's key is its fingerprint, which is already the same for every
notification of the same alert. The workflow finds a closed issue for the same alert by its key, or by its fingerprint
for an issue opened before keys were recorded.

| Alert | Open issue | Action |
| --- | --- | --- |
| firing, a Flux object in its grace period | none | Records when it was first seen, nothing else |
| firing, the same alert's issue closed less than `reopen-minutes` ago, 30 by default, and the agent is on it | none | Reopens that issue rather than opening another, issue #245, records the new fingerprint, so the new resolve closes it, and adds a "Firing again." comment with when it fired again and how many times it has been reopened, or edits the one it added before. It doesn't start the agent again: the agent is on it when its run's status comment says the run is going, started less than 3 hours ago, or finished less than `reopen-minutes` ago. So an alert flapping around its threshold, e.g. New Relic's `KubeNodeMemoryHigh` closing and opening a new incident every few minutes, gets one issue and one diagnosis, not one per flap, and the reopened issue still shows every notification. Reopening isn't counted against `max-open-issues`, as it starts no agent run. `reopen-minutes: 0` turns it off |
| firing | none | Opens an issue labelled `alert`, with the alert's labels, annotations, values and links, and a link to the last closed issue for the same alert, found by its key, then adds the `claude` label. Adding it after, as `raise-issue` does, starts the agent on the issue being opened: the agent's workflow ignores its own App adding a label |
| firing | yes | When the issue's most recent comment is the workflow's "Still firing." comment, edits it with the time the alert last fired, when it started firing again and how many notifications it has had, and the latest details, rather than adding another. Otherwise, e.g. the agent or a human has commented since, comments "Still firing.", so the latest status always follows the discussion. A still firing comment is the workflow App's comment that starts "Still firing.", or holds its `alert-still-firing` marker. When the edit fails it comments instead |
| resolved | yes | Comments and closes it, unless an open pull request refers to the issue, a human removed the `claude` label, so a human is looking at it, or `close-on-resolve` is false. Then it comments and leaves the issue open. When the agent removed its own label, to hand the issue to a human for a fix outside the repositories, e.g. unsealing Vault, it closes the issue: the alert resolving shows the fix has been made. It reads who removed the label from the issue's events |
| resolved | none | Nothing |
| a Flux object Ready again, on schedule or after an alert dispatch | yes | The `flux-recovery` job closes it, with the same rules as a resolved alert, when the object has been `Ready` for `flux-recovered-minutes`, 15 by default, and its alert hasn't fired for as long, see Objects that recover without a recovery event. When it leaves the issue open it doesn't comment, as it runs often |
| a Grafana alert no longer active, on schedule or after an alert dispatch | yes | The `flux-recovery` job closes it, with the same rules as a resolved alert, when Grafana no longer lists the alert as active and it last fired at least `grafana-resolved-minutes` ago, 10 by default, see Grafana alerts whose resolve is lost. When it leaves the issue open it doesn't comment |

No new issue is opened while `max-open-issues`, 10 by default, alert issues are open, so an alert storm can't flood
the agent. Reopening a flapping alert's issue isn't capped, as it doesn't start the agent and the alert would otherwise
have no issue, so a reopen can take the count above `max-open-issues`; new issues then wait until it is below it again. The workflow logs a warning for each alert it skips, and raises it on its next notification once there is
room.

## One alert at a time

Each alert issue starts an agent run, and each run's runner pod requests well over a gigabyte with its BuildKit
sidecar. A burst of alerts filled the kind cluster's node, so CI and CD runners waited `Pending` with `Insufficient
memory`, and `KubePodNotReady` alerts about those pods started more agent runs, issue #173. So the agent works on
`alert-concurrency` alert issues at a time, one by default, and queues the rest, oldest first, without dropping any.
A workflow `concurrency` group can't do it: GitHub keeps only one pending run per group and cancels the others, so a
burst would lose all but the last alert. The queue is kept in the issues' labels instead, which nothing cancels, by
[`../.github/actions/alert-issues/alert_queue.py`](../.github/actions/alert-issues/alert_queue.py):

| Label | Meaning |
| --- | --- |
| `alert-running` | The agent is working on the issue, it holds a slot |
| `alert-queued` | The issue waits for a slot |
| `alert-start` | The issue's turn has come, its agent run is starting. The agent's App adds it, so it starts the agent's workflow, whose `authorise` job lets only this label of the App's through |

1. The issue being opened starts the agent's workflow. Its `alert-slot` job, on the repository's general runners, as
   it only calls the GitHub API, gives the issue a slot when one is free and it is the oldest waiting, else labels it
   `alert-queued`, comments that it is queued and behind which issues, and the `agent` job doesn't run, so a queued
   alert never takes a Claude runner's memory. When two alert issues take the last slot at the same moment, each
   checks again after 10 seconds and the newer gives it back.
2. When the `agent` job finishes, however it finished, the `alert-release` job frees the slot and labels the oldest
   queued issue `alert-start`, which starts the agent's workflow on it, with the prompt the issue being opened would
   have had.
3. The alerts workflow's 15-minute schedule, and each alert dispatch the `alert-issues` job handles, runs the
   `alert-queue` job, on the general runners, which starts queued issues while slots are free, so the queue can't
   stall. Both free a slot whose issue has had no agent run going for
   15 minutes since it took the slot, e.g. a run whose `alert-release` job never ran.

A comment on an alert issue still starts the agent at once, and so does mentioning the agent on a queued issue. A
queued issue that closes, its alert resolved, leaves the queue with a comment saying a human can still mention the
agent, and one the agent has already answered leaves it without a run. `alert-concurrency`, on both the agent's
workflow and the alerts workflow, sets the number of slots, `0` turns the queue off. Non-alert issues and comments
aren't queued.

The same `alert-queue` job counts the open Flux and Grafana issues, and the `flux-recovery` job, on the Claude agent's scale set,
only runs when there are some, rather than starting a Claude runner pod every 15 minutes. On `schedule` and
`workflow_dispatch` it also runs when they couldn't be counted. It still needs that scale set when it runs: it reads the Flux objects with `kubectl`, and Grafana with the agent's Grafana settings, and the general runners have
neither.

Flux error events fire. Its info events resolve when their reason ends `Succeeded` or `Ready`, e.g. a HelmRelease's
`UpgradeSucceeded`, or their message starts `Health check passed`. Other Flux info events are ignored. The reusable
workflow's job ignores them too, in its `if`, so they start no runner: Flux sends every info event, e.g. each change
a Kustomization applies, dozens an hour, and each held one of the repository's general runners, which its CI needs.

**Kustomizations' recovery.** kustomize-controller v1.9 sends two events when a Kustomization recovers.
`ReconciliationSucceeded` carries commit status metadata, and notification-controller only sends those to Git and
generic providers, so a `githubdispatch` Provider never gets it. `Health check passed in ...` is sent only after a
failed health check, with the reason `Progressing`, and is what closes a Kustomization's issue, so the `Alert` in
[`flux/provider.yaml`](flux/provider.yaml) mustn't exclude it. A Kustomization that recovers from a failure other than
its health check, e.g. a build failure, sends no recovery event the workflow gets, see below.

**Objects that recover without a recovery event.** Some Flux objects never send a recovery event the workflow gets:

- a source, e.g. a `GitRepository`, that failed before it had an artifact, e.g. with `AuthenticationFailed` until
  Vault had its namespace's role, recovers with a `NewArtifact` event, `stored artifact for commit ...`, which the
  `Alert` excludes, as every new commit on every source would start a runner
- a `PatchOperationFailed` error, e.g. an etcd timeout, is a failed status patch, so `Ready` never became `False` and
  there is no recovery to send
- a Kustomization that recovers from a failure other than its health check, e.g. a build failure

So the configuration repository's workflow also runs every 15 minutes, and on `workflow_dispatch`, and its
`flux-recovery` job runs `alert_issues.py recover`, then and after the alert dispatches the `alert-issues` job handles: for each open Flux issue it reads the object, from the cluster in
the issue's metadata, with `kubectl get`, and closes the issue when the object is `Ready`, has reconciled its latest
generation, isn't suspended, has been `Ready` for `flux-recovered-minutes`, 15 by default, and its alert hasn't fired
for as long, the issue's creation or its "Still firing." comment's last edit, so a `PatchOperationFailed` object whose
stale `Ready` condition is still `True` stays open while its errors continue. The rules are a resolved alert's: an
open pull request referring to the issue, or a human having removed the `claude` label, keeps it open. Issues for an
object that no longer exists, or for a cluster the job can't read, are left for the agent or a human.

**Recovery after alert dispatches.** GitHub runs scheduled workflows far less often than they ask, hours apart rather
than every 15 minutes, so a Flux issue whose object had recovered stayed open for hours, and queued alert issues waited
as long, issue #208. So `alert-queue` and `flux-recovery` also run after each dispatch the `alert-issues` job handles,
the same events its `if` lets through, not Flux's info events it ignores, and the schedule is only a fallback. Flux
sends events in bursts, so after a dispatch `flux-recovery` only runs when it hasn't run for
`recovery-interval-minutes`, 10 by default, `0` for after every dispatch: `recover` records when it ran in the Actions
cache, `alert-queue`'s `flux-open` reads it, and `flux-recovery` only starts its Claude runner when it is due. A run
that waited in `flux-recovery`'s concurrency group behind another reads it again and does nothing when the other has
just run. `schedule` and `workflow_dispatch` always run it. A dispatch whose `alert-queue` failed doesn't run it, so a
failing GitHub API doesn't start a Claude runner for every event. As an object must have been `Ready` for
`flux-recovered-minutes`, its issue closes on the first dispatch, or scheduled run, after that.

**Repeated Flux errors.** A Flux object that keeps failing sends an error event on every retry, about every 30 seconds
for a Kustomization whose health check fails, and notification-controller's rate limit, which drops a repeat of the
same event for 5 minutes, doesn't drop them: kustomize-controller's message says how long the check took, `health
check failed after 80.707334ms: ...`, so no two messages are the same. Each one is a dispatch, and used to start two
runners from the general scale set, one for `alert-issues` and one for `alert-queue`, back to back while it failed,
issue #263. A repeat only edits the issue's still firing comment, or the grace period record, and changes nothing
`alert-queue` acts on, so `alert_issues.py handle` sets the `alert-issues` job's `queue` output to `false` when every
alert in the dispatch is such a repeat, still firing, in its grace period or over the cap, of a Flux object whose
dispatches ran `alert-queue` less than `queue-interval-minutes` ago, 10 by default, and `alert-queue`, and so
`flux-recovery`, doesn't run. When it last ran for the object is kept with its grace period record in the Actions
cache, so it needs `flux-grace-minutes` above `0`. Opening, reopening or closing an issue, Grafana's, Alertmanager's
and New Relic's alerts, and a failed `alert-issues` job always run it, and a persistently failing object still runs it
every `queue-interval-minutes`, so queued issues still start and recovered objects' issues still close. `0` runs it
after every dispatch. The `alert-issues` job itself still runs for each dispatch that gets through its concurrency
group, which keeps one run going and one pending per object, as the still firing comment's time is what `recover`
reads to see the object is still failing.

The job reads the runner's own cluster, and the EKS target cluster through `TARGET_KUBECONFIG` when the runner has
one, matching the issue's `cluster` to each cluster's `flux-system/cluster-config` `clusterName`. So it runs on the
Claude agent's scale set, `claude-<owner>-<repository>`, or `CLAUDE_AGENT_RUNNER`, which has `clusterReader` and
`targetReader`, not the repository's general one, which runs pull requests' CI and has no cluster access. Set the
reusable workflow's `recovery-runner` input to use another. `schedule`, `workflow_dispatch` and `repository_dispatch`
only run the default branch's workflow, so only reviewed code runs there.

**Grafana alerts whose resolve is lost.** Grafana's Alertmanager puts a resolved alert in only the first notification
after it resolves, and drops it from its group once that webhook is delivered, which is as soon as GitHub accepts the
`repository_dispatch`. The `alert-issues` job's concurrency group, one run per notification group, keeps only the newest
pending run, so when the runners are busy a newer notification cancels a pending run, and with it the only `resolved`
status Grafana sends for an alert: pc-dae-gitops/aws-eks-voters#449's stayed open after its pod was deleted, issue
#237. So `recover` also reads Grafana's active alerts, firing, silenced or inhibited, from
`/api/alertmanager/grafana/api/v2/alerts`, and closes each open issue whose body says `**Source:** Grafana` and whose
fingerprint isn't among them, with a resolved alert's rules, when its alert last fired at least
`grafana-resolved-minutes` ago, 10 by default, the issue's creation or its "Still firing." comment's last edit, so an
alert that has only just started firing, or a notification that was delayed, is never closed. It only reads issues
whose "Alert rule" link is on the Grafana it reads, its `appUrl`, the URL it is reached at or its active alerts'
`generatorURL`s, so another Grafana's issues on the same repository are left alone. When Grafana can't be reached, or
its answer doesn't parse, it warns and closes nothing. It reads Grafana at the runner's `CLAUDE_AGENT_GRAFANA_URL` with
its `GRAFANA_SERVICE_ACCOUNT_TOKEN`, a Viewer's, which the Claude agent's scale set already has for its Grafana MCP
server, and `CLAUDE_AGENT_GRAFANA_CA_FILE` when set, or the action's `grafana-url` input. Without a Grafana URL it leaves
the Grafana issues alone. `alert_issues.py reconcile-grafana` does only this, and with `DRY_RUN=true` prints what it
would close. Grafana keeps its alert state in its database across restarts, so its active alerts are complete; a
Grafana whose database was reset would, for a while, list none and the issues of alerts still firing would close, and
their next notification would open new ones.

The concurrency group stays as it is, as it still keeps two notifications for one alert from both opening an issue.

**Grace period.** Flux `Alert`s have no "for" duration: notification-controller sends each event as it happens. So a
Flux error event for an object without an open issue only raises one when the object is still failing
`flux-grace-minutes`, 5 by default, after its first error event, with no recovery in between. The first error event's
time is kept in the Actions cache, keyed by the object, and a recovery clears it. A record whose last error event is
more than 15 minutes older than the next is started again, as the object recovered without a recovery event the
workflow got. A failing object sends an error event on each retry, at least every 5 minutes, notification-controller's
duplicate suppression, so the issue is raised on the first error event after the grace period. Set
`flux-grace-minutes` to 0 to raise one on the first error event. Grafana's and Alertmanager's alerts have their own
pending periods, so they get none.

**Health check timeouts.** The Kustomizations that wait for their objects, in `local-cluster/release.yaml`,
`local-cluster/resourcesets/apps.yaml`, `local-cluster/core/charts/crc/release.yaml` and `resources/`, give their health
checks 3 minutes, not 30 seconds, so one whose GitRepositories or ExternalSecrets are still starting, at a cluster's
bootstrap or when Vault or the External Secrets Operator restarts, doesn't send an error event at all.

The issue asks the agent to investigate and fix the cause, or raise an issue on the repository the fix belongs in, and
allows it to judge: to say the alert is transient, already being fixed or not worth a change. The aim is that humans
only approve pull requests, issue #143, so the agent resolves alerts itself: it recovers what is stuck now with the
orchestration server's recovery actions, `cluster-action`, see `images/claude-orchestrator/README.md`, and fixes the
cause with a pull request. It removes the `claude` label for a human only for a step that neither can do, e.g. writing
to Vault with its root token, and then raises an issue to automate that kind of step, see Alert issues in
`.github/actions/claude-agent/agent-policy.md`.

**Duplicates.** The workflow's concurrency group is the Grafana or Alertmanager notification group, or the Flux object, so two
notifications for the same alert are handled one after the other and the second finds the first's issue. GitHub keeps
at most one pending run per group: a newer notification replaces a pending one, which is safe because Grafana's
and Alertmanager's notification for a group carries the latest state of all its alerts.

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
   `envFromSecrets` or BuildKit. The `flux-recovery` job reads the Flux objects, so it runs on the Claude
   agent's scale set, `claude-<owner>-<repository>`, which the repository already has for the agent, see Objects that
   recover without a recovery event.
3. **The GitHub App for Grafana, Flux and Alertmanager.** A dedicated App, e.g. `pc-dae-claude-mon`, with only the
   Repository permission **Contents: read and write**, which `repository_dispatch` needs, no webhook, installed only on
   the configuration repositories alerts go to. Not the Claude agent's App: that one can also write issues and pull
   requests, and a dispatch from a separate App only starts `alerts.yaml`, which raises the issue with the agent's App.
   Its App ID and private key go in Vault, and the configuration repository's `deploy-apps.sh` writes them there from
   environment variables in the human's bash profile, `GITHUB_CLAUDE_MON_APP_ID`,
   `GITHUB_CLAUDE_MON_APP_PRIVATE_KEY` and `GITHUB_CLAUDE_MON_APP_INSTALL_ID`, like the other App credentials in its
   `apps.yaml`. From there:
   - **Flux:** the `github-alerts` secret in `flux-system`, from Vault with the ExternalSecret in
     [`flux/secrets.yaml`](flux/secrets.yaml), holds `githubAppID`, `githubAppPrivateKey` and
     `githubAppInstallationOwner`, the account the App is installed on, e.g. `pc-dae-gitops`. This repository's
     `bin/secrets.sh` writes it to Vault, as `${VAULT_SECRETS_PREFIX}github-alerts`, when `GITHUB_CLAUDE_MON_APP_ID`
     and `GITHUB_CLAUDE_MON_APP_PRIVATE_KEY` are set, with `GITHUB_MGMT_ORG` as the owner, and the `flux-system` Vault
     policy, `write_vault_common_policies` in `bin/lib.sh`, reads it. Run `bin/secrets.sh` again after setting them.
     notification-controller, v1.9.4 here, looks the installation up from the owner and mints and renews the App's
     installation tokens itself, so no installation ID is needed.
   - **Grafana and Alertmanager** only take a static bearer token, so External Secrets Operator's `GithubAccessToken`
     generator mints one from the App's key every 30 minutes, with `permissions: {contents: write}` and
     `repositories` set to the configuration repositories, into a Secret that Grafana's alerting provisioning sidecar
     reloads, and Alertmanager reads as a `credentials_file`. Installation tokens last an hour, so the token is always
     valid. The generator, in External Secrets Operator v0.12.1 as in later versions, needs the App's **installation
     ID**: it doesn't look it up from the owner. It isn't secret, it is the number at the end of the installation's
     settings page URL, `https://github.com/organizations/<org>/settings/installations/<id>`, in the
     `GITHUB_CLAUDE_MON_APP_INSTALL_ID` variable.
   - **The App's IDs in cluster-config:** `setup.sh` puts `GITHUB_CLAUDE_MON_APP_ID` and
     `GITHUB_CLAUDE_MON_APP_INSTALL_ID` in the cluster's `cluster-config` ConfigMap, from
     [`resources/cluster-config.yaml`](../resources/cluster-config.yaml), as `claudeMonAppId` and
     `claudeMonAppInstallId`, empty when they aren't set. The configuration repository's grafana app takes the GitHub
     contact point's `alerting.github.app.appId` and `installationId` from them, as Flux substitutes only
     `cluster-config` and the app's `config` in release values. Neither is secret, the private key stays in Vault. Run
     `setup.sh` again after setting them.

   **Contents write also lets the App's tokens push branches and tags to those repositories**, not only send events:
   the default branch's ruleset still stops them changing the default branch, and every change still needs a human's
   review. But the tokens last an hour, belong to no one's account, and show up in the audit log as the App. Keep the
   App installed only on the repositories alerts go to, and rotate its private key like any other credential.
4. **Grafana.** Turn on the grafana chart's GitHub contact points in the configuration repository's grafana app, once
   pc-dae/observability#12 adds them, with a contact point for the repository and the clusters routed to it, and add
   alert rules, see below.
5. **Flux.** Nothing to do: every cluster applies `flux/`, the ExternalSecret, `Provider` and `Alert`, with the
   `flux-alerts` Kustomization in `local-cluster/release.yaml`. Its postBuild substitutes the `Provider`'s `address`
   and `${clusterName}` from the cluster's `cluster-config`, so it sends to the repository the cluster's configuration
   comes from. To check it on a cluster, after step 3:

   ```bash
   kubectl get externalsecret,secret -n flux-system github-alerts
   flux get alert-providers github-alerts
   ```

   **Optional until the App is set up.** `flux-alerts` is a Kustomization of its own with `wait: false`, rather than
   part of `flux-notifications`, which waits. In a cluster whose owner hasn't created the App, or run `secrets.sh`
   with its credentials, the Vault key is missing, so the `github-alerts` ExternalSecret and `Provider` aren't Ready
   and no alerts are sent, but `flux-alerts` and `flux-notifications` stay Ready and nothing else is affected.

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

tests `alert_issues.py` against a stub GitHub API, with Grafana, Alertmanager and Flux events, and on the Grafana
payloads in its `testdata`. It also builds
`flux/` with kustomize and checks the result with `kubeconform`, after substituting the `cluster-config` variables,
checks that the `Provider`'s address comes from `cluster-config`, that the namespace template's `Alert` matches it and every app namespace gets one, that the `flux-alerts` Kustomization applies `flux/`
without waiting, and that `bin/secrets.sh` writes the secret and the `flux-system` Vault policy reads it. It lints the configuration repositories' alerts workflow with `actionlint`, and checks it accepts Grafana's,
Alertmanager's and Flux's events, and is scheduled for the `flux-recovery` job, which runs `alert_issues.py recover` on the Claude agent's scale set when the `alert-queue` job counts open Flux issues, and after alert dispatches when it hasn't run for `recovery-interval-minutes`, with tests that `flux-open` and `recover` skip it while its last run is recent, issue #208. It tests the alert queue, `alert_queue.py`, against an in-memory GitHub: three alerts run one at a time, in turn, none dropped, two taking the last slot at once, stale slots, and closed or answered queued issues, and checks the queue's jobs and settings in both workflows. The tests check `recover` closes an issue whose object is `Ready`, and leaves open one that isn't, one whose alert fired recently, one a human took or an open pull request refers to, and one for a cluster it can't read, and that it closes a Grafana issue whose alert Grafana no longer lists as active, against a stand-in Grafana, and leaves open an active one, a new one, one another Grafana raised, Flux's, New Relic's and Alertmanager's, and all of them when Grafana can't be read or its answer doesn't parse, issue #237. The tests check a New Relic alert that resolves and fires again with a new issue ID, its testdata `newrelic-node-*.json`, reopens its issue, records the new fingerprint and closes it on the next resolve, and opens a new issue, linked to the old, after `reopen-minutes`, or when the agent isn't on it, and that alerts on other nodes or pods don't share an issue, issue #245. It checks the `Alert` doesn't exclude `Health check passed`, that every Kustomization
that waits gives its health checks at least 2 minutes, and that the action restores and saves the grace period record
at the path the script writes it to. CI runs it when any of these files change, or `bin/secrets.sh`, `bin/lib.sh`,
`local-cluster/release.yaml`, `local-cluster/resourcesets/apps.yaml`, `local-cluster/core/charts/crc/release.yaml`,
`resources/flux.yaml`, `resources/*-ks.yaml` or `local-cluster/templates/namespace`.

## AI Generation Disclosure

| Field | Value |
| --- | --- |
| AI Involvement | Co-authored, issue #143 edited "The issue asks the agent" under What happens to an alert, issue #173 added One alert at a time, issue #208 added Recovery after alert dispatches, issue #226 added New Relic, issue #237 added Grafana alerts whose resolve is lost, issue #245 added reopening a flapping alert's issue under What happens to an alert, issue #263 added Repeated Flux errors |
| AI Model | Claude Opus 5.5 (`claude-opus-5-5`) |
| AI Platform | Claude Code, in the Claude agent's GitHub Actions workflow |
| Human Accountable | Paul Carlton |
| Date of Generation | 02 January 2027 |
| Document Status | Draft v0.8 |
| Review Status | Unreviewed AI output |
| Classification | Public |
| Intended Audience and Distribution Scope | Maintainers of this repository and the configuration repositories it serves |
| Personal Data | No |
| Known Limitations | Describes the agent's intended behaviour, which depends on the model following its policy |

## Input Document Register

| Ref | Title | Type | Author/Source | Date | Classification | How Used |
| --- | --- | --- | --- | --- | --- | --- |
| IDR-001 | Self healing automation, issue #143 | Conversation | Paul Carlton | 27 December 2026 | Internal | The requirement |
| IDR-002 | Alert issues in pc-dae-gitops/aws-eks-voters, e.g. #223, #255, #256, #257, #261, #264, #265 | Conversation | Claude agent and alert workflow | 26 and 27 December 2026 | Internal | Why the agent handed alerts to humans |
| IDR-003 | `images/claude-orchestrator/README.md` | Repository document | This repository | 27 December 2026 | Internal | The recovery actions available |
| IDR-004 | AI Training Data / General Knowledge | AI Training Data / General Knowledge | Anthropic | June 2026 | Public | Flux HelmRelease and Kustomization fields, GitHub Actions concurrency groups |
| IDR-005 | Run alert-triggered Claude agent runs one at a time per cluster, issue #173, raised for pc-dae-gitops/aws-eks-voters#328 | Conversation | Claude agent in pc-dae-gitops/aws-eks-voters | 28 December 2026 | Internal | The requirement for One alert at a time |
| IDR-006 | Run flux-recovery and alert-queue on alert dispatches, issue #208, raised for pc-dae-gitops/aws-eks-voters#379 | Conversation | Claude agent in pc-dae-gitops/aws-eks-voters | 29 December 2026 | Internal | The requirement for Recovery after alert dispatches, and the evidence of GitHub's delayed schedule |
| IDR-007 | Claude agents: read New Relic with an API key, issue #226, raised for pc-dae-gitops/aws-eks-voters#405 | Conversation | Claude agent in pc-dae-gitops/aws-eks-voters | 30 December 2026 | Internal | The requirement for New Relic |
| IDR-008 | `newrelic/terraform/templates/github-payload.hbs` and `tests/payload/payload.test.mjs` | Repository document | pc-dae/observability | 30 December 2026 | Internal | New Relic's payload, and the samples the testdata was rendered from |
| IDR-009 | Grafana alert issues stay open when the run carrying the resolved notification is cancelled while pending, issue #237, raised for pc-dae-gitops/aws-eks-voters#449 | Conversation | Claude agent in pc-dae-gitops/aws-eks-voters | 31 December 2026 | Internal | The requirement for Grafana alerts whose resolve is lost, and the evidence of the cancelled runs |
| IDR-010 | Grafana's Alertmanager API, `/api/alertmanager/grafana/api/v2/alerts` and `/api/frontend/settings`, read with the agent's Viewer token | Web page | Grafana at https://grafana.kubernetes.local.internal | 31 December 2026 | Internal | The shape of its active alerts, and that their fingerprints are the webhook's |
| IDR-011 | Flapping New Relic alerts open a new issue and agent run per incident, issue #245, raised for pc-dae-gitops/aws-eks-voters#474 | Conversation | Claude agent in pc-dae-gitops/aws-eks-voters | 31 December 2026 | Internal | The requirement for reopening a flapping alert's issue, and the evidence of pc-dae-gitops/aws-eks-voters#471 to #474 and their labels |
| IDR-012 | Flux health-check retries send a dispatch every 30s, each starting runner pods, issue #263, raised for pc-dae-gitops/aws-eks-voters#567 | Conversation | Claude agent in pc-dae-gitops/aws-eks-voters | 02 January 2027 | Internal | The requirement for Repeated Flux errors, and the evidence of the Alerts runs and runner pods' CPU |
