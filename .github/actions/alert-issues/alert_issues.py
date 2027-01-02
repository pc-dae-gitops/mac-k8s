#!/usr/bin/env python3
"""Turns alerts, sent to a repository as repository_dispatch events, into GitHub issues for the Claude agent.

Grafana's webhook contact points, whose custom payload pc-dae/observability's grafana chart provisions, New Relic's
workflows, whose payload template, source newrelic, pc-dae/observability's newrelic/terraform provisions, Alertmanager,
whose receiver sends its webhook data as an alertmanager-alert event, and Flux's notification-controller, with a
githubdispatch Provider, send the events. For each alert in an event:

- firing, no open issue for it: opens an issue, labelled with the alert label and the agent's label. The issue is opened
  by the Claude agent's GitHub App, so it starts the agent.
- firing, an open issue: when the issue's most recent comment is the workflow's still firing comment, edits it with
  the time it last fired, and how many times it has, rather than adding another, otherwise comments that it is still
  firing. The agent ignores its own App's comments, and edits to comments don't start it.
- resolved, an open issue: comments that it has resolved and closes the issue, unless an open pull request refers to
  the issue, a human removed the agent's label, so a human is looking at it, or closing is turned off. When the agent,
  or another App, removed its own label, to hand the issue to a human for a fix outside the repositories, e.g.
  unsealing Vault, the alert resolving shows that fix has been made, so it closes the issue.
- resolved, no open issue: nothing.
- firing, no open issue, an issue for the same alert closed less than REOPEN_MINUTES ago, and the agent is on it, its run
  is going or finished less than REOPEN_MINUTES ago: reopens that issue rather than opening another, records the new
  fingerprint in it, so the new resolve closes it, and adds, or edits, a firing again comment with when it fired again
  and how many times it has. It doesn't start the agent again, so an alert flapping around its threshold gets one issue
  and one diagnosis, not one per flap, issue #245. When the agent isn't on it, e.g. its diagnosis is older, or it never
  ran, it opens a new issue, as the agent only starts on an issue being opened.

The same alert is found by its key, not only its fingerprint: New Relic's fingerprint is its issue's ID, which changes
with every incident, so a resolve followed by a new incident a minute later has a new fingerprint. A New Relic alert's
key is a hash of the source and every label that is set except the volatile ones, VOLATILE_LABELS and
VOLATILE_LABEL_RE, e.g. severity, priority, incident IDs and the entity's state, container ID or agent version, so
alerts with the same name that differ in any other label, e.g. their node, pod or deployment, have different keys. A
Grafana, Alertmanager or Flux alert's key is its fingerprint, already stable. The "raised before in #N" link uses the
key too, and the fingerprint for issues opened before keys were recorded.

It opens no new issue while MAX_OPEN_ISSUES alert issues are open, so an alert storm can't flood the agent. Reopening
an issue isn't capped, as it doesn't start the agent, and the alert would otherwise get no issue at all, so a reopen can
take the count of open issues above MAX_OPEN_ISSUES, and new issues wait until it is below it again.

Flux alerts have no pending period of their own: notification-controller sends each event as it happens, and a
Kustomization whose health check times out while its sources are still starting sends an error event at once. So a Flux
error event for an object without an open issue only raises one when the object has been failing for
FLUX_GRACE_MINUTES: the first error event records when it was first seen in STATE_FILE, which the action keeps in the
Actions cache, and a later error event after the grace period, with no recovery in between, raises the issue. A record
whose last error event is more than STALE_MINUTES older than the new one is started again, the object recovered
without a recovery event reaching the workflow.

A Flux info event resolves when its reason ends Succeeded or Ready, e.g. a HelmRelease's UpgradeSucceeded, or its
message starts "Health check passed", which kustomize-controller sends, with the reason Progressing, when a
Kustomization's health check passes after failing. Its ReconciliationSucceeded events carry commit status metadata, so
notification-controller doesn't send them to a githubdispatch Provider.

Not every Flux object sends a recovery event the workflow gets: a source that failed before it had an artifact
recovers with a NewArtifact event, "stored artifact for commit ...", which the Flux Alert excludes, a failed status
patch, PatchOperationFailed, never sets Ready to False, so there is no recovery to send, and a Kustomization that
recovers from a build failure sends none. So recover, which the reusable workflow runs on its schedule and after alert
dispatches, reads each open
Flux issue's object with kubectl, from the cluster named in its metadata, and closes the issue, with the same rules as a
resolved alert, when the object has been Ready, with its latest generation, for FLUX_RECOVERED_MINUTES, and no error
event has fired for it for as long. Issues for clusters it can't read are left alone.

Grafana's Alertmanager puts a resolved alert in only the first notification after it resolves, and drops it from its
group once that is delivered, which is as soon as GitHub accepts the repository_dispatch. GitHub keeps only one pending
run per concurrency group, so when the runners are busy a newer notification can cancel the pending run that carried the
resolve, and nothing else would close the issue, issue #237. So recover, and reconcile-grafana on its own, also read
Grafana's active alerts from its Alertmanager API, firing, silenced and inhibited, and close each open Grafana issue
whose fingerprint isn't among them, with the same rules as a resolved alert, when it last fired at least
GRAFANA_RESOLVED_MINUTES ago, so an alert that has only just started firing is never closed. It only reads the issues
whose alert rule link is on that Grafana, its appUrl, the URL it is reached at or its active alerts' generatorURLs, so
another Grafana's issues on the same repository are left alone. When Grafana can't be read, or its answer doesn't parse,
it warns and closes nothing.

Alert dispatches arrive in bursts, so the workflow only runs recover after one when RECOVERY_INTERVAL_MINUTES have passed
since it last ran: recover records when it ran in RECOVERY_STATE_FILE, which the action keeps in the Actions cache, and
flux-open prints due=false, and recover itself does nothing, while that record is more recent than that, issue #208.

A Flux object that keeps failing sends an error event on every retry, about every 30 seconds, and notification-controller's
rate limit doesn't drop them, as kustomize-controller's message says how long the health check took, "health check
failed after 80.707334ms: ...", so no two are the same, issue #263. Each one only edits the issue's still firing
comment, or the grace period record, and changes nothing the alert-queue job acts on, so handle appends queue=false to
GITHUB_OUTPUT, and the workflow doesn't start alert-queue's runner, when every alert in the event is such a repeat of a
Flux object whose dispatches started alert-queue less than QUEUE_INTERVAL_MINUTES ago, by a record in STATE_FILE, and
queue=true otherwise, e.g. when it opened, reopened or closed an issue. So a persistently failing object starts one
runner per dispatch, not two, and alert-queue, and flux-recovery after it, still run every QUEUE_INTERVAL_MINUTES.

Each issue's body holds the alert's fingerprint and key in HTML comments, which find it again. Only the standard library is
used, so it runs on any runner with Python 3.

The issues are raised on the repository the events were sent to, the cluster's configuration repository. The agent
there diagnoses the alert, and raises issues on other repositories, e.g. an application's, when the fix belongs there.

Usage:
  alert_issues.py handle      raises, updates and closes the issues on TARGET_REPO
  alert_issues.py recover     closes the open Flux issues on TARGET_REPO whose objects have recovered, then the open
                              Grafana issues whose alerts Grafana no longer lists as active, when GRAFANA_URL is set
  alert_issues.py reconcile-grafana
                              only the Grafana part of recover, without its record of when it ran
  alert_issues.py flux-open   prints count=<the number of open Flux issues>, grafana=<the number of open Grafana
                              issues> and due=<true or false, whether recover is due>, for $GITHUB_OUTPUT, so the
                              workflow runs recover, on a runner that can read the clusters and Grafana, only when there
                              are some and it hasn't run in the last RECOVERY_INTERVAL_MINUTES
  alert_issues.py state-key   prints key=<the Actions cache key of the event's grace period record>, for
                              $GITHUB_OUTPUT, key= when the event is not from Flux or FLUX_GRACE_MINUTES is 0

Environment:
  GITHUB_EVENT_PATH  the repository_dispatch event
  GITHUB_API_URL     default https://api.github.com
  GH_TOKEN           a token that can write issues and read pull requests on TARGET_REPO
  TARGET_REPO        owner/repo, the repository the events were sent to, default GITHUB_REPOSITORY
  ALERT_LABEL        default alert
  AGENT_LABEL        default claude
  CLOSE_ON_RESOLVE   default true
  MAX_OPEN_ISSUES    default 10, 0 for no limit
  FLUX_GRACE_MINUTES default 5, 0 to raise an issue on a Flux object's first error event
  STATE_FILE         the grace period records, JSON, read when it exists and written when they change, when set
  GITHUB_OUTPUT      handle appends state-changed=true to it when it wrote STATE_FILE, and queue=<true or false>,
                     whether the alert-queue job should run after this event
  QUEUE_INTERVAL_MINUTES  handle's, default 0: queue=false for an event that only repeats a Flux object's error, still
                     firing or in its grace period, when its dispatches gave queue=true less than this many minutes
                     ago, by its record in STATE_FILE, 0 for always queue=true
  FLUX_RECOVERED_MINUTES  recover's, default 15: how long a Flux object must have been Ready, and its issue had no
                     error event, before it closes the issue
  TARGET_KUBECONFIG  recover's, a kubeconfig of another cluster to read, besides the runner's own, when the file exists
                     and isn't empty. Each cluster's name is its flux-system/cluster-config ConfigMap's clusterName
  RECOVERY_INTERVAL_MINUTES  flux-open's and recover's, default 0: recover isn't due while it last ran less than this
                     many minutes ago, by RECOVERY_STATE_FILE, 0 for always due
  RECOVERY_STATE_FILE  flux-open's and recover's, JSON, when recover last ran: read when it exists, and written by
                     recover when it runs, which then appends recorded=true to GITHUB_OUTPUT, when set
  GRAFANA_URL        recover's and reconcile-grafana's, the URL Grafana is reached at, default
                     CLAUDE_AGENT_GRAFANA_URL, the Claude agent's runner's. Unset, the Grafana issues are left alone
  GRAFANA_SERVICE_ACCOUNT_TOKEN  a Grafana token that can read its alerts, a Viewer's is enough, the agent runner's
  GRAFANA_CA_FILE    the CA certificate file for Grafana's certificate, default CLAUDE_AGENT_GRAFANA_CA_FILE
  GRAFANA_RESOLVED_MINUTES  default 10: how long since a Grafana issue's alert last fired, it opened or its still firing
                     comment was updated, before it can be closed for not being active
  DRY_RUN            reconcile-grafana's, true to only print the issues it would close
  REOPEN_MINUTES     handle's, default 30: reopen an issue for the same alert, rather than opening one, when it closed
                     less than this many minutes ago and the agent is on it, 0 to always open a new issue
  AGENT_BOT          handle's, the agent's login, whose status comments say its run on an issue is going or finished,
                     default pc-dae-claude-agent[bot]
  ORCHESTRATOR_BOT   handle's, the orchestration server's login, whose queue comment says it has queued an agent run
                     on an issue, default pc-dae-claude-orchestrator[bot], empty to not count it
"""

