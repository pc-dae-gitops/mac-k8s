> **Confidentiality:** Internal
> **Document Status:** DRAFT - UNDER REVIEW BY HUMANS

# Claude monitor

The Claude monitor closes the loop around the [Claude agent](../../README.md#claude-agent). It is a thin bridge from
alerts to GitHub issues: the cluster's alerting stack detects problems and the agent diagnoses them, and the monitor
only connects the two. It holds no alert rules, no timing logic and no LLM.

```text
 detection, always on, deterministic           bridge                       diagnosis, only once something fired
 ─────────────────────────────────────         ──────────────────           ──────────────────────────────────────
 kube-state-metrics, kubernetes-mixin ┐
 Flux, SLO burn rates, RED, Loki ruler ├─▶ Alertmanager ─▶ POST /alerts ─▶ GitHub issue ─▶ Claude agent, on its runner,
 Grafana, New Relic, Splunk alerts    ┘    (for, group_by,  one issue per   labelled       reads the cluster and the
                                            repeat_interval, alert group     claude         backends, comments or opens
 k8s mode, for clusters without a stack ──▶ inhibit, silence)                               a pull request for a human
```

- **Detection** belongs in the alerting stack, as code: the alert rules' `for:`, Alertmanager's `group_by`,
  `group_wait`, `repeat_interval`, `send_resolved`, inhibitions and silences decide what is worth an issue and when.
- **The bridge**, this service, turns each alert group into one issue on the repository where the fix lives, comments
  on it while the group fires and closes it when the group resolves.
- **Diagnosis** is the Claude agent's job, on the issue, where everything it does is recorded and reviewed. It runs on
  its own runner, which can read the cluster, so the monitor needs no Claude credentials and no access beyond GitHub
  issues.

The application is this directory, a Go service. The CD workflow builds and pushes its image, see
[CD](../../README.md#cd). Its chart is `local-cluster/apps/claude-monitor/chart`, deployed as an app from the
configuration repository's `apps.yaml`, see [Deploying it](#deploying-it).

## What it does with an alert

For each alert group, keyed on Alertmanager's or Grafana's `groupKey`, or on the `id` of a generic alert:

| The notification | The bridge |
| --- | --- |
| Firing, and the cluster has no open issue for the group in that repository | Raises an issue: the group's summary, description, `runbook_url`, its alerts with their labels and source links, and a marker, `<!-- claude-monitor cluster=... source=... key=... -->`. Its labels come from the severity's [route](#routes). Unless the cluster already has `maxOpenIssues` open in that repository, the group is then raised when Alertmanager sends it again |
| Firing, with an open issue | Comments `Still firing` with the group's current alerts. Alertmanager sends a group again every `repeat_interval`, and when its alerts change |
| Resolved, with an open issue | Comments `Resolved`, and closes the issue, `onResolved: close`, or leaves it open for the agent or a human, `onResolved: comment` |
| The Watchdog alert, `watchdog.alertName` | Records it, never raises it, see [Watching the watcher](#watching-the-watcher) |

The bridge finds its issues on GitHub every time, by the `claude-monitor` label and the marker, so it keeps no state
and a restart loses nothing. If someone closes an issue while its group still fires, the next notification raises a new
one. If the bridge can't reach GitHub it answers `503`, and Alertmanager retries the notification.

### Routes

The alert's `severity` label, or the sender's priority, picks a route: `critical`, `error`, `high`, `page`, `p1` and
`p2` are critical, `info`, `low`, `none`, `p4` and `p5` are info, anything else is a warning.

| Route | Default | Meaning |
| --- | --- | --- |
| `critical` | raise, agent, `needs-human` label | For a human and the agent. Add `assignees`, e.g. whoever is on call, to notify them |
| `warning` | raise, agent | For the agent only |
| `info` | not raised | Left to the alerting stack and a scheduled review |

```yaml
routes:
  critical:
    labels: [needs-human]
    assignees: [on-call-login]
  warning:
    agent: false   # raise warnings for humans only, without the claude label
```

### Repositories

An alert's `repo` label, `repoLabel`, names the repository its issue goes to, where the fix lives: `owner/repo`, or
`repo` for a repository of `configRepo`'s owner. For example, the voters application's alert rules would have
`repo: pc-dae-voters/voters`, and the platform's alert rules none, so their issues go to the configuration repository.
Only `configRepo` and the repositories listed in `repositories` are allowed. An alert naming another repository goes to
`configRepo`, with a note. The GitHub App must be installed on each repository.

### Watching the watcher

If alerting itself stops, no alert reaches the bridge and nothing looks wrong. So the stack sends an always firing
alert, e.g. the kubernetes-mixin's `Watchdog`, routed to the bridge with a short `repeat_interval`. With
`watchdog.timeout` set, the bridge raises a critical issue when the Watchdog hasn't arrived for that long, and resolves
it when the Watchdog arrives again. Set the timeout to a few times the Watchdog route's `repeat_interval`, e.g. 5m and
30m.

### Avoiding loops

The agent's own fixes can make alerts fire, e.g. a rollout restarting pods. Keep these out of the issues in the
alerting stack: give rules `for:` durations longer than a rollout, and inhibit alerts while a rollout is in progress.
The bridge's cap on open issues, and its one issue per group, limit the damage when that fails.

## The k8s mode, the fallback

A cluster without an alerting stack, such as kind-local today, has no rules to send alerts. For one of those, `modes:
[k8s]`, or `[alerts, k8s]`, makes the monitor check the cluster through the Kubernetes API every `k8s.interval` and
send what it finds to the bridge as alerts. It finds:

- pods in `CrashLoopBackOff`, `ImagePullBackOff`, `ErrImagePull`, `CreateContainerConfigError` and the like
- containers restarting or `OOMKilled` more than `k8s.restartThreshold` times
- pods and volume claims pending for longer than `k8s.pendingAfter`
- Deployments past their progress deadline, StatefulSets not ready and DaemonSets with unavailable pods
- Jobs that failed in the last day
- nodes that aren't ready, or are under memory, disk or PID pressure
- Flux Kustomizations, HelmReleases and sources whose `Ready` is `False`

A Deployment's pods with the same problem count as one problem. Because there is no rule engine, the k8s mode times
each problem the way a rule and Alertmanager would. A problem fires once it has lasted `k8s.for`, and is sent again
every `k8s.repeatInterval`. Once it has been gone for `k8s.keepFiringFor`, it is resolved. If the checks fail 3 times
running, that is an alert of its own. After a restart, the k8s mode carries on with its open issues, so problems that
have gone are still resolved.

Once the cluster has an alerting stack, use its rules instead: kube-state-metrics with the kubernetes-mixin rules cover
everything above, and Flux exposes each object's readiness as a metric.

## Configuration

`config.yaml`, the chart's `config` value, with `clusterName` and `configRepo` added by the chart. Every setting:

| Setting | Default | Meaning |
| --- | --- | --- |
| `clusterName` | `CLUSTER_NAME` | The cluster, in each issue's title and marker |
| `configRepo` | `CONFIG_REPO` | `owner/repo`, the configuration repository, where issues go unless an alert's repo label says otherwise |
| `repositories` | none | Other repositories, `owner/repo`, alerts may send their issues to |
| `repoLabel` | `repo` | The alert label naming its repository |
| `issueLabel` | `claude` | The Claude agent's label |
| `monitorLabel` | `claude-monitor` | The monitor's own label, on every issue it raises |
| `modes` | `[alerts]` | `alerts`, the webhook, and `k8s`, the fallback |
| `maxOpenIssues` | `10` | At most this many open monitor issues for the cluster in each repository |
| `onResolved` | `close` | `close` the issue when its alert is resolved, or only `comment` |
| `routes.<severity>` | see [Routes](#routes) | `raise`, `agent`, `labels` and `assignees` for `critical`, `warning` and `info` alerts |
| `watchdog.alertName`, `watchdog.timeout` | `Watchdog`, `0s`, off | See [Watching the watcher](#watching-the-watcher) |
| `k8s.interval` | `30s` | How often the k8s mode checks the cluster |
| `k8s.for`, `k8s.keepFiringFor`, `k8s.repeatInterval` | `5m`, `5m`, `4h` | The k8s mode's timing, as an alert rule and Alertmanager would have it |
| `k8s.namespaces`, `k8s.excludeNamespaces` | all, none | The namespaces checked |
| `k8s.restartThreshold` | `3` | Restarts before a restarting container is a problem, if its last was in the last 15 minutes |
| `k8s.pendingAfter` | `5m` | How long a pod or volume claim may be pending |
| `k8s.flux` | `true` | Check Flux objects |
| `github.apiURL` | `https://api.github.com` | For GitHub Enterprise Server |
| `github.appID`, `github.installationID` | `GITHUB_APP_ID`, `GITHUB_APP_INSTALLATION_ID` | The App, its installation is looked up if not given |

## The GitHub App

The monitor raises issues as its own GitHub App, so its issues can be told apart from people's and the agent's. Create
the App in the organisation that owns the configuration repository, e.g. `pc-dae-gitops`:

| Setting | Value |
| --- | --- |
| Name | `pc-dae-claude-monitor`. Its bot, `pc-dae-claude-monitor[bot]`, is the Claude agent workflow's default `trusted-issue-bots`, see below. Another name needs `trusted-issue-bots` set in the configuration repository's `claude.yaml` |
| Homepage URL | `https://github.com/pc-dae-gitops/mac-k8s/tree/main/images/claude-monitor` |
| Webhook | Off, untick Active |
| Repository permissions | Issues: Read and write. Metadata: Read-only, which GitHub requires. Nothing else |
| Organisation and account permissions | None |
| Where can it be installed | Any account, to raise issues on another organisation's repositories, e.g. `pc-dae-voters/voters`. Otherwise only this account |

Then generate a private key and install the App on the configuration repository and on the `repositories`. The App
ID is on the App's page. The installation ID is optional.

The Claude agent's workflow, `.github/workflows/claude-agent.yaml`, starts the agent for an issue that a trusted bot
opens with the `claude` label, `trusted-issue-bots`. It doesn't start the agent for the bot's comments or labels, so
the agent starts once per raised issue, not for each update. An issue raised without the `claude` label doesn't start
the agent at all, e.g. a route with `agent: false`.

## Deploying it

Add the app to the configuration repository's `apps.yaml`, the cluster's, e.g. `local-cluster/apps/inputs/apps.yaml`:

```yaml
      - name: claude-monitor
        namespace: claude-monitor
        source:
          sourceSecret: gitops-read
        secrets:
          claude-monitor-github:
            app-id: ${CLAUDE_MONITOR_APP_ID}
            private-key: ${CLAUDE_MONITOR_APP_PRIVATE_KEY}
          claude-monitor-alerts:
            token: ${CLAUDE_MONITOR_ALERTS_TOKEN}
          gitops-read:
            username: git
            password: ${GITHUB_TOKEN_GITOPS_READ}
        releases:
          - name: claude-monitor
            chart: ./local-cluster/apps/claude-monitor/chart
            values:
              clusterName: ${clusterName}
              configRepo: ${GitHubOrg}/${GitHubRepo}
              alerts:
                tokenSecretName: claude-monitor-alerts
              config:
                modes: [alerts]        # [k8s] for a cluster without an alerting stack
                repositories: [pc-dae-voters/voters]
                watchdog:
                  timeout: 30m
```

Set `CLAUDE_MONITOR_APP_ID`, `CLAUDE_MONITOR_APP_PRIVATE_KEY` and `CLAUDE_MONITOR_ALERTS_TOKEN` in your bash profile.
The token can be any long random string, e.g. from `openssl rand -hex 32`. Then run `deploy-apps.sh`, which writes them
to Vault. Run only one monitor per cluster. The image's default tag is the chart's `image.tag`, the released
`images/claude-monitor/VERSION`. The chart only creates the monitor's read-only ClusterRole, and mounts its
ServiceAccount token, when `modes` has `k8s`.

Check it with its status page, which shows the webhook's notifications, the bridge's latest decisions, the Watchdog and
the k8s mode's problems:

```bash
kubectl -n claude-monitor port-forward svc/claude-monitor 8080 &
curl -s localhost:8080/status | jq .
```

And see what the k8s mode would find, without GitHub, by checking once:

```bash
kubectl -n claude-monitor exec deploy/claude-monitor -- claude-monitor -poll -config /etc/claude-monitor/config.yaml
```

## Sending it alerts

`POST http://claude-monitor.claude-monitor.svc:8080/alerts`, with the token as `Authorization: Bearer <token>` or
`?token=<token>`. Set `ingress.enabled` and `ingress.host` for senders outside the cluster. The ingress only routes
`/alerts`.

- **Alertmanager**, or vmalert's: a receiver for the alerts the agent should see, and the Watchdog:

  ```yaml
  route:
    receiver: default
    routes:
      - receiver: claude-monitor
        matchers: [alertname = Watchdog]
        repeat_interval: 5m
      - receiver: claude-monitor
        matchers: [severity =~ "critical|warning"]
        group_by: [alertname, namespace, repo]
        group_wait: 1m
        repeat_interval: 4h
  receivers:
    - name: claude-monitor
      webhook_configs:
        - url: http://claude-monitor.claude-monitor.svc:8080/alerts
          send_resolved: true
          http_config:
            authorization:
              credentials_file: /etc/alertmanager/secrets/claude-monitor-alerts/token
  ```

  Give each alert rule a `summary`, a `description` and a `runbook_url` annotation. The issue starts from them, and so
  does the agent.
- **Grafana**: a contact point of type Webhook, with the URL above, Authorization header scheme `Bearer` and the token
  as its credentials, and a notification policy routing the alerts to it. Grafana's payload is Alertmanager's.
- **New Relic**: a workflow with a Webhook destination and this payload template:

  ```json
  {"id": {{ json issueId }}, "status": {{ json state }}, "title": {{ json annotations.title.[0] }},
   "severity": {{ json priority }}, "url": {{ json issuePageUrl }}}
  ```

  `ACTIVATED` fires, `CLOSED` resolves, and `CRITICAL` or `HIGH` priority is critical. Check the variable names in the
  workflow's template editor, because this hasn't been tried against New Relic yet.
- **Splunk**: an alert action Webhook to the URL, with `?token=<token>`. Splunk doesn't send resolved notifications, so
  its issues stay open until the agent or a human closes them.
- **Anything else**: `{"id": "...", "status": "firing" | "resolved", "title": "...", "description": "...",
  "severity": "critical" | "warning" | "info", "labels": {...}, "url": "..."}`, or a list of them.

## Development

```bash
make test                                # gofmt, go vet and the tests with the race detector
bin/ci-claude-monitor.sh origin/main     # from the repository's root, what CI runs: the tests, the image, the chart
                                         # and the webhook end to end against a stub GitHub API
go run . -config config.yaml -check      # the configuration with its defaults
go run . -config config.yaml -poll       # the k8s mode's checks, once, with your kubeconfig
make kind-push                           # build and push to a kind cluster's local registry, then set imageOverride
```

## Limitations

- It hasn't run in a cluster with a GitHub App yet. The tests use stubs of the GitHub API, and the end to end test runs
  the binary against one.
- A group's issue keeps the labels it was raised with. If the group's severity changes while the issue is open, the
  issue doesn't change route.
- An open issue that someone edits so its marker is gone is no longer the monitor's, and the next notification raises
  a new one.
