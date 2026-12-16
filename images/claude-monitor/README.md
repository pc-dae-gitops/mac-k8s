> **Confidentiality:** Internal
> **Document Status:** DRAFT - REVIEWED BY AI

# Claude monitor

The Claude monitor closes the loop around the [Claude agent](../../README.md#claude-agent): the agent answers issues
with comments and pull requests, the monitor watches a cluster and raises the issues. It runs in the cluster, finds
problems, waits to see whether they clear by themselves, and asks Claude whether, and what, to report. It raises the
issues on the cluster's configuration repository, e.g. `pc-dae-gitops/aws-eks-voters`, labelled `claude`, so the
repository's Claude agent picks them up, updates them while the problem lasts and closes them when it has gone.

```text
 Kubernetes API ─┐
 metrics backend ─┤  sources ──▶ tracker ──▶ Claude triage ──▶ GitHub issue ──▶ Claude agent ──▶ pull request
 logs backend ────┤  (modes)     (delays)    (claude -p)       (GitHub App)     (claude label)    (human review)
 alert webhooks ──┘
```

The application is this directory, a Go service, its image is built and pushed by the CD workflow, see
[CD](../../README.md#cd), and its chart is `local-cluster/apps/claude-monitor/chart`, deployed as an app from the
configuration repository's `apps.yaml`, see [Deploying it](#deploying-it).

## Modes

`modes` lists the active modes, `alerts` only by default. Every mode feeds the same tracker and triage.

| Mode | Source | Finds |
| --- | --- | --- |
| `k8s` | The Kubernetes API, polled every `interval` | Pods in `CrashLoopBackOff`, `ImagePullBackOff`, `ErrImagePull`, `CreateContainerConfigError` and the like, containers restarting or `OOMKilled` more than `k8s.restartThreshold` times, pods and volume claims pending longer than `k8s.pendingAfter`, Deployments past their progress deadline, StatefulSets not ready, DaemonSets with unavailable pods, Jobs that failed in the last day, nodes not ready or under memory, disk or PID pressure, and Flux Kustomizations, HelmReleases and sources whose `Ready` is `False`. A Deployment's pods with the same problem are one problem |
| `metrics` | A Prometheus compatible query API: VictoriaMetrics, Mimir or Prometheus | Each series a rule's instant query returns. The default rules: containers restarting, scrape targets down, node filesystems over 90% full and node CPU over 90% busy, from the kube-state-metrics and node-exporter metrics the otel collectors scrape |
| `logs` | Loki | Each series a rule's LogQL metric query returns, with the latest matching lines. The default rule: a service logging more than 20 errors, panics or exceptions in 5 minutes |
| `alerts` | `POST /alerts`, a webhook | Each firing alert, until it is resolved: Alertmanager and Grafana webhooks, Splunk alert webhooks, and a generic format for New Relic and others, see [Alerts](#alerts) |

### Working out the monitoring approach

The monitor looks at what runs in the cluster, every 5 minutes until it finds it:

- `metrics` and `logs` need OpenTelemetry collectors, a running pod with an `opentelemetry-collector` image, unless
  `ignoreCollectors` is set, and a backend. The backend is `url` if set, otherwise the first Service it finds: a
  VictoriaMetrics `vmsingle-*` or `vmselect-*`, a Mimir `*query-frontend` in a `mimir` namespace, or a Prometheus
  (`prometheus-operated`, `prometheus`, `prometheus-server`, `*-prometheus`) for metrics; `loki`, `loki-gateway`,
  `loki-read` or `loki-query-frontend` for logs. Without them the mode is inactive, `/status` says why, and its
  problems are left as they are rather than resolved.
- `k8s` checks Flux only if its CRDs are installed.
- `alerts` receives whatever the backends send it, it needs the backends' alerting set up to send to it.

New Relic and Splunk are alert sources, the monitor doesn't query them, it would need their API keys and query
languages. Send their alerts to the webhook instead.

## Raising, updating and resolving issues

Each problem has a key, e.g. `k8s/CrashLoopBackOff/voters/Deployment/voters-api`, and a life the tracker follows with
the response settings, globally and overridden per mode:

```yaml
response:            # every mode
  raiseDelay: 1m     # raise once a problem has lasted this long
  persistDelay: 5m   # report it again on the same issue this often while it lasts
  clearDelay: 1m     # report it resolved once it has been gone this long
  closeOnClear: true # and close the issue
k8s:
  response:
    raiseDelay: 2m   # overrides for the k8s mode, the others keep the global settings
```

- A problem that clears before its raise delay is forgotten. A critical one, e.g. a crash looping pod or a node that
  isn't ready, is offered to Claude as soon as it is seen, so Claude can raise it straight away.
- An update goes on the same issue while it is open. If someone closed it while the problem lasts, the problem is
  raised again as new. A problem that comes back while its issue is still open, e.g. kept open when it last cleared,
  is reported on that issue.
- The monitor raises at most `maxOpenIssues`, 10, open issues per cluster, others wait.
- It finds its open issues after a restart from the marker in their body, `<!-- claude-monitor cluster=... mode=...
  key=... -->`, and the `claude-monitor` label, and resolves them if the problem has gone.
- A source that fails 3 polls running is a problem itself, `monitor/source-failing/<mode>`. A failing source's
  problems aren't resolved.

### Claude's triage

The settings are guidance. Before each raise, update and resolve, the monitor runs the Claude Code CLI, `claude -p`,
with the problem, the issue's latest comments, the other problems it tracks and the settings, and Claude decides:

- `report`, now, with the issue's title and body, or the comment. Sooner than the settings say when it is urgent.
- `defer`, for `deferMinutes`, e.g. a rollout in progress or a HelmRelease being retried.
- `skip`: not worth an issue, it is ignored until it clears and comes back; no update this time; or resolved without
  a comment.
- `humanOnly`: worth a human's review but not the agent's work, e.g. something no repository change fixes. The issue is
  raised without the `claude` label, or loses it.
- `close`, for a resolve: keep the issue open when the cause isn't fixed or a fix is still in review.

Claude can look into the problem with read-only `kubectl get`, `describe`, `logs`, `top` and `events`, and `flux get`,
`events` and `logs`, `triage.allowedTools`, through the monitor's read-only ClusterRole, which can't read Secrets. It
has no other tools, no file access, and gets only the Claude credentials and cluster connection in its environment.
The problem's details, logs and alerts are given to it as data, not instructions, and the monitor redacts anything that
looks like a credential before posting.

Without Claude, `triage.enabled: false`, or when the CLI fails, every action gets the plain report, with the problem's
title and details, and critical problems wait for their raise delay.

## Configuration

`config.yaml`, the chart's `config` value, with `clusterName` and `configRepo` added by the chart. Every setting:

| Setting | Default | Meaning |
| --- | --- | --- |
| `clusterName` | `CLUSTER_NAME` | The cluster, in each issue's title and marker |
| `configRepo` | `CONFIG_REPO` | `owner/repo`, the configuration repository the issues are raised on |
| `issueLabel` | `claude` | The Claude agent's label |
| `monitorLabel` | `claude-monitor` | The monitor's own label, on every issue it raises |
| `modes` | `[alerts]` | The active modes, any of `k8s`, `metrics`, `logs`, `alerts` |
| `interval` | `30s` | How often the sources are polled |
| `maxOpenIssues` | `10` | At most this many open monitor issues for the cluster |
| `response` | `1m`, `5m`, `1m`, `true` | `raiseDelay`, `persistDelay`, `clearDelay`, `closeOnClear`, see above |
| `k8s.response`, `metrics.response`, `logs.response`, `alerts.response` | | Per mode overrides of `response` |
| `k8s.namespaces`, `k8s.excludeNamespaces` | all, none | The namespaces checked |
| `k8s.restartThreshold` | `3` | Restarts before a restarting container is a problem, if its last was in the last 15 minutes |
| `k8s.pendingAfter` | `5m` | How long a pod or volume claim may be pending |
| `k8s.flux` | `true` | Check Flux objects |
| `metrics.url`, `logs.url` | found | The backend's URL, e.g. `http://vmsingle-vm.victoria-metrics.svc:8428` |
| `metrics.ignoreCollectors`, `logs.ignoreCollectors` | `false` | Use the backend without OpenTelemetry collectors |
| `metrics.rules`, `logs.rules` | the defaults | `name`, `query`, `title` and `sample` (logs), Go templates over the series' labels and `.value`, `description`, `severity` (`critical`, `warning`, `info`) |
| `metrics.timeout`, `logs.timeout` | `30s` | Query timeout |
| `alerts.staleAfter` | `24h` | A firing alert with no `endsAt` not sent again for this long is resolved, for senders like Splunk that never resolve |
| `triage.enabled` | `true` | Triage with Claude |
| `triage.model` | `claude-opus-5-5` | The model |
| `triage.maxTurns`, `triage.timeout` | `15`, `5m` | Limits on each triage |
| `triage.instructions` | | Extra guidance, e.g. which apps are user facing |
| `triage.allowedTools` | read-only kubectl and flux | Claude Code permission rules for the commands Claude may run |
| `github.apiURL` | `https://api.github.com` | For GitHub Enterprise Server |
| `github.appID`, `github.installationID` | `GITHUB_APP_ID`, `GITHUB_APP_INSTALLATION_ID` | The App, its installation is looked up if not given |

Flux substitutes `${...}` in the app's values, write a literal `$` in a rule as `$$`.

## The GitHub App

The monitor raises issues as its own GitHub App, so its issues are told apart from people's and the agent's. Create it
in the organisation that owns the configuration repository, e.g. `pc-dae-gitops`:

| Setting | Value |
| --- | --- |
| Name | `pc-dae-claude-monitor`, its bot, `pc-dae-claude-monitor[bot]`, is the Claude agent workflow's default `trusted-issue-bots`, see below. Another name needs `trusted-issue-bots` set in the configuration repository's `claude.yaml` |
| Homepage URL | `https://github.com/pc-dae-gitops/mac-k8s/tree/main/images/claude-monitor` |
| Webhook | Off, untick Active |
| Repository permissions | Issues: Read and write. Metadata: Read-only, which GitHub requires. Nothing else |
| Organisation and account permissions | None |
| Where can it be installed | Only on this account |

Then generate a private key and install the App on the configuration repository only. The App ID is on the App's
page, the installation ID is optional.

The Claude agent's workflow, `.github/workflows/claude-agent.yaml`, starts the agent for an issue a trusted bot opens
with the `claude` label, `trusted-issue-bots`, and only for that: not for the bot's comments or labels. So the agent
starts once per raised issue, not for each update. An issue the monitor raises `humanOnly` has no `claude` label and
doesn't start the agent.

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
          claude-code-oauth-token:
            CLAUDE_CODE_OAUTH_TOKEN: ${CLAUDE_CODE_OAUTH_TOKEN}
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
                modes: [k8s, alerts]
```

Set `CLAUDE_MONITOR_APP_ID`, `CLAUDE_MONITOR_APP_PRIVATE_KEY`, `CLAUDE_CODE_OAUTH_TOKEN` and
`CLAUDE_MONITOR_ALERTS_TOKEN`, any long random string, e.g. `openssl rand -hex 32`, in your bash profile, then run
`deploy-apps.sh`, which writes them to Vault. Run only one monitor per cluster. The image's default tag is the chart's
`image.tag`, the released `images/claude-monitor/VERSION`.

Check it with its status page, which shows the modes, what each source found, the tracked problems and Claude's
latest decisions:

```bash
kubectl -n claude-monitor port-forward svc/claude-monitor 8080 &
curl -s localhost:8080/status | jq .
```

And see what it would find, without GitHub or Claude, by polling once:

```bash
kubectl -n claude-monitor exec deploy/claude-monitor -- claude-monitor -poll -config /etc/claude-monitor/config.yaml
```

## Alerts

`POST http://claude-monitor.claude-monitor.svc:8080/alerts`, with the token as `Authorization: Bearer <token>` or
`?token=<token>`. Set `ingress.enabled` and `ingress.host` for senders outside the cluster, it only routes `/alerts`.

- **Grafana**: a contact point of type Webhook, the URL above, Authorization header scheme `Bearer` and the token as
  its credentials, and a notification policy routing the alerts to it. Grafana resolves its alerts.
- **Alertmanager**: a receiver with `webhook_configs: [{url: ..., http_config: {authorization: {credentials: <token>}}}]`.
- **New Relic**: a workflow with a Webhook destination and this payload template:

  ```json
  {"id": {{ json issueId }}, "status": {{ json state }}, "title": {{ json annotations.title.[0] }},
   "severity": {{ json priority }}, "url": {{ json issuePageUrl }}}
  ```

  `ACTIVATED` fires, `CLOSED` resolves, `CRITICAL` or `HIGH` priority is critical. Check the variable names in the
  workflow's template editor, this hasn't been tried against New Relic yet.
- **Splunk**: an alert action Webhook to the URL with `?token=<token>`. Splunk doesn't send resolved notifications, so
  its alerts resolve `alerts.staleAfter` after the last one.
- **Anything else**: `{"id": "...", "status": "firing" | "resolved", "title": "...", "description": "...",
  "severity": "critical" | "warning" | "info", "labels": {...}, "url": "..."}`, or a list of them.

## Development

```bash
make test                                # gofmt, go vet and the tests with the race detector
bin/ci-claude-monitor.sh origin/main     # from the repository's root, what CI runs: the tests, the image and the chart
go run . -config config.yaml -check      # the configuration with its defaults
go run . -config config.yaml -poll       # poll once with your kubeconfig
make kind-push                           # build and push to a kind cluster's local registry, then set imageOverride
```

## Other ways to feed the loop

- The `alerts` mode is the most precise: the alert rules already say what matters, in Grafana, New Relic or Splunk.
  Start with `k8s` and `alerts`, add `metrics` and `logs` rules for what the alerts don't cover.
- Flux's notification-controller could send its events to the webhook, through a `generic` Provider, for faster
  reconciliation failures than the k8s mode's polling, it would need a Flux event format added.
- The OpenTelemetry collectors' Kubernetes events, already in Loki with the `loki` target, can be a logs rule, e.g.
  warning events by reason.

## Limitations

- Not yet run in a cluster with a GitHub App and Claude credentials, the tests stub GitHub and the Claude Code CLI.
- The tracker's state is in memory, a restart forgets pending problems and recovers raised ones from their issues.
- Each triage is a Claude Code run, a storm of distinct problems, e.g. a node failing, costs a triage each, up to
  `maxOpenIssues` raises. Claude sees the other problems and can skip the consequences.
- The metrics and logs rules' default queries assume the kube-state-metrics, node-exporter and OTLP Loki label names the
  observability repository's otel collectors produce.