import datetime
import hashlib
import json
import os
import re
import ssl
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

VERSION = "2.8"

MARKER = "<!-- alert-fingerprint: {} -->"
MARKER_RE = re.compile(r"<!-- alert-fingerprint: ([A-Za-z0-9_.:-]{1,128}) -->")
# The still firing comment's record of when it first fired and how many notifications it has had, which edits keep
FIRING_MARKER = "<!-- alert-still-firing: first={} count={} -->"
FIRING_MARKER_RE = re.compile(r"<!-- alert-still-firing: first=(\S+) count=(\d+) -->")
# Still firing comments the workflow added before it edited them, which have no marker
FIRING_HEADING = "Still firing."
FINGERPRINT_RE = re.compile(r"^[A-Za-z0-9_.:-]{1,128}$")
# The alert's key, the same for every notification of the same alert, even when its fingerprint changes, issue #245
KEY_MARKER = "<!-- alert-key: {} -->"
KEY_MARKER_RE = re.compile(r"<!-- alert-key: ([A-Za-z0-9_.:-]{1,128}) -->")
# The sources whose fingerprint changes between incidents of the same alert, whose key is a hash of their labels.
# Grafana's and Alertmanager's fingerprints are a hash of the alert's labels already, so are their keys
KEYED_SOURCES = ("newrelic",)
# The labels left out of a key, as they change between incidents of the same alert: its severity or priority, New
# Relic's incident's and issue's IDs, and the entity's state that New Relic copies into the labels from its tags, e.g.
# k8s.status, container.state and k8s.reason, which change as a pod starts, k8s.containerId and k8s.containerImage,
# which change when the same pod's container restarts or is updated, newrelic.agentVersion and
# newrelic.integrationVersion, which change when New Relic's agent is upgraded, and Kubernetes' pod-template-hash,
# controller-revision-hash, pod-template-generation and controller-uid, issue #247. Every other label that is set is in
# it, so alerts differing in any other label, e.g. node, pod, deployment, service or mountpoint, have different keys.
# The version, hash and generation patterns only match those known names, so a label such as
# app.kubernetes.io/version, which may tell alerts apart, stays in the key
VOLATILE_LABELS = ("severity", "priority", "id", "state", "status", "reason")
VOLATILE_LABEL_RE = re.compile(
    r"incident|issue|containerid|containerimage|(agent|integration)version$|(pod-template|controller-revision)-hash$"
    r"|pod-template-generation$|(^|[._/-])(uid|state|status|reason)$", re.I)
# The firing again comment's record of when the issue was first reopened and how many times it has been
REOPEN_MARKER = "<!-- alert-firing-again: first={} count={} -->"
REOPEN_MARKER_RE = re.compile(r"<!-- alert-firing-again: first=(\S+) count=(\d+) -->")
FIRING_AGAIN_HEADING = "Firing again."
# The agent's status comment, which it edits with handled-through= in its first line when its run finishes
STATUS_MARKER = "<!-- claude-agent-status"
# An agent run whose status comment has no handled-through is counted as going for this long after it started
RUN_HOURS = 3
# The orchestration server's comment on an issue it has queued an agent run for, which it edits when the run starts,
# from its App, and how long after it was posted a run it queued is counted as still to come, issue #274
QUEUE_MARKER = "<!-- claude-orchestrator: queue -->"
ORCHESTRATOR_BOT = "pc-dae-claude-orchestrator[bot]"
QUEUE_HOURS = 24
# Flux reasons that mean an object it reported an error for has recovered
FLUX_RECOVERED = re.compile(r"(Succeeded|Ready)$")
# The message of the event kustomize-controller sends when a health check passes after failing, its reason is Progressing
FLUX_HEALTH_PASSED = re.compile(r"^Health check passed")
# A grace period record whose last error event is older than this is started again
STALE_MINUTES = 15
# A Flux issue's object, its kind, namespace and name, and its cluster, as flux_alerts writes them in the issue's body
FLUX_OBJECT_RE = re.compile(r"^\*\*Object:\*\* `([A-Za-z]+)` `([a-z0-9.-]*)/([a-z0-9.-]+)`$", re.M)
FLUX_CLUSTER_RE = re.compile(r"^\| `cluster` \| ([A-Za-z0-9._-]+) \|$", re.M)
# The resources of the kinds the Flux Alerts send events for, see alerts/flux/provider.yaml
FLUX_RESOURCES = {
    "GitRepository": "gitrepositories.source.toolkit.fluxcd.io",
    "OCIRepository": "ocirepositories.source.toolkit.fluxcd.io",
    "HelmRepository": "helmrepositories.source.toolkit.fluxcd.io",
    "HelmChart": "helmcharts.source.toolkit.fluxcd.io",
    "Bucket": "buckets.source.toolkit.fluxcd.io",
    "Kustomization": "kustomizations.kustomize.toolkit.fluxcd.io",
    "HelmRelease": "helmreleases.helm.toolkit.fluxcd.io",
}
# The sources that send alerts in the webhook format, Alertmanager's, with an alerts list, and their names in issues
WEBHOOK_SOURCES = {"grafana": "Grafana", "alertmanager": "Alertmanager", "newrelic": "New Relic"}
# What a webhook alert's generatorURL links to, by source: New Relic's payload puts its issue's page there
GENERATOR_LINKS = {"newrelic": "New Relic issue"}
# A Grafana issue, as webhook_alerts writes its body: its source line, and its alert rule link, the alert's generatorURL
GRAFANA_SOURCE_RE = re.compile(r"^\*\*Source:\*\* Grafana, ", re.M)
GRAFANA_RULE_RE = re.compile(r"\[Alert rule\]\((https?://[^\s()<>]+)\)")
# Grafana's Alertmanager's alerts that are still active, whether or not they are silenced or inhibited
GRAFANA_ALERTS_PATH = "/api/alertmanager/grafana/api/v2/alerts?active=true&silenced=true&inhibited=true&unprocessed=true"
# The actions of an alert that is still firing, or in its grace period or over the cap, which change nothing the
# alert-queue job acts on, issue #263
QUIET_ACTIONS = ("pending", "capped", "updated", "commented")
# The key, in a Flux object's STATE_FILE, of when its dispatches last gave queue=true. A fingerprint has no "/", so it
# can't be mistaken for a grace period record
QUEUE_RECORD = "queued/{}"
MAX_TITLE = 200
MAX_BODY = 60000


