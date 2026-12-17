#!/usr/bin/env python3
"""Turns alerts, sent to a repository as repository_dispatch events, into GitHub issues for the Claude agent.

Grafana's webhook contact points, whose custom payload pc-dae/observability's grafana chart provisions, Alertmanager,
whose receiver sends its webhook data as an alertmanager-alert event, and Flux's notification-controller, with a
githubdispatch Provider, send the events. For each alert in an event:

- firing, no open issue for it: opens an issue, labelled with the alert label and the agent's label. The issue is opened
  by the Claude agent's GitHub App, so it starts the agent.
- firing, an open issue: comments that it is still firing. The agent ignores its own App's comments.
- resolved, an open issue: comments that it has resolved and closes the issue, unless an open pull request refers to
  the issue, the agent's label has been removed, so a human is looking at it, or closing is turned off.
- resolved, no open issue: nothing.

It opens no new issue while MAX_OPEN_ISSUES alert issues are open, so an alert storm can't flood the agent.

Each issue's body holds the alert's fingerprint in an HTML comment, which finds it again. Only the standard library is
used, so it runs on any runner with Python 3.

The issues are raised on the repository the events were sent to, the cluster's configuration repository. The agent
there diagnoses the alert, and raises issues on other repositories, e.g. an application's, when the fix belongs there.

Usage:
  alert_issues.py handle   raises, updates and closes the issues on TARGET_REPO

Environment:
  GITHUB_EVENT_PATH  the repository_dispatch event
  GITHUB_API_URL     default https://api.github.com
  GH_TOKEN           a token that can write issues and read pull requests on TARGET_REPO
  TARGET_REPO        owner/repo, the repository the events were sent to, default GITHUB_REPOSITORY
  ALERT_LABEL        default alert
  AGENT_LABEL        default claude
  CLOSE_ON_RESOLVE   default true
  MAX_OPEN_ISSUES    default 10, 0 for no limit
"""

import hashlib
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

VERSION = "2.1"

MARKER = "<!-- alert-fingerprint: {} -->"
MARKER_RE = re.compile(r"<!-- alert-fingerprint: ([A-Za-z0-9_.:-]{1,128}) -->")
FINGERPRINT_RE = re.compile(r"^[A-Za-z0-9_.:-]{1,128}$")
# Flux reasons that mean an object it reported an error for has recovered
FLUX_RECOVERED = re.compile(r"(Succeeded|Ready)$")
# The sources that send alerts in the webhook format, Alertmanager's, with an alerts list, and their names in issues
WEBHOOK_SOURCES = {"grafana": "Grafana", "alertmanager": "Alertmanager"}
MAX_TITLE = 200
MAX_BODY = 60000


class Alert:
    def __init__(self, source, fingerprint, status, title, details):
        self.source = source
        self.fingerprint = fingerprint
        self.status = status  # firing or resolved
        self.title = title
        self.details = details  # Markdown, for the issue and comments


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
    """The alerts in a Grafana or Alertmanager payload, both of which have Alertmanager's webhook fields."""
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
                ("Alert rule", "generatorURL"),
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
            f"**Status:** {status}, since {text(a.get('startsAt'), 40)}"
            + (f", ended {text(a.get('endsAt'), 40)}" if status == "resolved" else ""),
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
        alerts.append(Alert(source, fingerprint, status, title, "\n".join(details)))
    return alerts


def flux_alerts(payload, event_type):
    obj = payload.get("involvedObject") or {}
    kind, namespace, name = obj.get("kind") or "", obj.get("namespace") or "", obj.get("name") or ""
    if not kind or not name:
        raise ValueError("a Flux event without its involvedObject's kind and name")
    severity = payload.get("severity") or ""
    reason = payload.get("reason") or ""
    if severity == "error":
        status = "firing"
    elif FLUX_RECOVERED.search(reason):
        status = "resolved"
    else:
        print(f"::notice::Ignoring a Flux {severity} event, {reason}, for {kind}/{namespace}/{name}")
        return []
    key = f"{kind}/{namespace}/{name}"
    fingerprint = "flux-" + hashlib.sha256(key.encode()).hexdigest()[:16]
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
    return [Alert("flux", fingerprint, status, title, "\n".join(details))]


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
    raise ValueError(f"an event, {event_type!r}, that isn't from Grafana, Alertmanager or Flux")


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


def run_url():
    server = os.environ.get("GITHUB_SERVER_URL", "https://github.com")
    repo, run = os.environ.get("GITHUB_REPOSITORY"), os.environ.get("GITHUB_RUN_ID")
    return f"{server}/{repo}/actions/runs/{run}" if repo and run else None


def issue_body(alert, previous):
    run = run_url()
    lines = [
        "An alert is firing. Investigate it, find the cause and fix it with a pull request, or say why no change is",
        "needed. When the fix belongs in another repository, e.g. an application's, raise an issue there and link it",
        "here. Alerts are a guide: if it is transient, already being fixed or not worth a change, say so. If it needs a",
        "human rather than you, say so and remove the agent's label. The comments the alert workflow adds below are",
        "status updates: it comments while the alert is still firing, and closes this issue when the alert resolves,",
        "unless an open pull request refers to it or the agent's label has been removed.",
        "",
        alert.details,
    ]
    if previous:
        lines += ["", f"The same alert was raised before in #{previous['number']}."]
    lines += ["", "---", "Raised by the alert workflow" + (f", {run}" if run else ""), MARKER.format(alert.fingerprint)]
    body = "\n".join(lines)
    return body if len(body) <= MAX_BODY else body[: MAX_BODY - 200] + "\n\n_Truncated_\n" + MARKER.format(alert.fingerprint)


