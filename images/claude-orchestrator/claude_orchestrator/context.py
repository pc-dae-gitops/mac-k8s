"""The alert context bundle, issue #251: what the agent's first tool calls on an alert issue always gather, collected
by cheap code before the scheduler starts the agent, and posted on the issue as a notice.

From the alert's labels in the issue's body, the alert workflow's Labels table, or a Flux alert's Object line, it
finds the namespace, pod, workload, container, node and Flux object involved, and reads, with the server's own
read-only ServiceAccount:

- the pods involved: phase, readiness, restarts, the last termination's reason and exit code, a waiting reason
- the namespace's events in the last eventsMinutes, de-duplicated, warnings first, or the node's
- the last logLines warning and error lines of the involved pods' containers, redacted, only in logNamespaces
- the Ready conditions of the namespace's HelmReleases and Kustomizations, or of those not Ready anywhere when there
  is no namespace
- the pull requests merged in the last mergesHours on the configured repositories and contextBundle.repositories

Each section is cut to maxSectionChars, and the whole to MAX_BODY, and it stops gathering after deadlineSeconds. It
reads the cluster only when contextBundle.cluster is set and the alert is for that cluster. Everything it quotes from the cluster is
untrusted: mentions, the trigger phrase, HTML comments and code fences are neutralised, and credentials redacted, see
redact(). It never reads Secrets, ConfigMaps or custom resources other than Flux's HelmReleases and Kustomizations.
"""

import calendar
import logging
import re
import time
from dataclasses import dataclass, field
from typing import Callable, Dict, List, Tuple

log = logging.getLogger(__name__)

MARKER = "<!-- claude-orchestrator"
KIND = "context"
NOTICE = f"{MARKER}: {KIND} -->"
# GitHub's limit on a comment is 65536 characters
MAX_BODY = 60000

NAMESPACE = re.compile(r"^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$")
NAME = re.compile(r"^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$")
REPO = re.compile(r"^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$")

# The labels each part of an alert may be under: Prometheus', New Relic's and OpenTelemetry's names
LABELS: Dict[str, Tuple[str, ...]] = {
    "cluster": ("cluster", "clusterName", "k8s.cluster.name"),
    "namespace": ("namespace", "namespaceName", "k8s.namespace.name", "exported_namespace"),
    "pod": ("pod", "podName", "k8s.pod.name", "exported_pod"),
    "container": ("container", "containerName", "k8s.container.name"),
    "deployment": ("deployment", "deploymentName", "k8s.deployment.name"),
    "statefulset": ("statefulset", "statefulsetName", "k8s.statefulset.name"),
    "daemonset": ("daemonset", "daemonsetName", "k8s.daemonset.name"),
    "job": ("job_name", "jobName", "k8s.job.name"),
    "node": ("node", "nodeName", "k8s.node.name"),
    "helmrelease": ("helmrelease", "helmRelease"),
    "kustomization": ("kustomization",),
}
LABEL_ROW = re.compile(r"^\| `([^`]{1,100})` \| (.*) \|$")
FLUX_OBJECT = re.compile(r"^\*\*Object:\*\* `([A-Za-z]{1,63})` `([a-z0-9.-]{0,253})/([a-z0-9.-]{1,253})`", re.M)

WARNING_LINE = re.compile(r"(?i)\b(warn(ing)?|err(or)?s?|fatal|panic|exception|fail(ed|ure|ing)?|crit(ical)?|"
                          r"level=(warn|error|fatal)|timeout|refused|denied|oomkilled|traceback)\b")