class Alert:
    def __init__(self, source, fingerprint, status, title, details, at=None, key=None):
        self.source = source
        self.fingerprint = fingerprint
        self.key = key or fingerprint  # the same for every notification of the same alert
        self.status = status  # firing or resolved
        self.title = title
        self.details = details  # Markdown, for the issue and comments
        self.at = at  # when the event happened, an aware datetime, for Flux's grace period


def timestamp(value):
    """An event's RFC 3339 timestamp as an aware datetime, now when it is missing or invalid."""
    try:
        at = datetime.datetime.fromisoformat(re.sub(r"Z$", "+00:00", str(value or "")))
        return at if at.tzinfo else at.replace(tzinfo=datetime.timezone.utc)
    except ValueError:
        return datetime.datetime.now(datetime.timezone.utc)


def when(value):
    """A webhook alert's time, as text: New Relic's are epoch milliseconds, shown as RFC 3339, others as they are."""
    if isinstance(value, (int, float)) and not isinstance(value, bool) and value > 0:
        try:
            at = datetime.datetime.fromtimestamp(value / 1000, datetime.timezone.utc)
            return at.strftime("%Y-%m-%dT%H:%M:%SZ")
        except (OverflowError, OSError, ValueError):
            pass
    return text(value, 40)


def text(value, limit=500):
    """A value from an alert, as one line of Markdown: no mentions, backticks or table separators."""
    value = " ".join(str(value if value is not None else "").split())
    value = value.replace("@", "@​").replace("`", "'").replace("|", "\\|")
    return value[:limit] + ("..." if len(value) > limit else "")


def block(value, limit=4000):
    """A multi-line value from an alert, as a quoted block, mentions neutralised."""
    value = str(value if value is not None else "").replace("@", "@​")
    if len(value) > limit:
        value = value[:limit] + "..."
    return "\n".join("> " + line for line in value.splitlines()) or "> "


def link(label, url):
    url = str(url or "")
    if not re.match(r"^https?://[^\s()<>]+$", url):
        return None
    return f"[{label}]({url})"


def table(values):
    rows = [f"| `{text(k, 100)}` | {text(v)} |" for k, v in sorted((values or {}).items())]
    if not rows:
        return "_none_"
    return "\n".join(["| Name | Value |", "| --- | --- |"] + rows)


def webhook_alerts(payload):
    """The alerts in a Grafana, New Relic or Alertmanager payload, all of which have Alertmanager's webhook fields."""
    source = str(payload.get("source") or "grafana").lower()
    source_name = WEBHOOK_SOURCES.get(source) or text(source, 50)
    alerts = []
    for a in payload.get("alerts") or []:
        if not isinstance(a, dict):
            continue
        fingerprint = str(a.get("fingerprint") or "")
        if not FINGERPRINT_RE.match(fingerprint):
            print(f"::warning::Skipping a {source_name} alert without a valid fingerprint: {fingerprint!r}")
            continue
        labels = a.get("labels") or {}
        annotations = a.get("annotations") or {}
        status = "resolved" if a.get("status") == "resolved" else "firing"
        name = labels.get("alertname") or "alert"
        where = " ".join(
            f"{k}={labels[k]}" for k in ("cluster", "namespace", "pod", "job", "instance") if labels.get(k)
        )
        summary = annotations.get("summary") or ""
        title = f"Alert {name}" + (f" ({where})" if where else "") + (f": {summary}" if summary else "")
        links = [
            link(n, a.get(k))
            for n, k in (
                (GENERATOR_LINKS.get(source, "Alert rule"), "generatorURL"),
                ("Dashboard", "dashboardURL"),
                ("Panel", "panelURL"),
                ("Silence", "silenceURL"),
            )
        ]
        # The kubernetes-mixin rules set runbook_url, it is linked when it is an http(s) URL and listed otherwise
        runbook = link("Runbook", annotations.get("runbook_url"))
        links.append(runbook)
        details = [
            f"**Source:** {source_name}, receiver `{text(payload.get('receiver'), 100)}`",
            f"**Status:** {status}, since {when(a.get('startsAt'))}"
            + (f", ended {when(a.get('endsAt'))}" if status == "resolved" else ""),
        ]
        if a.get("valueString"):
            details.append(f"**Values:** `{text(a.get('valueString'), 1000)}`")
        if annotations.get("description"):
            details += ["", "**Description:**", "", block(annotations.get("description"))]
        if any(links):
            details += ["", " · ".join(l for l in links if l)]
        details += ["", "**Labels**", "", table(labels)]
        other = {k: v for k, v in annotations.items() if k not in ("summary", "description") and not (k == "runbook_url" and runbook)}
        if other:
            details += ["", "**Annotations**", "", table(other)]
        alerts.append(Alert(source, fingerprint, status, title, "\n".join(details), key=alert_key(source, labels, fingerprint)))
    return alerts


def alert_key(source, labels, fingerprint):
    """A webhook alert's key, the same for each incident of the same alert. Its fingerprint, for sources whose
    fingerprint is stable, Grafana and Alertmanager. For New Relic, whose fingerprint is its issue's ID, a hash of its
    source and every label that is set except the VOLATILE_LABELS."""
    if source not in KEYED_SOURCES:
        return fingerprint
    labels = labels if isinstance(labels, dict) else {}
    ident = {
        str(k): str(v) for k, v in labels.items()
        if v not in (None, "") and k not in VOLATILE_LABELS and not VOLATILE_LABEL_RE.search(str(k))
    }
    ident["alertname"] = str(labels.get("alertname") or "")
    data = json.dumps([source, ident], sort_keys=True)
    return "key-" + hashlib.sha256(data.encode()).hexdigest()[:16]


def flux_alerts(payload, event_type):
    obj = payload.get("involvedObject") or {}
    kind, namespace, name = obj.get("kind") or "", obj.get("namespace") or "", obj.get("name") or ""
    if not kind or not name:
        raise ValueError("a Flux event without its involvedObject's kind and name")
    severity = payload.get("severity") or ""
    reason = payload.get("reason") or ""
    if severity == "error":
        status = "firing"
    elif FLUX_RECOVERED.search(reason) or FLUX_HEALTH_PASSED.match(str(payload.get("message") or "")):
        status = "resolved"
    else:
        print(f"::notice::Ignoring a Flux {severity} event, {reason}, for {kind}/{namespace}/{name}")
        return []
    fingerprint = flux_fingerprint(kind, namespace, name)
    metadata = payload.get("metadata") or {}
    cluster = metadata.get("cluster") or ""
    title = (f"Flux {kind} {namespace}/{name} is failing" + (f" on {cluster}" if cluster else "")
             + (f": {reason}" if reason else ""))
    details = [
        f"**Source:** Flux {text(payload.get('reportingController'), 100)}, event `{text(event_type, 200)}`",
        f"**Status:** {status}, {text(severity, 20)} event at {text(payload.get('timestamp'), 40)}",
        f"**Object:** `{text(kind, 100)}` `{text(namespace, 100)}/{text(name, 200)}`",
        f"**Reason:** {text(reason, 200)}",
        "",
        "**Message:**",
        "",
        block(payload.get("message")),
        "",
        "**Metadata**",
        "",
        table(metadata),
    ]
    return [Alert("flux", fingerprint, status, title, "\n".join(details), timestamp(payload.get("timestamp")))]


def flux_fingerprint(kind, namespace, name):
    return "flux-" + hashlib.sha256(f"{kind}/{namespace}/{name}".encode()).hexdigest()[:16]


def state_key(event, grace_minutes):
    """The Actions cache key of a Flux event's grace period record, empty for other events or no grace period."""
    payload = event.get("client_payload") or {}
    obj = payload.get("involvedObject") if isinstance(payload, dict) else None
    if grace_minutes <= 0 or not isinstance(obj, dict) or not obj.get("kind") or not obj.get("name"):
        return ""
    return "alert-issues-" + flux_fingerprint(obj.get("kind"), obj.get("namespace") or "", obj.get("name"))


def parse(event):
    """The alerts in a repository_dispatch event."""
    event_type = event.get("action") or ""
    payload = event.get("client_payload") or {}
    if not isinstance(payload, dict):
        raise ValueError("the event's client_payload isn't an object")
    if payload.get("source") in WEBHOOK_SOURCES or "alerts" in payload:
        return webhook_alerts(payload)
    if "involvedObject" in payload:
        return flux_alerts(payload, event_type)
    raise ValueError(f"an event, {event_type!r}, that isn't from Grafana, New Relic, Alertmanager or Flux")