def comment_body(heading, alert):
    run = run_url()
    body = f"{heading}\n\n{alert.details}" + (f"\n\n---\nAlert workflow run: {run}" if run else "")
    return body[:MAX_BODY]


def handle(event, gh, alert_label, agent_label, close_on_resolve, max_open=10):
    alerts = parse(event)
    if not alerts:
        print("No alerts to act on")
        return []
    gh.ensure_label(alert_label, "D93F0B", "Raised from an alert, by the alert workflow")
    gh.ensure_label(agent_label, "FBCA04", "The Claude agent acts on every comment")
    open_list = gh.issues("open", alert_label)
    open_count = len(open_list)
    open_issues = by_fingerprint(open_list)
    closed = None
    actions = []
    for alert in alerts:
        issue = open_issues.get(alert.fingerprint)
        if alert.status == "firing" and issue is None and max_open and open_count >= max_open:
            print(f"::warning::Not raising {alert.fingerprint}, {alert.title}: {open_count} alert issues are open, "
                  f"the limit is {max_open}")
            actions.append(("capped", alert.fingerprint, None))
        elif alert.status == "firing" and issue is None:
            if closed is None:
                closed = by_fingerprint(gh.issues("closed", alert_label))
            title = alert.title if len(alert.title) <= MAX_TITLE else alert.title[: MAX_TITLE - 3] + "..."
            # Opened with only the alert label, then given the agent's label, as raise-issue does: the agent's
            # workflow starts on the issue being opened by its App only when the issue hasn't the agent's label yet,
            # and ignores its App adding the label, so an issue opened with both labels never starts the agent
            created, _ = gh.request(
                "POST",
                "/issues",
                {
                    "title": title,
                    "body": issue_body(alert, closed.get(alert.fingerprint)),
                    "labels": [alert_label],
                },
            )
            labelled, _ = gh.request("POST", f"/issues/{created['number']}/labels", {"labels": [agent_label]})
            created["labels"] = labelled or created.get("labels") or []
            open_issues[alert.fingerprint] = created
            open_count += 1
            actions.append(("opened", alert.fingerprint, created["number"]))
        elif alert.status == "firing":
            gh.request("POST", f"/issues/{issue['number']}/comments", {"body": comment_body("Still firing.", alert)})
            actions.append(("commented", alert.fingerprint, issue["number"]))
        elif issue is None:
            actions.append(("ignored", alert.fingerprint, None))
        else:
            n = issue["number"]
            labels = {(l.get("name") if isinstance(l, dict) else l) for l in issue.get("labels") or []}
            reasons = []
            if not close_on_resolve:
                reasons.append("closing on resolve is turned off")
            if agent_label not in labels:
                reasons.append(f"the `{agent_label}` label has been removed, so a human is looking at it")
            prs = gh.open_prs_referring_to(n)
            if prs:
                reasons.append("open pull requests refer to it: " + ", ".join(f"#{p['number']}" for p in prs))
            if reasons:
                heading = "Resolved. Leaving this issue open, as " + "; ".join(reasons) + "."
                gh.request("POST", f"/issues/{n}/comments", {"body": comment_body(heading, alert)})
                actions.append(("resolved", alert.fingerprint, n))
            else:
                gh.request("POST", f"/issues/{n}/comments", {"body": comment_body("Resolved, closing.", alert)})
                gh.request("PATCH", f"/issues/{n}", {"state": "closed", "state_reason": "completed"})
                del open_issues[alert.fingerprint]
                open_count -= 1
                actions.append(("closed", alert.fingerprint, n))
    for action, fingerprint, number in actions:
        print(f"{action} {fingerprint}" + (f" #{number}" if number else ""))
    return actions


def main(argv):
    if len(argv) != 2 or argv[1] != "handle":
        print(__doc__, file=sys.stderr)
        return 2
    with open(os.environ["GITHUB_EVENT_PATH"], encoding="utf-8") as f:
        event = json.load(f)
    try:
        repo = os.environ.get("TARGET_REPO") or os.environ.get("GITHUB_REPOSITORY") or ""
        if not re.match(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", repo):
            raise ValueError(f"TARGET_REPO or GITHUB_REPOSITORY, {repo!r}, isn't owner/repo")
        gh = GitHub(os.environ.get("GITHUB_API_URL", "https://api.github.com"), os.environ["GH_TOKEN"], repo)
        handle(
            event,
            gh,
            os.environ.get("ALERT_LABEL") or "alert",
            os.environ.get("AGENT_LABEL") or "claude",
            (os.environ.get("CLOSE_ON_RESOLVE") or "true").lower() == "true",
            int(os.environ.get("MAX_OPEN_ISSUES") or "10"),
        )
    except (ValueError, RuntimeError) as e:
        print(f"::error::{e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