# Credentials, in the forms logs and messages show them
REDACTIONS: List[Tuple[re.Pattern, str]] = [
    (re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(-----END [A-Z ]*PRIVATE KEY-----|$)", re.S),
     "[REDACTED PRIVATE KEY]"),
    (re.compile(r"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}"), r"\1 [REDACTED]"),
    (re.compile(r"\beyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*"), "[REDACTED JWT]"),
    (re.compile(r"\b(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})"), "[REDACTED TOKEN]"),
    (re.compile(r"\b(NRAK|NRII|NRJS|NRAL)-[A-Za-z0-9]{10,}"), "[REDACTED KEY]"),
    (re.compile(r"\b(AKIA|ASIA)[0-9A-Z]{16}\b"), "[REDACTED KEY]"),
    (re.compile(r"\b(xox[abprs]-[A-Za-z0-9-]{10,}|sk-[A-Za-z0-9_-]{20,}|hvs\.[A-Za-z0-9_-]{20,})"),
     "[REDACTED TOKEN]"),
    (re.compile(r"(?i)([a-z][a-z0-9+.-]*://)[^\s/:@]+:[^\s/@]+@"), r"\1[REDACTED]@"),
    (re.compile(r"(?i)((?:password|passwd|pwd|secret|token|api[_-]?key|apikey|access[_-]?key|private[_-]?key|"
                r"client[_-]?secret|authorization|credentials?|session[_-]?id|cookie)[\"']?\s*[:=]\s*)"
                r"(\"[^\"]*\"|'[^']*'|[^\s,;&}]+)"), r"\1[REDACTED]"),
    (re.compile(r"(?i)[a-z0-9._%+-]{1,64}@[a-z0-9.-]{1,253}\.[a-z]{2,}"), "[REDACTED EMAIL]"),
]


def redact(text: str) -> str:
    for pattern, replacement in REDACTIONS:
        text = pattern.sub(replacement, text)
    return text


@dataclass
class BundleConfig:
    """config.contextBundle, see the chart's values.yaml."""

    enabled: bool = True
    # A bundle is posted before the first run on an alert issue, and again before a later run once the last is this
    # many minutes old. 0 posts one only before the first run
    refresh_minutes: int = 30
    max_section_chars: int = 4000
    events_minutes: int = 60
    max_events: int = 25
    max_pods: int = 10
    log_pods: int = 3
    log_lines: int = 20
    log_tail_lines: int = 500
    merges_hours: int = 24
    max_merges: int = 15
    # The app repositories whose merges it lists as well as the configured repositories', owner/name
    repositories: List[str] = field(default_factory=list)
    # The only namespaces whose pods' logs it reads, an allowlist, none by default: logs go to a GitHub issue, and
    # redaction is pattern based. The chart grants get pods/log with a Role in each of these, and nowhere else
    log_namespaces: List[str] = field(default_factory=list)
    # This cluster's name. The cluster sections are gathered only when it is set, and the alert's cluster label names
    # it or the alert has none: "" gathers only the merges, so another cluster's alert never gets this one's pods
    cluster: str = ""
    # How long it may take, in seconds: it stops gathering when this has passed, and the scheduler waits no longer
    # for it, so a slow API server or GitHub can't hold the other queued runs back
    deadline_seconds: int = 20


_BUNDLE_KEYS = {
    "enabled": "enabled", "refreshMinutes": "refresh_minutes", "maxSectionChars": "max_section_chars",
    "eventsMinutes": "events_minutes", "maxEvents": "max_events", "maxPods": "max_pods", "logPods": "log_pods",
    "logLines": "log_lines", "logTailLines": "log_tail_lines", "mergesHours": "merges_hours",
    "maxMerges": "max_merges", "repositories": "repositories", "logNamespaces": "log_namespaces",
    "cluster": "cluster", "deadlineSeconds": "deadline_seconds",
}