class GitHub:
    def __init__(self, api, token, repo):
        self.api = api.rstrip("/")
        self.token = token
        self.repo = repo

    def request(self, method, path, body=None, ok404=False):
        url = path if path.startswith("http") else f"{self.api}/repos/{self.repo}{path}"
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(url, data=data, method=method)
        req.add_header("Authorization", f"Bearer {self.token}")
        req.add_header("Accept", "application/vnd.github+json")
        req.add_header("X-GitHub-Api-Version", "2022-11-28")
        req.add_header("User-Agent", "alert-issues")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                raw = resp.read()
                return (json.loads(raw) if raw else None), resp.headers.get("Link", "")
        except urllib.error.HTTPError as e:
            if ok404 and e.code == 404:
                return None, ""
            detail = e.read().decode(errors="replace")[:500]
            raise RuntimeError(f"{method} {url}: HTTP {e.code}: {detail}") from None

    def paged(self, path):
        url = path
        while url:
            items, links = self.request("GET", url)
            yield from items or []
            m = re.search(r'<([^>]+)>;\s*rel="next"', links)
            url = m.group(1) if m else None

    def issues(self, state, label):
        q = urllib.parse.urlencode({"state": state, "labels": label, "per_page": 100})
        if state == "closed":
            q += "&sort=updated&direction=desc"
            items, _ = self.request("GET", f"/issues?{q}")
            items = items or []
        else:
            items = self.paged(f"/issues?{q}")
        return [i for i in items if "pull_request" not in i]

    def ensure_label(self, name, colour, description):
        found, _ = self.request("GET", f"/labels/{urllib.parse.quote(name, safe='')}", ok404=True)
        if found is None:
            try:
                self.request("POST", "/labels", {"name": name, "color": colour, "description": description})
            except RuntimeError as e:
                if "HTTP 422" not in str(e):  # created meanwhile
                    raise

    def last_comment(self, number):
        """The issue's most recent comment, None when it has none. Comments are listed oldest first, so it is the last
        one on the last page."""
        items, links = self.request("GET", f"/issues/{number}/comments?per_page=100")
        m = re.search(r'<([^>]+)>;\s*rel="last"', links)
        if m:
            items, _ = self.request("GET", m.group(1))
        return (items or [None])[-1]

    def label_removed_by_human(self, number, label):
        """Whether the last removal of the label from the issue was by a human, not by an App such as the agent. True
        when no removal is found, e.g. the issue was opened without it, so the issue is left to a human."""
        removed = None
        for e in self.paged(f"/issues/{number}/events?per_page=100"):
            if e.get("event") == "unlabeled" and (e.get("label") or {}).get("name") == label:
                removed = e
        if removed is None:
            return True
        actor = removed.get("actor") or {}
        return actor.get("type") != "Bot" and not (actor.get("login") or "").endswith("[bot]")

    def open_prs_referring_to(self, number):
        ref = re.compile(rf"#{number}\b|/issues/{number}\b")
        return [p for p in self.paged("/pulls?state=open&per_page=100") if ref.search(p.get("body") or "")]


def by_fingerprint(issues):
    found = {}
    for issue in sorted(issues, key=lambda i: i["number"]):
        m = MARKER_RE.search(issue.get("body") or "")
        if m:
            found.setdefault(m.group(1), issue)
    return found


def by_key(issues):
    """The most recently closed issue of each key, issues opened before keys were recorded have none."""
    found = {}
    for issue in sorted(issues, key=lambda i: (str(i.get("closed_at") or ""), i["number"]), reverse=True):
        m = KEY_MARKER_RE.search(issue.get("body") or "")
        if m:
            found.setdefault(m.group(1), issue)
    return found


def run_url():
    server = os.environ.get("GITHUB_SERVER_URL", "https://github.com")
    repo, run = os.environ.get("GITHUB_REPOSITORY"), os.environ.get("GITHUB_RUN_ID")
    return f"{server}/{repo}/actions/runs/{run}" if repo and run else None


def issue_body(alert, previous):
    run = run_url()
    lines = [
        "An alert is firing. Investigate it, find the cause and fix it with a pull request, or say why no change is",
        "needed. When the fix belongs in another repository, e.g. an application's, raise an issue there and link it",
        "here. When something in the cluster is stuck now, recover it with the orchestration server's recovery actions,",
        "and still fix the cause. Alerts are a guide: if it is transient, already being fixed or not worth a change, say",
        "so. Hand it to a human only for a step that neither a recovery action nor a pull request can do: say so, remove",
        "the agent's label, and raise an issue to automate that step. The comments the alert workflow adds below are",
        "status updates: it comments while the alert is still firing, and closes this issue when the alert resolves,",
        "unless an open pull request refers to it or a human has removed the agent's label.",
        "",
        alert.details,
    ]
    if previous:
        lines += ["", f"The same alert was raised before in #{previous['number']}."]
    markers = MARKER.format(alert.fingerprint) + "\n" + KEY_MARKER.format(alert.key)
    lines += ["", "---", "Raised by the alert workflow" + (f", {run}" if run else ""), markers]
    body = "\n".join(lines)
    return body if len(body) <= MAX_BODY else body[: MAX_BODY - 300] + "\n\n_Truncated_\n" + markers


def comment_body(heading, details):
    run = run_url()
    body = f"{heading}\n\n{details}" + (f"\n\n---\nAlert workflow run: {run}" if run else "")
    return body[:MAX_BODY]


def still_firing_record(comment):
    """(first, count) from a still firing comment the workflow added, None for any other comment: one a human or
    another App wrote, or one of the workflow's other comments."""
    if not isinstance(comment, dict) or (comment.get("user") or {}).get("type") != "Bot":
        return None
    body = comment.get("body") or ""
    m = FIRING_MARKER_RE.search(body)
    if m:
        return timestamp(m.group(1)), int(m.group(2))
    if body.startswith(FIRING_HEADING):  # added before the comments were edited
        return timestamp(comment.get("created_at")), 1
    return None


def still_firing_body(alert, first, count, last):
    heading = (f"{FIRING_HEADING}\n\n**Last fired:** {last.isoformat()}\n"
               f"**Still firing since:** {first.isoformat()}, {count} notification{'' if count == 1 else 's'}")
    marker = FIRING_MARKER.format(first.isoformat(), count)
    return comment_body(heading, alert.details)[: MAX_BODY - len(marker) - 1] + "\n" + marker


def still_firing(gh, number, alert):
    """Records that the alert is still firing on its issue: edits the issue's most recent comment when it is the
    workflow's still firing comment, so a long running alert doesn't bury the issue in comments, otherwise adds one,
    so a still firing comment always follows the comments of the agent and humans. Returns commented or updated."""
    last = alert.at or datetime.datetime.now(datetime.timezone.utc)
    comment = gh.last_comment(number)
    record = still_firing_record(comment)
    if record:
        first, count = record
        try:
            gh.request("PATCH", f"/issues/comments/{comment['id']}",
                       {"body": still_firing_body(alert, first, count + 1, last)})
            return "updated"
        except RuntimeError as e:
            # e.g. a comment another App wrote, which this one can't edit
            print(f"::warning::Couldn't update comment {comment['id']} on #{number}, adding one instead: {e}")
    gh.request("POST", f"/issues/{number}/comments", {"body": still_firing_body(alert, last, 1, last)})
    return "commented"


def agent_on_it(gh, number, agent_bot, now, minutes, orchestrator_bot=ORCHESTRATOR_BOT):
    """Whether the agent is on the issue: its run's status comment says the run is going, started less than RUN_HOURS
    ago, or finished less than minutes ago, or the orchestration server's queue comment, less than QUEUE_HOURS old
    and with no status comment after it, says it has queued a run for it, issue #274. Returns (on it, why)."""
    queued = None
    for c in gh.paged(f"/issues/{number}/comments?per_page=100"):
        body = c.get("body") or ""
        login = (c.get("user") or {}).get("login")
        if orchestrator_bot and login == orchestrator_bot and body.startswith(QUEUE_MARKER):
            queued = c
            continue
        if login != agent_bot or not body.startswith(STATUS_MARKER):
            continue
        if queued is not None and timestamp(c.get("created_at")) >= timestamp(queued.get("created_at")):
            # The queued run started, its status comment says whether it is going
            queued = None
        if "handled-through=" not in body.split("\n", 1)[0]:
            if now - timestamp(c.get("created_at")) < datetime.timedelta(hours=RUN_HOURS):
                return True, "its run is going"
        elif now - timestamp(c.get("updated_at") or c.get("created_at")) < datetime.timedelta(minutes=minutes):
            return True, f"its run finished less than {minutes} minutes ago"
    if queued is not None and now - timestamp(queued.get("created_at")) < datetime.timedelta(hours=QUEUE_HOURS):
        return True, "the orchestration server has queued a run for it"
    return False, f"no agent run on it is queued, going or finished less than {minutes} minutes ago"


def reopenable(gh, issue, agent_bot, now, minutes, orchestrator_bot=ORCHESTRATOR_BOT):
    """Whether a closed issue for the alert can be reopened rather than opening a new one: it closed less than minutes
    ago, and the agent is on it. Returns (reopenable, why)."""
    if minutes <= 0 or issue is None:
        return False, "reopening is turned off" if minutes <= 0 else "no closed issue"
    closed_at = issue.get("closed_at")
    if not closed_at or now - timestamp(closed_at) >= datetime.timedelta(minutes=minutes):
        return False, f"#{issue['number']} closed {minutes} or more minutes ago"
    return agent_on_it(gh, issue["number"], agent_bot, now, minutes, orchestrator_bot)


def firing_again_body(alert, first, count, last, previous):
    heading = (f"{FIRING_AGAIN_HEADING} The alert fired again soon after it resolved, so this issue was reopened "
               f"rather than a new one opened. The agent isn't started again, it is already on it.\n\n"
               f"**Fired again:** {last.isoformat()}, notification `{text(alert.fingerprint, 128)}`, the last was "
               f"`{text(previous, 128)}`\n"
               f"**Reopened since:** {first.isoformat()}, {count} time{'' if count == 1 else 's'}")
    marker = REOPEN_MARKER.format(first.isoformat(), count)
    return comment_body(heading, alert.details)[: MAX_BODY - len(marker) - 1] + "\n" + marker


def reopen(gh, issue, alert, now):
    """Reopens the issue for the alert firing again, records its new fingerprint and key, so its resolve closes it, and
    edits the issue's firing again comment with the time and the count, or adds one."""
    n = issue["number"]
    body = issue.get("body") or ""
    m = MARKER_RE.search(body)
    previous = m.group(1) if m else ""
    body = MARKER_RE.sub(lambda _: MARKER.format(alert.fingerprint), body, count=1) if m else body + "\n" + MARKER.format(alert.fingerprint)
    if not KEY_MARKER_RE.search(body):
        body += "\n" + KEY_MARKER.format(alert.key)
    updated, _ = gh.request("PATCH", f"/issues/{n}", {"state": "open", "body": body})
    last = alert.at or now
    record = None
    for c in gh.paged(f"/issues/{n}/comments?per_page=100"):
        rm = REOPEN_MARKER_RE.search(c.get("body") or "")
        if rm and (c.get("user") or {}).get("type") == "Bot":
            record = (c, timestamp(rm.group(1)), int(rm.group(2)))
    if record:
        c, first, count = record
        try:
            gh.request("PATCH", f"/issues/comments/{c['id']}",
                       {"body": firing_again_body(alert, first, count + 1, last, previous)})
            return updated or issue
        except RuntimeError as e:
            print(f"::warning::Couldn't update comment {c['id']} on #{n}, adding one instead: {e}")
    gh.request("POST", f"/issues/{n}/comments", {"body": firing_again_body(alert, last, 1, last, previous)})
    return updated or issue


def pending(alert, state, grace_minutes):
    """Whether a Flux alert, firing with no open issue, is still in its grace period. Records it in state, until its
    issue is opened."""
    if alert.source != "flux" or grace_minutes <= 0 or state is None:
        return False
    record = state.get(alert.fingerprint)
    try:
        first, last = timestamp(record["first"]), timestamp(record["last"])
    except (TypeError, KeyError):
        first = last = None
    if first is None or alert.at - last > datetime.timedelta(minutes=STALE_MINUTES) or alert.at < first:
        first = alert.at
    state[alert.fingerprint] = {"first": first.isoformat(), "last": alert.at.isoformat()}
    if alert.at - first >= datetime.timedelta(minutes=grace_minutes):
        alert.details += f"\n\n**Failing since:** {first.isoformat()}, the first error event in the grace period"
        return False
    print(f"::notice::Not raising {alert.fingerprint}, {alert.title}, yet: failing since {first.isoformat()}, "
          f"it is raised when it is still failing after {grace_minutes} minutes")
    return True


def resolve_issue(gh, issue, agent_label, close_on_resolve, word, details, comment_open):
    """Closes the issue of an alert that resolved, or a Flux object that recovered, with a comment saying so, unless
    closing is turned off, an open pull request refers to it, or a human removed the agent's label, so a human is
    looking at it. When the agent, or another App, removed its own label, to hand the issue to a human for a fix outside
    the repositories, the alert resolving shows that fix has been made, so it closes it. Comments that it is leaving the
    issue open when comment_open. Returns closed, or resolved when it is left open."""
    n = issue["number"]
    labels = {(l.get("name") if isinstance(l, dict) else l) for l in issue.get("labels") or []}
    reasons = []
    if not close_on_resolve:
        reasons.append("closing on resolve is turned off")
    handed_over = agent_label not in labels
    if handed_over and gh.label_removed_by_human(n, agent_label):
        reasons.append(f"a human removed the `{agent_label}` label, so a human is looking at it")
        handed_over = False
    prs = gh.open_prs_referring_to(n)
    if prs:
        reasons.append("open pull requests refer to it: " + ", ".join(f"#{p['number']}" for p in prs))
    if reasons:
        print(f"::notice::{word}, leaving #{n} open, as " + "; ".join(reasons))
        if comment_open:
            heading = f"{word}. Leaving this issue open, as " + "; ".join(reasons) + "."
            gh.request("POST", f"/issues/{n}/comments", {"body": comment_body(heading, details)})
        return "resolved"
    heading = f"{word}, closing."
    if handed_over:
        heading = (f"{word}, closing. The agent removed the `{agent_label}` label for a human to act, the "
                   f"{'alert resolving' if word == 'Resolved' else 'object recovering'} shows that has been done.")
    gh.request("POST", f"/issues/{n}/comments", {"body": comment_body(heading, details)})
    gh.request("PATCH", f"/issues/{n}", {"state": "closed", "state_reason": "completed"})
    return "closed"