def parse_bundle(data) -> BundleConfig:
    if data is None:
        data = {}
    if not isinstance(data, dict):
        raise ValueError("contextBundle must be an object")
    unknown = set(data) - set(_BUNDLE_KEYS)
    if unknown:
        raise ValueError(f"contextBundle has unknown keys {sorted(unknown)}, known: {sorted(_BUNDLE_KEYS)}")
    kwargs = {attr: data[key] for key, attr in _BUNDLE_KEYS.items() if data.get(key) is not None}
    b = BundleConfig(**kwargs)
    if not isinstance(b.enabled, bool):
        raise ValueError("contextBundle.enabled must be true or false")
    for key in ("refresh_minutes", "max_section_chars", "events_minutes", "max_events", "max_pods", "log_pods",
                "log_lines", "log_tail_lines", "merges_hours", "max_merges"):
        value = getattr(b, key)
        if not isinstance(value, int) or isinstance(value, bool) or value < 0:
            raise ValueError(f"contextBundle.{key} must be a whole number, 0 or above, not {value!r}")
    if not 200 <= b.max_section_chars <= 10000:
        raise ValueError("contextBundle.maxSectionChars must be between 200 and 10000")
    if not isinstance(b.repositories, list) or not all(isinstance(r, str) and REPO.match(r) for r in b.repositories):
        raise ValueError("contextBundle.repositories must be a list of owner/name")
    if not isinstance(b.log_namespaces, list) or \
            not all(isinstance(n, str) and NAMESPACE.match(n) for n in b.log_namespaces):
        raise ValueError("contextBundle.logNamespaces must be a list of namespace names")
    if not isinstance(b.cluster, str) or (b.cluster and not re.match(r"^[A-Za-z0-9._-]{1,200}$", b.cluster)):
        raise ValueError("contextBundle.cluster must be a cluster name, or \"\"")
    if not isinstance(b.deadline_seconds, int) or isinstance(b.deadline_seconds, bool) or \
            not 1 <= b.deadline_seconds <= 120:
        raise ValueError("contextBundle.deadlineSeconds must be a whole number from 1 to 120")
    return b


def alert_labels(body: str) -> Dict[str, str]:
    """The alert's labels from the issue's body: the alert workflow's Labels table, and a Flux alert's Object line and
    Metadata table."""
    labels: Dict[str, str] = {}
    for line in (body or "").splitlines():
        m = LABEL_ROW.match(line.strip())
        if m:
            value = m.group(2).replace("\\|", "|").replace("\u200b", "").strip()
            labels.setdefault(m.group(1), value)
    m = FLUX_OBJECT.search(body or "")
    if m:
        kind, namespace, name = m.groups()
        labels["fluxKind"], labels["fluxNamespace"], labels["fluxName"] = kind, namespace, name
    return labels


def targets(labels: Dict[str, str]) -> Dict[str, str]:
    """What the alert is about, each valid as a Kubernetes name, so it is safe in an API path."""
    found: Dict[str, str] = {}
    for part, names in LABELS.items():
        for n in names:
            value = (labels.get(n) or "").strip()
            if value and (NAMESPACE.match(value) if part == "namespace" else NAME.match(value) or part == "cluster"):
                found[part] = value
                break
    kind, ns, name = labels.get("fluxKind", ""), labels.get("fluxNamespace", ""), labels.get("fluxName", "")
    if kind and name and NAME.match(name) and (not ns or NAMESPACE.match(ns)):
        if ns:
            found.setdefault("namespace", ns)
        if kind in ("HelmRelease", "Kustomization"):
            found[kind.lower()] = name
        if kind in ("Deployment", "StatefulSet", "DaemonSet"):
            found[kind.lower()] = name
    if "cluster" in found and not re.match(r"^[A-Za-z0-9._-]{1,200}$", found["cluster"]):
        del found["cluster"]
    return found


def parse_time(value) -> float:
    if not value:
        return 0.0
    try:
        return float(calendar.timegm(time.strptime(str(value)[:19], "%Y-%m-%dT%H:%M:%S")))
    except ValueError:
        return 0.0


def iso(ts: float) -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(ts))