def handle(event, gh, alert_label, agent_label, close_on_resolve, max_open=10, grace_minutes=0, state=None,
           reopen_minutes=0, agent_bot="pc-dae-claude-agent[bot]", now=None, orchestrator_bot=ORCHESTRATOR_BOT):
    """Raises, updates and closes the event's alerts' issues. state holds the Flux grace period records, it is
    changed in place. An issue for the same alert that closed less than reopen_minutes ago, which the agent is on, is
    reopened rather than a new one opened, even when max_open issues are open, as reopening doesn't start the agent."""
    now = now or datetime.datetime.now(datetime.timezone.utc)
    alerts = parse(event)
    if not alerts:
        print("No alerts to act on")
        return []
    if state is not None:
        for alert in alerts:
            if alert.status == "resolved" and state.pop(alert.fingerprint, None):
                print(f"::notice::{alert.fingerprint}, {alert.title}, recovered in its grace period")
    gh.ensure_label(alert_label, "D93F0B", "Raised from an alert, by the alert workflow")
    gh.ensure_label(agent_label, "FBCA04", "The Claude agent acts on every comment")
    open_list = gh.issues("open", alert_label)
    open_count = len(open_list)
    open_issues = by_fingerprint(open_list)
    closed = closed_keys = None
    actions = []
    for alert in alerts:
        issue = open_issues.get(alert.fingerprint)
        if alert.status == "firing" and issue is None and reopen_minutes > 0:
            if closed is None:
                closed_list = gh.issues("closed", alert_label)
                closed, closed_keys = by_fingerprint(closed_list), by_key(closed_list)
            before = closed_keys.get(alert.key) or closed.get(alert.fingerprint)
            ok, why = reopenable(gh, before, agent_bot, now, reopen_minutes, orchestrator_bot)
            if ok:
                if state is not None:
                    state.pop(alert.fingerprint, None)
                issue = reopen(gh, before, alert, now)
                open_issues[alert.fingerprint] = issue
                closed_keys.pop(alert.key, None)
                open_count += 1
                print(f"::notice::Reopened #{before['number']} for {alert.fingerprint}, {alert.title}: it closed at "
                      f"{before.get('closed_at')}, and {why}")
                actions.append(("reopened", alert.fingerprint, before["number"]))
                continue
            if before is not None:
                print(f"::notice::Not reopening #{before['number']} for {alert.fingerprint}: {why}")
        if alert.status == "firing" and issue is None and pending(alert, state, grace_minutes):
            actions.append(("pending", alert.fingerprint, None))
        elif alert.status == "firing" and issue is None and max_open and open_count >= max_open:
            print(f"::warning::Not raising {alert.fingerprint}, {alert.title}: {open_count} alert issues are open, "
                  f"the limit is {max_open}")
            actions.append(("capped", alert.fingerprint, None))
        elif alert.status == "firing" and issue is None:
            if closed is None:
                closed_list = gh.issues("closed", alert_label)
                closed, closed_keys = by_fingerprint(closed_list), by_key(closed_list)
            title = alert.title if len(alert.title) <= MAX_TITLE else alert.title[: MAX_TITLE - 3] + "..."
            # Opened with only the alert label, then given the agent's label, as raise-issue does: the agent's
            # workflow starts on the issue being opened by its App only when the issue hasn't the agent's label yet,
            # and ignores its App adding the label, so an issue opened with both labels never starts the agent
            created, _ = gh.request(
                "POST",
                "/issues",
                {
                    "title": title,
                    "body": issue_body(alert, closed_keys.get(alert.key) or closed.get(alert.fingerprint)),
                    "labels": [alert_label],
                },
            )
            labelled, _ = gh.request("POST", f"/issues/{created['number']}/labels", {"labels": [agent_label]})
            created["labels"] = labelled or created.get("labels") or []
            open_issues[alert.fingerprint] = created
            if state is not None:
                state.pop(alert.fingerprint, None)
            open_count += 1
            actions.append(("opened", alert.fingerprint, created["number"]))
        elif alert.status == "firing":
            if state is not None:
                state.pop(alert.fingerprint, None)
            actions.append((still_firing(gh, issue["number"], alert), alert.fingerprint, issue["number"]))
        elif issue is None:
            actions.append(("ignored", alert.fingerprint, None))
        else:
            action = resolve_issue(gh, issue, agent_label, close_on_resolve, "Resolved", alert.details, comment_open=True)
            if action == "closed":
                del open_issues[alert.fingerprint]
                open_count -= 1
            actions.append((action, alert.fingerprint, issue["number"]))
    for action, fingerprint, number in actions:
        print(f"{action} {fingerprint}" + (f" #{number}" if number else ""))
    return actions


def queue_due(actions, state, minutes, now):
    """Whether the alert-queue job should run after an event whose handling took these actions, issue #263. Not when
    every action is a Flux alert's QUIET_ACTIONS, a repeat of an error that changed no issue's state, and state records
    that its object's dispatches gave queue=true less than minutes ago. Records now for the event's Flux alerts when it
    returns True and minutes is above 0, in state, which is changed in place."""
    flux = [fingerprint for _, fingerprint, _ in actions if fingerprint.startswith("flux-")]
    if minutes > 0 and state is not None and flux and len(flux) == len(actions) and all(
            action in QUIET_ACTIONS for action, _, _ in actions):
        due = False
        for fingerprint in flux:
            record = state.get(QUEUE_RECORD.format(fingerprint))
            # timestamp() reads a missing or invalid time as now, which would never be due
            try:
                last = datetime.datetime.fromisoformat(record) if isinstance(record, str) else None
            except ValueError:
                last = None
            if last is None or last.tzinfo is None or last > now or now - last >= datetime.timedelta(minutes=minutes):
                due = True
        if not due:
            print(f"::notice::Not running alert-queue: it ran for {', '.join(flux)} less than {minutes} minutes ago, "
                  "and this event only repeats its error")
            return False
    if minutes > 0 and state is not None:
        for fingerprint in flux:
            state[QUEUE_RECORD.format(fingerprint)] = now.isoformat()
    return True


def write_output(line):
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a", encoding="utf-8") as f:
            f.write(line + "\n")


class Kubectl:
    """Reads a cluster with kubectl, the runner's own, in-cluster, or the one a kubeconfig names."""

    def __init__(self, kubeconfig=None, run=subprocess.run):
        self.kubeconfig = kubeconfig
        self.run = run

    def get(self, resource, name, namespace):
        """The object, as a dict, None when it doesn't exist."""
        cmd = ["kubectl"] + (["--kubeconfig", self.kubeconfig] if self.kubeconfig else [])
        # No --request-timeout, or any other connection flag: with one, kubectl ignores the in-cluster config
        cmd += ["get", resource, name, "-n", namespace, "-o", "json"]
        try:
            out = self.run(cmd, capture_output=True, text=True, timeout=60)
        except (OSError, subprocess.TimeoutExpired) as e:
            raise RuntimeError(f"kubectl get {resource} {namespace}/{name}: {e}") from None
        if out.returncode != 0:
            if "NotFound" in out.stderr or "not found" in out.stderr:
                return None
            raise RuntimeError(f"kubectl get {resource} {namespace}/{name}: {out.stderr.strip()[:300]}")
        return json.loads(out.stdout)


def clusters(target_kubeconfig=None, run=subprocess.run):
    """The clusters recover can read, by their cluster-config's clusterName: the runner's own, and the one
    target_kubeconfig names when the file exists and isn't empty."""
    found = {}
    configs = [None]
    if target_kubeconfig and os.path.isfile(target_kubeconfig) and os.path.getsize(target_kubeconfig) > 0:
        configs.append(target_kubeconfig)
    for config in configs:
        kubectl = Kubectl(config, run)
        where = "the target cluster" if config else "the runner's cluster"
        try:
            cm = kubectl.get("configmap", "cluster-config", "flux-system")
        except (RuntimeError, ValueError) as e:
            print(f"::warning::Can't read {where}'s cluster-config: {e}")
            continue
        name = ((cm or {}).get("data") or {}).get("clusterName") or ""
        if not name:
            print(f"::warning::{where.capitalize()} has no flux-system/cluster-config clusterName")
            continue
        print(f"Reading {name}, {where}")
        found.setdefault(name, kubectl)
    return found


def origin(url):
    """A URL's scheme, host and port, in lower case, None when it isn't an http(s) URL."""
    try:
        parsed = urllib.parse.urlsplit(str(url or ""))
        port = parsed.port
    except ValueError:
        return None
    if parsed.scheme not in ("http", "https") or not parsed.hostname:
        return None
    default = {"http": 80, "https": 443}[parsed.scheme]
    return f"{parsed.scheme}://{parsed.hostname.lower()}" + (f":{port}" if port and port != default else "")


class Grafana:
    """Reads Grafana's active alerts, with a token that can read them, a Viewer's is enough."""

    def __init__(self, url, token=None, ca_file=None):
        self.url = url.rstrip("/")
        self.token = token
        self.context = ssl.create_default_context(cafile=ca_file) if ca_file else None

    def get(self, path):
        req = urllib.request.Request(self.url + path)
        if self.token:
            req.add_header("Authorization", f"Bearer {self.token}")
        req.add_header("Accept", "application/json")
        req.add_header("User-Agent", "alert-issues")
        try:
            with urllib.request.urlopen(req, timeout=30, context=self.context) as resp:
                return json.loads(resp.read())
        except urllib.error.HTTPError as e:
            raise RuntimeError(f"GET {path}: HTTP {e.code}") from None
        except (urllib.error.URLError, OSError, ValueError) as e:
            raise RuntimeError(f"GET {path}: {e}") from None

    def active(self):
        """(fingerprints, origins): the fingerprints of the alerts Grafana has active, firing, silenced or inhibited,
        and the origins its alert rule links have: its appUrl's, the URL it is reached at, and its alerts'
        generatorURLs'. Raises RuntimeError when it can't read them, or they don't parse."""
        alerts = self.get(GRAFANA_ALERTS_PATH)
        if not isinstance(alerts, list):
            raise RuntimeError(f"GET {GRAFANA_ALERTS_PATH}: not a list of alerts")
        fingerprints, origins = set(), {origin(self.url)}
        for a in alerts:
            fingerprint = a.get("fingerprint") if isinstance(a, dict) else None
            if not isinstance(fingerprint, str) or not FINGERPRINT_RE.match(fingerprint):
                raise RuntimeError(f"GET {GRAFANA_ALERTS_PATH}: an alert without a valid fingerprint")
            fingerprints.add(fingerprint)
            origins.add(origin(a.get("generatorURL")))
        try:
            settings = self.get("/api/frontend/settings")
            origins.add(origin(settings.get("appUrl") if isinstance(settings, dict) else None))
        except RuntimeError as e:
            print(f"::notice::Can't read Grafana's appUrl, matching issues on the URL it is reached at: {e}")
        origins.discard(None)
        return fingerprints, origins


def grafana_issue(issue):
    """The fingerprint and alert rule link of an open Grafana issue, (None, None) for any other issue."""
    body = issue.get("body") or ""
    marker = MARKER_RE.search(body)
    if not marker or marker.group(1).startswith("flux-") or not GRAFANA_SOURCE_RE.search(body):
        return None, None
    rule = GRAFANA_RULE_RE.search(body)
    return marker.group(1), (rule.group(1) if rule else None)


def reconcile_grafana(gh, grafana, alert_label, agent_label, close_on_resolve, minutes, now=None, dry_run=False):
    """Closes the open Grafana issues whose alerts Grafana no longer lists as active, as the notification that said
    they resolved may never have reached the workflow, see the module's docstring. Returns the actions, as handle does,
    none when Grafana can't be read."""
    now = now or datetime.datetime.now(datetime.timezone.utc)
    try:
        active, origins = grafana.active()
    except RuntimeError as e:
        print(f"::warning::Can't read Grafana's active alerts, leaving the Grafana issues open: {e}")
        return []
    print(f"Grafana has {len(active)} active alerts, at {', '.join(sorted(origins))}")
    actions = []
    for issue in gh.issues("open", alert_label):
        fingerprint, rule = grafana_issue(issue)
        if fingerprint is None:
            continue
        n = issue["number"]
        if origin(rule) not in origins:
            print(f"::notice::#{n}: its alert rule, {rule or 'not linked'}, isn't on this Grafana, skipping it")
            actions.append(("skipped", fingerprint, n))
            continue
        if fingerprint in active:
            print(f"#{n}: {fingerprint} is still active")
            actions.append(("firing", fingerprint, n))
            continue
        fired = last_error(gh, issue)
        if now - fired < datetime.timedelta(minutes=minutes):
            print(f"#{n}: {fingerprint} isn't active, but it last fired at {fired.isoformat()}, less than {minutes} "
                  "minutes ago")
            actions.append(("recent", fingerprint, n))
            continue
        if dry_run:
            print(f"#{n}: {fingerprint} isn't active, it last fired at {fired.isoformat()}, it would be closed")
            actions.append(("would-close", fingerprint, n))
            continue
        details = (f"Grafana no longer lists alert `{fingerprint}` as active, firing, silenced or inhibited, and it last "
                   f"fired at {fired.isoformat()}. The notification that said it had resolved didn't reach the alert "
                   "workflow, e.g. its run was cancelled while it waited for a runner, so the scheduled check read "
                   "Grafana's active alerts.")
        action = resolve_issue(gh, issue, agent_label, close_on_resolve, "Resolved", details, comment_open=False)
        actions.append(("closed" if action == "closed" else "resolved", fingerprint, n))
    for action, fingerprint, number in actions:
        print(f"{action} {fingerprint} #{number}")
    return actions


def grafana_from_env():
    """The Grafana recover and reconcile-grafana read, by GRAFANA_URL, or the agent runner's settings, None when it
    isn't set."""
    url = os.environ.get("GRAFANA_URL") or os.environ.get("CLAUDE_AGENT_GRAFANA_URL") or ""
    if not url:
        return None
    if not origin(url):
        raise ValueError(f"GRAFANA_URL, {url!r}, isn't an http(s) URL")
    ca = os.environ.get("GRAFANA_CA_FILE") or os.environ.get("CLAUDE_AGENT_GRAFANA_CA_FILE") or None
    if ca and not os.path.isfile(ca):
        print(f"::warning::GRAFANA_CA_FILE, {ca}, isn't a file, using the system's CAs")
        ca = None
    return Grafana(url, os.environ.get("GRAFANA_SERVICE_ACCOUNT_TOKEN") or None, ca)


def grafana_minutes():
    value = os.environ.get("GRAFANA_RESOLVED_MINUTES") or "10"
    try:
        return int(value)
    except ValueError:
        raise ValueError(f"GRAFANA_RESOLVED_MINUTES, {value!r}, isn't a number")


def flux_ready(obj, now, minutes):
    """(True, since) when the Flux object has been Ready, with its latest generation and not suspended, for minutes,
    otherwise (False, why)."""
    meta, spec, status = obj.get("metadata") or {}, obj.get("spec") or {}, obj.get("status") or {}
    if spec.get("suspend"):
        return False, "it is suspended"
    generation, observed = meta.get("generation"), status.get("observedGeneration")
    if generation is not None and observed != generation:
        return False, f"it hasn't reconciled generation {generation} yet, its status is for {observed}"
    ready = next((c for c in status.get("conditions") or [] if c.get("type") == "Ready"), None)
    if ready is None:
        return False, "it has no Ready condition"
    if ready.get("status") != "True":
        return False, f"it isn't Ready: {ready.get('reason')}: {text(ready.get('message'), 200)}"
    if not ready.get("lastTransitionTime"):
        return False, "its Ready condition has no lastTransitionTime"
    since = timestamp(ready.get("lastTransitionTime"))
    if now - since < datetime.timedelta(minutes=minutes):
        return False, f"it has only been Ready since {since.isoformat()}"
    return True, since


def last_error(gh, issue):
    """When the issue's alert last fired: the latest of the issue's creation and the workflow's still firing comments,
    which are edited each time it fires again."""
    last = timestamp(issue.get("created_at"))
    for comment in gh.paged(f"/issues/{issue['number']}/comments?per_page=100"):
        if still_firing_record(comment):
            last = max(last, timestamp(comment.get("updated_at") or comment.get("created_at")))
    return last


def recover(gh, alert_label, agent_label, close_on_resolve, minutes, readable, now=None):
    """Closes the open Flux issues whose objects have recovered without a recovery event reaching the workflow, see the
    module's docstring. readable is clusters()'s result, or a function returning it, called when there is a Flux issue to
    read. Returns the actions, as handle does."""
    now = now or datetime.datetime.now(datetime.timezone.utc)
    actions = []
    for issue in gh.issues("open", alert_label):
        body = issue.get("body") or ""
        marker = MARKER_RE.search(body)
        if not marker or not marker.group(1).startswith("flux-"):
            continue
        fingerprint, n = marker.group(1), issue["number"]
        obj, cluster = FLUX_OBJECT_RE.search(body), FLUX_CLUSTER_RE.search(body)
        if not obj or flux_fingerprint(*obj.groups()) != fingerprint:
            print(f"::notice::#{n}: no Flux object matching its fingerprint in its body, skipping it")
            actions.append(("skipped", fingerprint, n))
            continue
        kind, namespace, name = obj.groups()
        if kind not in FLUX_RESOURCES:
            print(f"::notice::#{n}: {kind} isn't a Flux kind it reads, skipping it")
            actions.append(("skipped", fingerprint, n))
            continue
        if callable(readable):
            readable = readable()
        if not cluster or cluster.group(1) not in readable:
            where = f"cluster {cluster.group(1)}" if cluster else "no cluster in its metadata"
            print(f"::notice::#{n}: {kind} {namespace}/{name}, {where}, isn't a cluster it can read, skipping it")
            actions.append(("skipped", fingerprint, n))
            continue
        what = f"{kind} {namespace}/{name} on {cluster.group(1)}"
        try:
            current = readable[cluster.group(1)].get(FLUX_RESOURCES[kind], name, namespace)
        except (RuntimeError, ValueError) as e:
            print(f"::warning::#{n}: can't read {what}: {e}")
            actions.append(("skipped", fingerprint, n))
            continue
        if current is None:
            print(f"::notice::#{n}: {what} doesn't exist, leaving the issue for the agent or a human")
            actions.append(("missing", fingerprint, n))
            continue
        ok, since = flux_ready(current, now, minutes)
        if not ok:
            print(f"#{n}: {what} hasn't recovered, {since}")
            actions.append(("failing", fingerprint, n))
            continue
        fired = last_error(gh, issue)
        if now - fired < datetime.timedelta(minutes=minutes):
            print(f"#{n}: {what} is Ready, but its alert last fired at {fired.isoformat()}, less than {minutes} "
                  "minutes ago")
            actions.append(("failing", fingerprint, n))
            continue
        details = (f"Flux `{kind}` `{namespace}/{name}` on `{cluster.group(1)}` has been Ready since "
                   f"{since.isoformat()}, and no error event has fired for it since {fired.isoformat()}. Flux sent no "
                   "recovery event the alert workflow acts on, e.g. a source that failed before it had an artifact "
                   "only sends NewArtifact, which the Flux Alert excludes, and a failed status patch, "
                   "PatchOperationFailed, never set Ready to False, so the scheduled check read its Ready condition.")
        action = resolve_issue(gh, issue, agent_label, close_on_resolve, "Recovered", details, comment_open=False)
        actions.append(("closed" if action == "closed" else "recovered", fingerprint, n))
    for action, fingerprint, number in actions:
        print(f"{action} {fingerprint} #{number}")
    return actions