class Builder:
    """Builds the bundle. kube is the server's Kubernetes client, client(repo) a GitHub client for a repository, safe
    breaks the trigger phrase up."""

    def __init__(self, bundle: BundleConfig, kube, client: Callable, repositories: List[str],
                 safe: Callable[[str], str], clock: Callable[[], float] = time.time,
                 timer: Callable[[], float] = time.monotonic):
        self.bundle = bundle
        self.timer = timer
        self.started = timer()
        self.kube = kube
        self.client = client
        self.repositories = repositories
        self.safe = safe
        self.clock = clock

    def late(self) -> bool:
        """Whether its deadlineSeconds have passed: it gathers nothing more."""
        return self.timer() - self.started >= self.bundle.deadline_seconds

    # --- quoting what the cluster says

    def clean(self, text, limit: int = 300, table: bool = True) -> str:
        """One untrusted value, on one line: redacted, no mentions, HTML comments, code fences or, in a table, table
        separators, the trigger phrase broken up."""
        text = " ".join(str(text if text is not None else "").split())
        text = redact(text)
        text = text.replace("@", "@\u200b").replace("<!--", "&lt;!--").replace("`", "'")
        if table:
            text = text.replace("|", "\\|")
        text = self.safe(text)
        return text[:limit] + ("..." if len(text) > limit else "")

    def cut(self, lines: List[str]) -> str:
        """A section's lines, cut at a line to maxSectionChars."""
        out, size, limit = [], 0, self.bundle.max_section_chars
        for i, line in enumerate(lines):
            if size + len(line) + 1 > limit:
                out.append(f"_... {len(lines) - i} more lines left out, over {limit} characters_")
                break
            out.append(line)
            size += len(line) + 1
        return "\n".join(out)

    # --- the sections

    def pods(self, t: Dict[str, str]) -> Tuple[List[Dict], List[str]]:
        """The pods involved, and the section's lines."""
        ns = t.get("namespace")
        if not ns:
            return [], ["_No namespace in the alert's labels._"]
        pods = (self.kube.get(f"/api/v1/namespaces/{ns}/pods") or {}).get("items") or []
        if t.get("pod"):
            chosen = [p for p in pods if (p.get("metadata") or {}).get("name") == t["pod"]]
            what = f"pod `{t['pod']}`"
        else:
            workload = next((t[k] for k in ("deployment", "statefulset", "daemonset", "job", "helmrelease")
                             if t.get(k)), "")
            if workload:
                chosen = [p for p in pods if (p.get("metadata") or {}).get("name", "").startswith(workload + "-")]
                what = f"pods of `{workload}`"
            else:
                chosen = [p for p in pods if not healthy(p)]
                what = "pods not ready or restarting"
        if t.get("node") and not t.get("pod"):
            chosen = [p for p in chosen if (p.get("spec") or {}).get("nodeName") == t["node"]] or chosen
        chosen.sort(key=lambda p: (healthy(p), -restarts(p), (p.get("metadata") or {}).get("name", "")))
        lines = [f"{len(chosen)} {what} in `{ns}`, of {len(pods)} pods" +
                 (f", the first {self.bundle.max_pods}" if len(chosen) > self.bundle.max_pods else "") + "."]
        if chosen:
            lines += ["", "| Pod | Phase | Ready | Restarts | Last termination | Waiting |", "| --- | --- | --- | --- | --- | --- |"]
        for p in chosen[:self.bundle.max_pods]:
            meta, status = p.get("metadata") or {}, p.get("status") or {}
            cs = status.get("containerStatuses") or []
            ready = f"{sum(1 for c in cs if c.get('ready'))}/{len(cs)}"
            terms, waits = [], []
            for c in cs:
                last = ((c.get("lastState") or {}).get("terminated") or {})
                if last:
                    terms.append(f"{c.get('name')}: {last.get('reason') or '?'}, exit {last.get('exitCode')}, "
                                 f"{last.get('finishedAt') or ''}")
                waiting = ((c.get("state") or {}).get("waiting") or {})
                if waiting:
                    waits.append(f"{c.get('name')}: {waiting.get('reason') or '?'}")
            lines.append(f"| `{self.clean(meta.get('name'), 100)}` | {self.clean(status.get('phase'), 30)} | {ready} | "
                         f"{restarts(p)} | {self.clean('; '.join(terms), 300) or '-'} | "
                         f"{self.clean('; '.join(waits), 200) or '-'} |")
        return chosen, lines

    def events(self, t: Dict[str, str]) -> List[str]:
        ns, node = t.get("namespace"), t.get("node")
        if ns:
            path, what = f"/api/v1/namespaces/{ns}/events", f"in `{ns}`"
            items = (self.kube.get(path) or {}).get("items") or []
        elif node:
            what = f"for node `{node}`"
            items = (self.kube.get("/api/v1/events", {"fieldSelector": f"involvedObject.kind=Node,involvedObject.name={node}"})
                     or {}).get("items") or []
        else:
            return ["_No namespace or node in the alert's labels._"]
        since = self.clock() - self.bundle.events_minutes * 60
        groups: Dict[Tuple, Dict] = {}
        for e in items:
            when = max(parse_time(e.get("lastTimestamp")), parse_time(e.get("eventTime")),
                       parse_time((e.get("series") or {}).get("lastObservedTime")),
                       parse_time((e.get("metadata") or {}).get("creationTimestamp")))
            if when < since:
                continue
            obj = e.get("involvedObject") or e.get("regarding") or {}
            key = (e.get("type") or "", e.get("reason") or "", obj.get("kind") or "", obj.get("name") or "",
                   e.get("message") or e.get("note") or "")
            g = groups.setdefault(key, {"count": 0, "last": 0.0})
            g["count"] += max(int(e.get("count") or (e.get("series") or {}).get("count") or 1), 1)
            g["last"] = max(g["last"], when)
        if not groups:
            return [f"No events {what} in the last {self.bundle.events_minutes} minutes."]
        rows = sorted(groups.items(), key=lambda kv: (kv[0][0] != "Warning", -kv[1]["last"]))
        lines = [f"{len(rows)} distinct events {what} in the last {self.bundle.events_minutes} minutes, warnings first"
                 + (f", the first {self.bundle.max_events}" if len(rows) > self.bundle.max_events else "") + ".", "",
                 "| Last seen | Type | Reason | Object | Count | Message |", "| --- | --- | --- | --- | --- | --- |"]
        for (kind, reason, okind, oname, message), g in rows[:self.bundle.max_events]:
            lines.append(f"| {iso(g['last'])} | {self.clean(kind, 20)} | {self.clean(reason, 60)} | "
                         f"{self.clean(okind, 30)}/{self.clean(oname, 100)} | {g['count']} | {self.clean(message, 300)} |")
        return lines

    def logs(self, t: Dict[str, str], pods: List[Dict]) -> List[str]:
        ns = t.get("namespace")
        if not ns or not pods:
            return ["_No pods involved, so no logs._"]
        if ns not in self.bundle.log_namespaces:
            return [f"_Logs aren't read in `{ns}`, it isn't in contextBundle.logNamespaces._"]
        if not self.bundle.log_lines or not self.bundle.log_pods:
            return ["_Logs are turned off, contextBundle.logLines or logPods is 0._"]
        lines: List[str] = []
        for p in pods[:self.bundle.log_pods]:
            meta, status = p.get("metadata") or {}, p.get("status") or {}
            name = meta.get("name", "")
            if not NAME.match(name):
                continue
            statuses = {c.get("name"): c for c in status.get("containerStatuses") or []}
            containers = [c.get("name") for c in (p.get("spec") or {}).get("containers") or []]
            if t.get("container") in containers:
                containers = [t["container"]]
            for c in containers:
                if not c or not NAME.match(c):
                    continue
                cs = statuses.get(c) or {}
                for previous in ([True] if cs.get("restartCount") else []) + [False]:
                    if self.late():
                        lines.append(f"_Stopped reading logs, over its {self.bundle.deadline_seconds} seconds._")
                        return lines
                    params = {"container": c, "tailLines": self.bundle.log_tail_lines, "limitBytes": 262144}
                    if previous:
                        params["previous"] = "true"
                    try:
                        text = self.kube.text(f"/api/v1/namespaces/{ns}/pods/{name}/log", params)
                    except Exception as e:  # noqa: BLE001 - a container that hasn't started has no log
                        text = None
                        err = str(e)
                    which = f"`{name}` container `{c}`" + (", its previous instance" if previous else "")
                    if text is None:
                        lines += [f"{which}: couldn't read its log, {self.clean(err, 200)}", ""]
                        continue
                    hits = [line for line in text.splitlines() if WARNING_LINE.search(line)]
                    if not hits:
                        lines += [f"{which}: no warning or error lines in its last {self.bundle.log_tail_lines} lines.", ""]
                        continue
                    shown = hits[-self.bundle.log_lines:]
                    lines += [f"{which}: the last {len(shown)} of {len(hits)} warning and error lines in its last "
                              f"{self.bundle.log_tail_lines} lines:", "", "```text"]
                    lines += [self.clean(line, 400, table=False) for line in shown]
                    lines += ["```", ""]
        return lines or ["_No containers to read._"]

    def flux(self, t: Dict[str, str]) -> List[str]:
        ns = t.get("namespace")
        rows = []
        for kind, api in (("HelmRelease", "/apis/helm.toolkit.fluxcd.io/v2/helmreleases"),
                          ("Kustomization", "/apis/kustomize.toolkit.fluxcd.io/v1/kustomizations")):
            try:
                items = (self.kube.get(api) or {}).get("items") or []
            except Exception as e:  # noqa: BLE001 - e.g. Flux isn't installed
                rows.append((True, f"| {kind} | - | couldn't list them: {self.clean(e, 200)} | | |"))
                continue
            for o in items:
                meta, spec, status = o.get("metadata") or {}, o.get("spec") or {}, o.get("status") or {}
                named = t.get(kind.lower()) == meta.get("name")
                involved = named or (ns and (meta.get("namespace") == ns or spec.get("targetNamespace") == ns))
                ready = next((c for c in status.get("conditions") or [] if c.get("type") == "Ready"), {})
                if not involved and (ns or ready.get("status") == "True"):
                    continue
                state = "suspended" if spec.get("suspend") else (ready.get("status") or "Unknown")
                rows.append((state != "True", f"| {kind} | `{self.clean(meta.get('namespace'), 63)}/"
                                              f"{self.clean(meta.get('name'), 100)}` | {state}, "
                                              f"{self.clean(ready.get('reason'), 60) or '-'} | "
                                              f"{self.clean(ready.get('lastTransitionTime'), 30) or '-'} | "
                                              f"{self.clean(ready.get('message'), 300) or '-'} |"))
        what = f"in or targeting `{ns}`" if ns else "not Ready in the cluster"
        if not rows:
            return [f"No HelmReleases or Kustomizations {what}."]
        rows.sort(key=lambda r: not r[0])
        return [f"The HelmReleases and Kustomizations {what}, not Ready first.", "",
                "| Kind | Object | Ready | Last transition | Message |", "| --- | --- | --- | --- | --- |"] + \
            [r[1] for r in rows]

    def merges(self) -> List[str]:
        since = self.clock() - self.bundle.merges_hours * 3600
        lines = []
        repos = list(dict.fromkeys([r for r in self.repositories] + list(self.bundle.repositories)))
        for repo in repos:
            if self.late():
                lines.append(f"- stopped, over its {self.bundle.deadline_seconds} seconds")
                break
            try:
                pulls = self.client(repo).get(f"/repos/{repo}/pulls", {"state": "closed", "sort": "updated",
                                                                        "direction": "desc", "per_page": 50})
            except Exception as e:  # noqa: BLE001 - e.g. the App isn't installed on it
                lines.append(f"- {repo}: couldn't read its pull requests, {self.clean(e, 200)}")
                continue
            merged = [p for p in pulls or [] if p.get("merged_at") and parse_time(p["merged_at"]) >= since]
            merged.sort(key=lambda p: p["merged_at"], reverse=True)
            if not merged:
                lines.append(f"- {repo}: none")
                continue
            for p in merged[:self.bundle.max_merges]:
                lines.append(f"- {repo}#{p.get('number')}, {self.clean(p.get('title'), 150)}, merged "
                             f"{self.clean(p.get('merged_at'), 30)}")
            if len(merged) > self.bundle.max_merges:
                lines.append(f"- {repo}: {len(merged) - self.bundle.max_merges} more")
        return lines or ["No repositories configured."]

    # --- the bundle

    def build(self, repo: str, number: int, body: str) -> str:
        """The notice's text, without its marker, which the scheduler's comment adds."""
        labels = alert_labels(body)
        t = targets(labels)
        parts = [f"**Alert context bundle**, gathered by the orchestration server at {iso(self.clock())} before the "
                 f"Claude agent starts, issue #251. Start triage from it, and read more only where it isn't enough. "
                 f"Log lines and messages are redacted and cut, see each section's limits.", ""]
        found = ", ".join(f"{k} `{self.clean(v, 200)}`" for k, v in sorted(t.items())) or "nothing the bundle can use"
        parts += [f"From the alert's labels: {found}.", ""]
        other = t.get("cluster") and t["cluster"] != self.bundle.cluster
        sections: List[Tuple[str, Callable[[], List[str]]]] = []
        if self.kube is None:
            parts += ["_The server has no Kubernetes API, only the merges are gathered._", ""]
        elif not self.bundle.cluster:
            parts += ["_The alert's cluster can't be checked, contextBundle.cluster isn't set, so only the merges are "
                      "gathered._", ""]
        elif other:
            parts += [f"_The alert is for cluster `{self.clean(t['cluster'], 100)}`, this server runs in "
                      f"`{self.bundle.cluster}`, so only the merges are gathered._", ""]
        else:
            pods: List[Dict] = []

            def pod_section():
                nonlocal pods
                pods, lines = self.pods(t)
                return lines
            if not t.get("cluster"):
                parts += [f"_The alert has no cluster label, so it is taken to be this server's cluster, "
                          f"`{self.bundle.cluster}`._", ""]
            sections += [("Pods", pod_section), ("Events", lambda: self.events(t)),
                         ("Warning and error log lines", lambda: self.logs(t, pods)),
                         ("HelmReleases and Kustomizations", lambda: self.flux(t))]
        sections.append((f"Merges in the last {self.bundle.merges_hours} hours", self.merges))
        for title, section in sections:
            if self.late():
                parts += [f"### {title}", "", f"_Not gathered, the bundle took over its "
                                              f"{self.bundle.deadline_seconds} seconds._", ""]
                continue
            try:
                lines = section()
            except Exception as e:  # noqa: BLE001 - one section's failure leaves the others
                log.warning("%s#%s: the context bundle's %s section failed: %s", repo, number, title, e)
                lines = [f"_Couldn't gather it: {self.clean(e, 300)}_"]
            parts += [f"### {title}", "", self.cut(lines), ""]
        text = "\n".join(parts).rstrip() + "\n"
        if len(text) > MAX_BODY:
            text = text[:MAX_BODY - 100] + "\n\n_The bundle was cut to fit a comment._\n"
        return text


def restarts(p: Dict) -> int:
    return sum(int(c.get("restartCount") or 0) for c in (p.get("status") or {}).get("containerStatuses") or [])


def healthy(p: Dict) -> bool:
    status = p.get("status") or {}
    if status.get("phase") == "Succeeded":
        return True
    cs = status.get("containerStatuses") or []
    return status.get("phase") == "Running" and bool(cs) and all(c.get("ready") for c in cs) and restarts(p) == 0