def load_recovery(path):
    """When recover last ran, by its record in path, or None."""
    if not path or not os.path.exists(path):
        return None
    try:
        with open(path, encoding="utf-8") as f:
            return timestamp(json.load(f)["last"])
    except (OSError, ValueError, TypeError, KeyError) as e:
        # On stderr, flux-open's stdout goes to GITHUB_OUTPUT
        print(f"::warning::Ignoring the recovery record in {path}: {e}", file=sys.stderr)
        return None


def recovery_due(last, minutes, now):
    """Whether recover is due: when minutes is 0, it has no record of running, or it last ran minutes or more ago."""
    return minutes <= 0 or last is None or now - last >= datetime.timedelta(minutes=minutes)


def record_recovery(path, now):
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump({"last": now.isoformat()}, f)
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a", encoding="utf-8") as f:
            f.write("recorded=true\n")


def recovery_settings():
    value = os.environ.get("RECOVERY_INTERVAL_MINUTES") or "0"
    try:
        minutes = int(value)
    except ValueError:
        raise ValueError(f"RECOVERY_INTERVAL_MINUTES, {value!r}, isn't a number")
    path = os.environ.get("RECOVERY_STATE_FILE") or ""
    return minutes, path


def flux_open(gh, alert_label):
    """(flux, grafana): how many open alert issues are Flux's and Grafana's, the issues recover reads, so the workflow
    can skip recover's runner when there are none."""
    flux = grafana = 0
    for issue in gh.issues("open", alert_label):
        marker = MARKER_RE.search(issue.get("body") or "")
        if marker and marker.group(1).startswith("flux-"):
            flux += 1
        elif grafana_issue(issue)[0]:
            grafana += 1
    return flux, grafana


def load_state(path):
    if not path or not os.path.exists(path):
        return {}
    try:
        with open(path, encoding="utf-8") as f:
            state = json.load(f)
        return state if isinstance(state, dict) else {}
    except (OSError, ValueError) as e:
        print(f"::warning::Ignoring the grace period records in {path}: {e}")
        return {}


def save_state(path, state):
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(state, f, sort_keys=True)
    write_output("state-changed=true")


def target_repo():
    repo = os.environ.get("TARGET_REPO") or os.environ.get("GITHUB_REPOSITORY") or ""
    if not re.match(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", repo):
        raise ValueError(f"TARGET_REPO or GITHUB_REPOSITORY, {repo!r}, isn't owner/repo")
    return GitHub(os.environ.get("GITHUB_API_URL", "https://api.github.com"), os.environ["GH_TOKEN"], repo)


def main(argv):
    if len(argv) != 2 or argv[1] not in ("handle", "state-key", "recover", "flux-open", "reconcile-grafana"):
        print(__doc__, file=sys.stderr)
        return 2
    now = datetime.datetime.now(datetime.timezone.utc)
    if argv[1] == "flux-open":
        try:
            interval, record = recovery_settings()
            count, grafana = flux_open(target_repo(), os.environ.get("ALERT_LABEL") or "alert")
        except (ValueError, RuntimeError) as e:
            print(f"::error::{e}", file=sys.stderr)
            return 1
        last = load_recovery(record)
        due = recovery_due(last, interval, now)
        if not due:
            print(f"::notice::recover last ran at {last.isoformat()}, less than {interval} minutes ago, so it isn't "
                  "due", file=sys.stderr)
        print(f"count={count}")
        print(f"grafana={grafana}")
        print(f"due={str(due).lower()}")
        return 0
    if argv[1] == "recover":
        try:
            interval, record = recovery_settings()
            last = load_recovery(record)
            if not recovery_due(last, interval, now):
                print(f"::notice::recover last ran at {last.isoformat()}, less than {interval} minutes ago, so it "
                      "isn't due, leaving the issues to its next run")
                return 0
            # Before it runs, so a run that fails doesn't make every dispatch start another at once
            if record:
                record_recovery(record, now)
            minutes = int(os.environ.get("FLUX_RECOVERED_MINUTES") or "15")
            resolved_minutes = grafana_minutes()
            grafana = grafana_from_env()
            gh = target_repo()
            alert_label = os.environ.get("ALERT_LABEL") or "alert"
            agent_label = os.environ.get("AGENT_LABEL") or "claude"
            close = (os.environ.get("CLOSE_ON_RESOLVE") or "true").lower() == "true"
            failed = None
            try:
                recover(gh, alert_label, agent_label, close, minutes,
                        lambda: clusters(os.environ.get("TARGET_KUBECONFIG")), now)
            except RuntimeError as e:
                # The Grafana issues are still read
                failed = e
            if grafana is None:
                print("::notice::Neither GRAFANA_URL nor CLAUDE_AGENT_GRAFANA_URL is set, leaving the Grafana issues")
            else:
                reconcile_grafana(gh, grafana, alert_label, agent_label, close, resolved_minutes, now)
            if failed:
                raise failed
        except (ValueError, RuntimeError) as e:
            print(f"::error::{e}", file=sys.stderr)
            return 1
        return 0
    if argv[1] == "reconcile-grafana":
        try:
            resolved_minutes = grafana_minutes()
            grafana = grafana_from_env()
            if grafana is None:
                print("::error::Neither GRAFANA_URL nor CLAUDE_AGENT_GRAFANA_URL is set", file=sys.stderr)
                return 1
            reconcile_grafana(
                target_repo(),
                grafana,
                os.environ.get("ALERT_LABEL") or "alert",
                os.environ.get("AGENT_LABEL") or "claude",
                (os.environ.get("CLOSE_ON_RESOLVE") or "true").lower() == "true",
                resolved_minutes,
                now,
                (os.environ.get("DRY_RUN") or "false").lower() == "true",
            )
        except (ValueError, RuntimeError) as e:
            print(f"::error::{e}", file=sys.stderr)
            return 1
        return 0
    with open(os.environ["GITHUB_EVENT_PATH"], encoding="utf-8") as f:
        event = json.load(f)
    try:
        grace = int(os.environ.get("FLUX_GRACE_MINUTES") or "5")
    except ValueError:
        print(f"::error::FLUX_GRACE_MINUTES, {os.environ.get('FLUX_GRACE_MINUTES')!r}, isn't a number", file=sys.stderr)
        return 1
    try:
        reopen_minutes = int(os.environ.get("REOPEN_MINUTES") or "30")
    except ValueError:
        print(f"::error::REOPEN_MINUTES, {os.environ.get('REOPEN_MINUTES')!r}, isn't a number", file=sys.stderr)
        return 1
    if argv[1] == "state-key":
        print(f"key={state_key(event, grace)}")
        return 0
    try:
        queue_minutes = int(os.environ.get("QUEUE_INTERVAL_MINUTES") or "0")
    except ValueError:
        print(f"::error::QUEUE_INTERVAL_MINUTES, {os.environ.get('QUEUE_INTERVAL_MINUTES')!r}, isn't a number",
              file=sys.stderr)
        return 1
    state_file = os.environ.get("STATE_FILE") or ""
    state = load_state(state_file)
    before = json.dumps(state, sort_keys=True)
    try:
        gh = target_repo()
        actions = handle(
            event,
            gh,
            os.environ.get("ALERT_LABEL") or "alert",
            os.environ.get("AGENT_LABEL") or "claude",
            (os.environ.get("CLOSE_ON_RESOLVE") or "true").lower() == "true",
            int(os.environ.get("MAX_OPEN_ISSUES") or "10"),
            grace,
            state,
            reopen_minutes,
            os.environ.get("AGENT_BOT") or "pc-dae-claude-agent[bot]",
            orchestrator_bot=os.environ.get("ORCHESTRATOR_BOT", ORCHESTRATOR_BOT),
        )
        # Only with a STATE_FILE is the record kept between runs
        due = queue_due(actions, state if state_file else None, queue_minutes, now)
        write_output(f"queue={str(due).lower()}")
    except (ValueError, RuntimeError) as e:
        print(f"::error::{e}", file=sys.stderr)
        return 1
    finally:
        if state_file and json.dumps(state, sort_keys=True) != before:
            save_state(state_file, state)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
