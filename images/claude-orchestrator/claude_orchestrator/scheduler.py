"""The scheduler, issue #204: starts the Claude agent's runs for the activities the events API stores, in priority
order, only when the cluster has room for them, and after CI/CD.

Each tick, every rules.tickSeconds and whenever an event arrives, it:

1. Reads its rules again when their file, the claude-orchestrator-scheduler ConfigMap, has changed, so a change made
   in the configuration repository's apps.yaml applies without a restart. Invalid rules are logged and the previous
   ones kept.
2. Follows the runs it started: a run it dispatched is found, by the id GitHub returns, else among the workflow's
   workflow_dispatch runs. When a run finishes, the events the agent has handled, up to its status comment's
   handled-through time, are dropped, and the activity is queued again for the rest, or idle. A run that failed
   leaves its event for one more try, then a notice asks a human to look.
3. Reads each new or changed activity's issue or pull request: its title, labels, and for a pull request the issues it
   closes, whose activity it joins. An issue the agent has answered before, or that has a pull request, is already
   being addressed.
4. Orders the queued activities: the highest effective priority first, the class's priority, by the first rule in
   rules.classes that matches, plus rules.addressedBoost for work already being addressed, then the longest waiting.
5. Works out what holds every new run back: CI/CD jobs on the cluster's runners queued longer than
   rules.ciQueuedSeconds, Pending pods in the CI/CD or agent runner namespaces, and a merge the orchestrator is making,
   or has made in the last rules.postMergeHoldMinutes, whose runs haven't all started. CI/CD always goes first.
6. Starts as many as fit: at most rules.maxRuns runs at once, each class's maxRuns, and only while the cluster's free
   memory, its nodes' allocatable less every pod's requests, less the runs it started that have no pod yet, is at least
   rules.agentMemory more than rules.reserveMemory, and, issue #260, while the Ready nodes' CPU use, from the
   metrics-server's metrics.k8s.io, over their allocatable CPU, is below rules.maxNodeCpu, and has been for
   rules.cpuCalmSeconds since it last wasn't, counting rules.agentCpu for each run it started that has no pod yet, or
   starts in the same tick, whose CPU the reading doesn't show yet. Runs already going keep going. It starts a run
   with a workflow_dispatch of the repository's agent workflow, claude.yaml, whose inputs name the event:
   claude-agent.yaml reads the event from the API and authorises it again.
7. As a last resort, when the first queued activity has waited rules.pause.afterMinutes for room, and an activity of
   a lower priority has been running for rules.pause.minRunMinutes, it posts a pause request on that one's issue or
   pull request. The agent sees it with new-comments, stops at a suitable point, saves its work, and finishes. The
   scheduler then queues it again with a resume event, so it carries on with its session later. It never cancels a
   run.
8. Posts one notice on an activity as soon as it is queued rather than started, after rules.notice.afterMinutes, 0 by
   default, issue #272: the events it is for, where it is in the queue and why, and what comes next. It edits it as
   that changes, at most every rules.notice.updateMinutes unless its events change, then when its run starts, and
   deletes it once the run's own status comment is there, so each event has one comment. Notices never mention anyone,
   nor the trigger phrase.

With the server's dryRun, or rules.enabled false, it starts nothing, and the events API answers 503, so the notify job
runs the agent directly, as before.
"""

import fnmatch
import json
import logging
import os
import re
import threading
import time
from typing import Callable, Dict, List, Optional, Tuple

from .activities import BUSY, DISPATCHED, IDLE, PAUSING, QUEUED, RUNNING, MAX_RUNS, Activities, iso, status_text
from .config import DAILY_REVIEW_LABEL, Config
from .context import KIND as CONTEXT_KIND, Builder
from .github import GitHub, GitHubError

log = logging.getLogger(__name__)

STATUS_MARKER = "<!-- claude-agent-status"
MARKER = "<!-- claude-orchestrator"
QUEUE_NOTICE = f"{MARKER}: queue -->"
PAUSE_NOTICE = f"{MARKER}: pause -->"
FAILED_NOTICE = f"{MARKER}: notice dispatch-failed -->"
FAILED = ("failure", "timed_out", "startup_failure", "cancelled", "action_required")
CLOSING_ISSUES = """query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) { closingIssuesReferences(first: 10) { nodes { number repository { nameWithOwner } } } }
  }
}"""

DEFAULT_RULES: Dict = {
    "enabled": True,
    "tickSeconds": 15,
    "maxRuns": 2,
    "agentMemory": "1536Mi",
    "reserveMemory": "2560Mi",
    "maxNodeCpu": "70%",
    "cpuCalmSeconds": 30,
    "agentCpu": "500m",
    "addressedBoost": 1000,
    "ciNamespaces": ["arc-*", "cd-*", "*-arc-*", "*-cd-*"],
    "agentNamespaces": ["claude-*", "*-claude-*"],
    "ciQueuedSeconds": 60,
    "ciExcludeWorkflows": ["claude.yaml", "claude-review.yaml"],
    "ciExcludeRunners": ["ubuntu-*", "windows-*", "macos-*", "claude-*", "*-claude-*"],
    "postMergeHoldMinutes": 10,
    "dispatchTimeoutMinutes": 10,
    "maxAttempts": 2,
    "notice": {"enabled": True, "afterMinutes": 0, "updateMinutes": 3},
    "pause": {"enabled": True, "afterMinutes": 30, "minRunMinutes": 20, "maxPerHour": 2},
    "classes": [
        {"name": "alert", "priority": 300, "match": {"labels": ["alert"]}, "maxRuns": 0},
        {"name": "pull-request", "priority": 200, "match": {"pullRequest": True}, "maxRuns": 0},
        {"name": "issue", "priority": 100, "match": {}, "maxRuns": 0},
    ],
}
RULE_KEYS = set(DEFAULT_RULES)
MATCH_KEYS = {"labels", "pullRequest", "authors", "titleRegex"}
QUANTITY = re.compile(r"^([0-9]+(?:\.[0-9]+)?)(Ki|Mi|Gi|Ti|K|M|G|T|k|m|u|n)?$")
PERCENT = re.compile(r"^([0-9]+(?:\.[0-9]+)?)%$")
NODE_METRICS = "/apis/metrics.k8s.io/v1beta1/nodes"
UNITS = {None: 1, "Ki": 1024, "Mi": 1024 ** 2, "Gi": 1024 ** 3, "Ti": 1024 ** 4, "k": 1000, "K": 1000,
         "M": 1000 ** 2, "G": 1000 ** 3, "T": 1000 ** 4, "m": 0.001, "u": 0.000001, "n": 0.000000001}


def quantity(value) -> float:
    """A Kubernetes quantity, e.g. 1536Mi or 2Gi or 500m, as a number, bytes for memory. ValueError when it isn't."""
    m = QUANTITY.match(str(value).strip())
    if not m:
        raise ValueError(f"{value!r} isn't a Kubernetes quantity, e.g. 1536Mi")
    return float(m.group(1)) * UNITS[m.group(2)]


def percent(value) -> Optional[float]:
    """rules.maxNodeCpu, e.g. 70%, as a number, or None for no CPU limit, "". ValueError when it isn't either."""
    if value == "":
        return None
    m = PERCENT.match(value) if isinstance(value, str) else None
    if not m or not 0 < float(m.group(1)) <= 100:
        raise ValueError(f"maxNodeCpu {value!r} must be a percentage above 0 and at most 100, e.g. \"70%\", or \"\" "
                         f"for no CPU limit")
    return float(m.group(1))


def mib(value: float) -> str:
    return f"{value / 1024 ** 2:.0f}Mi"


def parse_rules(data) -> Dict:
    """The rules, the defaults overlaid with data, checked. ValueError for anything it doesn't know or can't use, so a
    typo isn't silently ignored."""
    if not isinstance(data, dict):
        raise ValueError("the scheduler's rules must be a JSON object")
    unknown = set(data) - RULE_KEYS
    if unknown:
        raise ValueError(f"unknown scheduler keys {sorted(unknown)}, known: {sorted(RULE_KEYS)}")
    rules = json.loads(json.dumps(DEFAULT_RULES))
    for key, value in data.items():
        if value is None:
            continue
        if key in ("notice", "pause"):
            if not isinstance(value, dict) or set(value) - set(DEFAULT_RULES[key]):
                raise ValueError(f"{key} must be an object with {sorted(DEFAULT_RULES[key])}")
            rules[key].update(value)
        else:
            rules[key] = value
    if not isinstance(rules["enabled"], bool):
        raise ValueError("enabled must be true or false")
    for key in ("tickSeconds", "maxRuns", "addressedBoost", "ciQueuedSeconds", "postMergeHoldMinutes",
                "dispatchTimeoutMinutes", "maxAttempts", "cpuCalmSeconds"):
        if not isinstance(rules[key], int) or isinstance(rules[key], bool) or rules[key] < 0:
            raise ValueError(f"{key} must be a whole number, 0 or above")
    if rules["tickSeconds"] < 5:
        raise ValueError("tickSeconds must be 5 or above")
    if rules["maxAttempts"] < 1:
        raise ValueError("maxAttempts must be 1 or above")
    for key in ("agentMemory", "reserveMemory", "agentCpu"):
        quantity(rules[key])
    percent(rules["maxNodeCpu"])
    for key in ("ciNamespaces", "agentNamespaces", "ciExcludeWorkflows", "ciExcludeRunners"):
        if not isinstance(rules[key], list) or not all(isinstance(x, str) and x for x in rules[key]):
            raise ValueError(f"{key} must be a list of names or glob patterns")
    for key in ("notice", "pause"):
        for k, v in rules[key].items():
            if k == "enabled":
                if not isinstance(v, bool):
                    raise ValueError(f"{key}.enabled must be true or false")
            elif not isinstance(v, int) or isinstance(v, bool) or v < 0:
                raise ValueError(f"{key}.{k} must be a whole number, 0 or above")
    classes = rules["classes"]
    if not isinstance(classes, list) or not classes:
        raise ValueError("classes must be a list of {name, priority, match, maxRuns}, the last a catch-all")
    names = set()
    for c in classes:
        if not isinstance(c, dict) or set(c) - {"name", "priority", "match", "maxRuns"}:
            raise ValueError(f"class {c!r} must be {{name, priority, match, maxRuns}}")
        if not isinstance(c.get("name"), str) or not re.match(r"^[a-z0-9-]{1,40}$", c["name"]) or c["name"] in names:
            raise ValueError(f"class name {c.get('name')!r} must be unique, lower case letters, digits and -")
        names.add(c["name"])
        c.setdefault("match", {})
        c.setdefault("maxRuns", 0)
        if not isinstance(c.get("priority"), int) or isinstance(c.get("priority"), bool):
            raise ValueError(f"class {c['name']}'s priority must be a whole number")
        if not isinstance(c["maxRuns"], int) or isinstance(c["maxRuns"], bool) or c["maxRuns"] < 0:
            raise ValueError(f"class {c['name']}'s maxRuns must be a whole number, 0 for no limit of its own")
        match = c["match"]
        if not isinstance(match, dict) or set(match) - MATCH_KEYS:
            raise ValueError(f"class {c['name']}'s match may only have {sorted(MATCH_KEYS)}")
        for k in ("labels", "authors"):
            if k in match and (not isinstance(match[k], list) or not all(isinstance(x, str) for x in match[k])):
                raise ValueError(f"class {c['name']}'s match.{k} must be a list of names")
        if "pullRequest" in match and not isinstance(match["pullRequest"], bool):
            raise ValueError(f"class {c['name']}'s match.pullRequest must be true or false")
        if "titleRegex" in match:
            try:
                re.compile(match["titleRegex"])
            except (re.error, TypeError) as e:
                raise ValueError(f"class {c['name']}'s match.titleRegex isn't a regular expression: {e}") from None
    if classes[-1]["match"]:
        raise ValueError("the last class must match everything, match: {}, so every activity has a class")
    return rules


def with_daily_review(rules: Dict, config: Config) -> Dict:
    """With dailyReview enabled, issue #250, the rules with a daily-review class, matching the review issue's label,
    at dailyReview.priority, inserted before the last class, the catch-all, unless they have one of that name."""
    review = getattr(config, "daily_review", None)
    if not review or not review.enabled or any(c["name"] == DAILY_REVIEW_LABEL for c in rules["classes"]):
        return rules
    rules["classes"].insert(len(rules["classes"]) - 1, {"name": DAILY_REVIEW_LABEL, "priority": review.priority,
                                                        "match": {"labels": [review.label]}, "maxRuns": 1})
    return rules


def classify(rules: Dict, a: Dict) -> Dict:
    """The activity's class, the first in rules.classes that matches it."""
    labels = set(a.get("labels") or [])
    for c in rules["classes"]:
        m = c["match"]
        if "labels" in m and not labels & set(m["labels"]):
            continue
        if "pullRequest" in m and bool(a.get("pull")) != m["pullRequest"]:
            continue
        if "authors" in m and (a.get("author") or "") not in m["authors"]:
            continue
        if "titleRegex" in m and not re.search(m["titleRegex"], a.get("title") or ""):
            continue
        return c
    return rules["classes"][-1]


def priority(rules: Dict, a: Dict) -> Tuple[str, int]:
    c = classify(rules, a)
    # The daily review, issue #250, only runs when there is room, even on the issue it reused after a run on it
    boost = rules["addressedBoost"] if a.get("addressed") and c["name"] != DAILY_REVIEW_LABEL else 0
    return c["name"], c["priority"] + boost


def pod_requests(pod: Dict) -> Tuple[float, float]:
    """A pod's memory and CPU requests, as the scheduler counts them: its containers and sidecars, or its largest init
    container if that is more."""
    spec = pod.get("spec") or {}

    def req(c, key):
        value = ((c.get("resources") or {}).get("requests") or {}).get(key)
        try:
            return quantity(value) if value is not None else 0.0
        except ValueError:
            return 0.0

    mem = sum(req(c, "memory") for c in spec.get("containers") or [])
    cpu = sum(req(c, "cpu") for c in spec.get("containers") or [])
    init_mem = init_cpu = 0.0
    for c in spec.get("initContainers") or []:
        if c.get("restartPolicy") == "Always":  # a sidecar runs alongside
            mem += req(c, "memory")
            cpu += req(c, "cpu")
        else:
            init_mem = max(init_mem, req(c, "memory"))
            init_cpu = max(init_cpu, req(c, "cpu"))
    overhead = spec.get("overhead") or {}
    mem += quantity(overhead["memory"]) if overhead.get("memory") else 0.0
    return max(mem, init_mem), max(cpu, init_cpu)


def matches(name: str, patterns: List[str]) -> bool:
    return any(fnmatch.fnmatchcase(name, p) for p in patterns)


class Capacity:
    """The cluster's room for agent runs, from the Kubernetes API with the server's read-only RBAC on nodes and pods."""

    def __init__(self, kube):
        self.kube = kube

    def read(self, rules: Dict) -> Dict:
        try:
            nodes = (self.kube.get("/api/v1/nodes") or {}).get("items") or []
            pods = (self.kube.get("/api/v1/pods", {"fieldSelector": "status.phase!=Succeeded,status.phase!=Failed"})
                    or {}).get("items") or []
        except Exception as e:  # noqa: BLE001 - without it, only maxRuns limits the runs
            return {"known": False, "error": str(e), "pendingCi": [], "pendingAgents": [],
                    "summary": f"unknown, the Kubernetes API failed: {e}"}
        allocatable = 0.0
        cpu_allocatable: Dict[str, float] = {}
        ready = set()
        for n in nodes:
            spec, status = n.get("spec") or {}, n.get("status") or {}
            if spec.get("unschedulable"):
                continue
            if not any(c.get("type") == "Ready" and c.get("status") == "True" for c in status.get("conditions") or []):
                continue
            ready.add((n.get("metadata") or {}).get("name"))
            try:
                allocatable += quantity((status.get("allocatable") or {}).get("memory", "0"))
            except ValueError:
                pass
            try:
                cpu_allocatable[(n.get("metadata") or {}).get("name")] = \
                    quantity((status.get("allocatable") or {}).get("cpu", "0"))
            except ValueError:
                pass
        requested = 0.0
        pending_ci, pending_agents = [], []
        for p in pods:
            meta, spec, status = p.get("metadata") or {}, p.get("spec") or {}, p.get("status") or {}
            namespace = meta.get("namespace", "")
            if spec.get("nodeName"):
                if spec["nodeName"] in ready:
                    requested += pod_requests(p)[0]
            elif status.get("phase") == "Pending":
                name = f"{namespace}/{meta.get('name', '')}"
                if matches(namespace, rules["ciNamespaces"]):
                    pending_ci.append(name)
                elif matches(namespace, rules["agentNamespaces"]):
                    pending_agents.append(name)
        free = allocatable - requested
        cpu = self.read_cpu(ready, cpu_allocatable)
        limit = percent(rules["maxNodeCpu"])
        if cpu.get("cpuKnown"):
            cpu_text = f"CPU {cpu['cpuPercent']:.0f}% used, {cpu['cpuUsed']:.1f} of {cpu['cpuAllocatable']:g} cores"
            if cpu.get("cpuMissing"):
                cpu_text += f", no metrics yet for {', '.join(cpu['cpuMissing'])}"
            cpu_text += f", new runs wait at {limit:g}% or above" if limit is not None else ", no CPU limit"
        else:
            cpu_text = f"CPU unknown, {cpu.get('cpuError', 'no metrics')}, so no CPU limit"
        return dict({"known": True, "allocatable": allocatable, "requested": requested, "free": free,
                     "pendingCi": sorted(pending_ci), "pendingAgents": sorted(pending_agents),
                     "summary": f"{mib(free)} of {mib(allocatable)} memory free on {len(ready)} nodes, an agent run "
                                f"needs {rules['agentMemory']}, keeping {rules['reserveMemory']} for CI/CD; "
                                f"{cpu_text}"},
                    **cpu)

    def read_cpu(self, ready: set, allocatable: Dict[str, float]) -> Dict:
        """The Ready nodes' CPU use, in cores, and as a percentage of their allocatable CPU, issue #260, from the
        metrics-server, as kubectl top node shows it. Over the nodes that have metrics, so a node that has just joined
        doesn't open the gate for the others, listed in cpuMissing. cpuKnown false when no node has them, e.g. no
        metrics-server, so the scheduler doesn't hold runs back for CPU."""
        try:
            items = (self.kube.get(NODE_METRICS) or {}).get("items") or []
        except Exception as e:  # noqa: BLE001 - without it, CPU doesn't limit the runs
            return {"cpuKnown": False, "cpuError": f"the metrics API failed: {e}"}
        used = cores = 0.0
        seen = set()
        for m in items:
            name = (m.get("metadata") or {}).get("name")
            if name not in ready or name in seen or allocatable.get(name, 0) <= 0:
                continue
            try:
                used += quantity((m.get("usage") or {}).get("cpu", ""))
            except ValueError:
                continue
            cores += allocatable[name]
            seen.add(name)
        if not seen:
            return {"cpuKnown": False, "cpuError": "no CPU metrics for the Ready nodes"}
        return {"cpuKnown": True, "cpuUsed": used, "cpuAllocatable": cores, "cpuPercent": 100.0 * used / cores,
                "cpuMissing": sorted(n for n in ready - seen if n)}


class Scheduler:
    def __init__(self, config: Config, activities: Activities, client: Optional[Callable[[str], GitHub]],
                 kube=None, merges: Callable[[], List[Dict]] = lambda: [], managed=None,
                 clock: Callable[[], float] = time.time):
        self.config = config
        self.activities = activities
        self.client = client
        self.kube = kube
        # How long past contextBundle.deadlineSeconds it waits for the alert context bundle, issue #251
        self.context_grace = 5.0
        self.capacity_reader = Capacity(kube) if kube is not None else None
        self.merges = merges
        self.managed = managed
        self.clock = clock
        self.wake = threading.Event()
        self.rules = json.loads(json.dumps(DEFAULT_RULES))
        self._rules_mtime: Optional[float] = None
        self.actions: List[str] = []  # what it did, for the tests and the log
        self.capacity: Dict = {}
        self.holds: List[str] = []
        self.plan: List[Dict] = []
        self._branches: Dict[str, str] = {}
        self._pauses: List[float] = []
        self._cpu_busy_at: Optional[float] = None  # when the CPU was last at or above rules.maxNodeCpu, issue #260
        self._next_prune = 0.0
        self._lock = threading.Lock()
        self.load_rules()

    # --- the rules

    def load_rules(self) -> None:
        path = self.config.scheduler_file
        try:
            mtime = os.stat(path).st_mtime if path else None
        except OSError:
            mtime = None
        if mtime == self._rules_mtime:
            return
        self._rules_mtime = mtime
        if mtime is None:
            log.info("no scheduler rules file at %s, using the defaults", path)
            self.rules = with_daily_review(parse_rules({}), self.config)
            return
        try:
            with open(path, encoding="utf-8") as f:
                self.rules = with_daily_review(parse_rules(json.load(f) or {}), self.config)
            log.info("read the scheduler's rules from %s: enabled %s, maxRuns %s, classes %s", path,
                     self.rules["enabled"], self.rules["maxRuns"],
                     ", ".join(f"{c['name']} {c['priority']}" for c in self.rules["classes"]))
        except (OSError, ValueError) as e:
            log.error("the scheduler's rules in %s are invalid, keeping the previous ones: %s", path, e)

    def dispatching(self) -> bool:
        """Whether it starts runs: off with the server's dryRun, rules.enabled false, or no GitHub App."""
        return self.rules["enabled"] and self.client is not None and not self.config.dry_run

    # --- the loop

    def notify(self) -> None:
        self.wake.set()

    def run(self, stop: threading.Event) -> None:
        while not stop.is_set():
            try:
                self.tick()
            except Exception:  # noqa: BLE001 - keep scheduling
                log.exception("the scheduler's tick failed", extra={"event": "poll_exception"})
            self.wake.wait(self.rules["tickSeconds"])
            self.wake.clear()

    def tick(self) -> None:
        with self._lock:
            self.load_rules()
            if not self.dispatching():
                return
            now = self.clock()
            for key, a in self.activities.snapshot().items():
                try:
                    if a["state"] in BUSY:
                        self.track(key, a)
                    elif not a.get("enriched"):
                        self.enrich(key, a)
                except Exception:  # noqa: BLE001 - one activity's failure mustn't stop the others
                    log.exception("the scheduler couldn't update %s", key, extra={"event": "poll_exception"})
            snapshot = self.activities.snapshot()
            queued = [a for a in snapshot.values() if a["state"] == QUEUED]
            self.capacity = self.capacity_reader.read(self.rules) if self.capacity_reader else \
                {"known": False, "pendingCi": [], "pendingAgents": [], "summary": "not read, no Kubernetes API"}
            self.holds = self.read_holds() if queued else []
            self.note_cpu(now)
            self.plan = self.make_plan(snapshot, now)
            for p in self.plan:
                if p["start"]:
                    self.dispatch(p["key"])
            self.post_notices(now)
            self.maybe_pause(snapshot, now)
            if now >= self._next_prune:
                self.activities.prune()
                self._next_prune = now + 86400

    # --- following its runs

    def gh(self, repo: str) -> GitHub:
        return self.client(repo)

    def track(self, key: str, a: Dict) -> None:
        run = a["runs"][-1] if a["runs"] else None
        if run is None:
            self.activities.update(key, lambda x: x.update(state=QUEUED if x["events"] else IDLE))
            return
        repo = a["repo"]
        gh = self.gh(repo)
        now = self.clock()
        if not run.get("id"):
            found = self.find_run(gh, repo, run)
            if not found:
                if now - run["dispatchedAt"] > self.rules["dispatchTimeoutMinutes"] * 60:
                    log.warning("%s: the run dispatched at %s never appeared, queuing it again", key,
                                iso(run["dispatchedAt"]))

                    def lost(x):
                        x["runs"][-1].update(status="lost", conclusion="lost", finishedAt=now)
                        x["state"] = QUEUED if x["events"] else IDLE
                    self.activities.update(key, lost)
                return
            self.activities.update(key, lambda x: x["runs"][-1].update(id=found["id"], url=found["html_url"]))
            run = dict(run, id=found["id"], url=found["html_url"])
        try:
            r = gh.get(f"/repos/{repo}/actions/runs/{run['id']}")
        except GitHubError as e:
            log.warning("%s: couldn't read run %s: %s", key, run["id"], e)
            return
        if r.get("status") != "completed":
            if r.get("status") == "in_progress" and a["state"] == DISPATCHED:
                self.activities.update(key, lambda x: (x.update(state=RUNNING),
                                                       x["runs"][-1].update(status="in_progress", startedAt=now)))
            return
        self.finish(key, a, run, r.get("conclusion") or "")

    def find_run(self, gh: GitHub, repo: str, run: Dict) -> Optional[Dict]:
        """A run dispatched without its id: the earliest workflow_dispatch run of the agent workflow created since,
        that no activity has claimed."""
        claimed = {r.get("id") for x in self.activities.snapshot().values() for r in x["runs"] if r.get("id")}
        try:
            runs = gh.get(f"/repos/{repo}/actions/workflows/{self.config.agent_workflow}/runs",
                          {"event": "workflow_dispatch", "per_page": 20}).get("workflow_runs", [])
        except GitHubError as e:
            log.warning("%s: couldn't list the agent workflow's runs: %s", repo, e)
            return None
        from .orchestrator import parse_time
        candidates = [r for r in runs if r["id"] not in claimed
                      and parse_time(r.get("created_at")) >= run["dispatchedAt"] - 10]
        return min(candidates, key=lambda r: parse_time(r.get("created_at")), default=None)

    def handled_through(self, gh: GitHub, repo: str, number: int) -> str:
        """The latest handled-through time in the agent's status comments on the issue or pull request."""
        handled = ""
        for c in gh.paginate(f"/repos/{repo}/issues/{number}/comments"):
            body = c.get("body") or ""
            if c["user"]["login"] != self.config.agent_bot or not body.startswith(STATUS_MARKER):
                continue
            m = re.search(r"handled-through=([0-9TZ:-]+)", body.split("\n", 1)[0])
            if m and m.group(1) > handled:
                handled = m.group(1)
        return handled

    def finish(self, key: str, a: Dict, run: Dict, conclusion: str) -> None:
        """The run has finished: drops the events the agent handled, and queues the activity again for the rest."""
        repo, now = a["repo"], self.clock()
        gh = self.gh(repo)
        handled: Dict[int, str] = {}
        for n in sorted({e["number"] for e in a["events"]} | {run.get("number") or a["number"]}):
            try:
                handled[n] = self.handled_through(gh, repo, n)
            except GitHubError as e:
                log.warning("%s: couldn't read #%s's status comments: %s", key, n, e)
                handled[n] = ""
        failed_event = None

        def done(x):
            nonlocal failed_event
            x["runs"][-1].update(status="completed", conclusion=conclusion, finishedAt=now)
            keep = []
            for e in x["events"]:
                when = e.get("time") or iso(e.get("receivedAt"))
                if handled.get(e["number"]) and when and when <= handled[e["number"]]:
                    continue  # the agent handled it, in this run or an earlier one
                if e["id"] == run.get("event") and conclusion in FAILED:
                    if e.get("attempts", 0) >= self.rules["maxAttempts"]:
                        failed_event = e
                        continue
                keep.append(e)
            if conclusion == "success" and run.get("event"):
                # The run it was started for finished: the agent read the conversation, so the event is handled even
                # when the agent's status comment didn't record it, e.g. a resume
                keep = [e for e in keep if e["id"] != run["event"]]
            if x.get("pause"):
                # Paused at the scheduler's request: queued again, to carry on with its session when there is room
                keep.append({"id": f"resume:{run.get('id') or int(now)}", "event": "resume", "action": "",
                             "sender": self.config.orchestrator_bot, "objectId": 0, "url": "", "number":
                             run.get("number") or x["number"], "time": iso(now), "receivedAt": now})
                x["pause"] = None
            x["events"] = keep
            if keep:
                x["state"] = QUEUED
                x["queuedSince"] = min(e.get("receivedAt", now) for e in keep)
            else:
                x["state"] = IDLE
                x["queuedSince"] = None
        self.activities.update(key, done)
        log.info("%s: run %s finished, %s", key, run.get("id"), conclusion)
        self.actions.append(f"finished {key} run {run.get('id')} {conclusion}")
        if failed_event:
            self.comment(gh, repo, failed_event["number"], "notice dispatch-failed",
                         f"The orchestration server started the Claude agent for [this]({failed_event.get('url') or ''}) "
                         f"{failed_event.get('attempts', 0)} times, and its runs didn't finish, the last "
                         f"{run.get('url') or run.get('id')}, {conclusion}. It won't start it again for this. A human "
                         f"should read the run's log, and mention the agent again once the cause is fixed.")

    # --- reading the issues and pull requests

    def enrich(self, key: str, a: Dict) -> None:
        repo, number = a["repo"], a["number"]
        gh = self.gh(repo)
        issue = gh.get(f"/repos/{repo}/issues/{number}")
        labels = sorted({(lb.get("name") if isinstance(lb, dict) else lb) for lb in issue.get("labels") or []})
        pull = issue.get("pull_request") is not None
        body = issue.get("body") or ""
        m = re.search(r"<!-- claude-origin: ([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[0-9]+) -->", body)
        addressed = a.get("addressed", False)
        if not addressed:
            # The agent has worked on it before: one of its status comments is there
            try:
                addressed = any((c.get("user") or {}).get("login") == self.config.agent_bot
                                and (c.get("body") or "").startswith(STATUS_MARKER)
                                for c in gh.paginate(f"/repos/{repo}/issues/{number}/comments"))
            except GitHubError as e:
                log.warning("%s: couldn't read #%s's comments: %s", key, number, e)
        closes: List[int] = []
        if pull:
            owner, name = repo.split("/", 1)
            try:
                data = gh.graphql(CLOSING_ISSUES, {"owner": owner, "name": name, "number": number})
                nodes = ((((data or {}).get("repository") or {}).get("pullRequest") or {})
                         .get("closingIssuesReferences") or {}).get("nodes") or []
                closes = [n["number"] for n in nodes
                          if ((n.get("repository") or {}).get("nameWithOwner") or repo).lower() == repo.lower()]
            except (GitHubError, RuntimeError, KeyError, TypeError) as e:
                log.warning("%s: couldn't read the issues #%s closes: %s", key, number, e)

        def enriched(x):
            x.update(title=issue.get("title") or "", labels=labels, pull=pull or bool(x.get("pull")),
                     author=(issue.get("user") or {}).get("login", ""), origin=m.group(1) if m else "",
                     addressed=x.get("addressed") or addressed, enriched=True)
        self.activities.update(key, enriched)
        if closes:
            joined = self.activities.join(repo, closes[0], number)
            if joined:
                self.actions.append(f"join {repo}#{number} to {joined}")
                if joined != key:
                    # The issue's activity is read again, e.g. for its labels
                    self.activities.update(joined, lambda x: x.update(enriched=bool(x.get("title"))))

    # --- what holds every new run back

    def managed_repos(self) -> List[str]:
        repos = []
        for r in self.config.repositories:
            if self.managed is None or self.managed.prefix(r.repo) == self.config.runner_prefix:
                repos.append(r.repo)
        return repos

    def read_holds(self) -> List[str]:
        from .orchestrator import parse_time
        now = self.clock()
        holds = []
        if self.capacity.get("pendingCi"):
            pods = self.capacity["pendingCi"]
            holds.append(f"CI/CD runner pods are waiting to be scheduled: {', '.join(pods[:3])}"
                         f"{' and more' if len(pods) > 3 else ''}")
        if self.capacity.get("pendingAgents"):
            holds.append(f"agent runner pods are already waiting to be scheduled: "
                         f"{', '.join(self.capacity['pendingAgents'][:3])}")
        for m in self.merges():
            phase = m.get("phase")
            what = f"{m.get('repo')}#{m.get('number')}"
            if phase == "merge":
                holds.append(f"the orchestrator is merging {what}, its CI/CD runs go first")
            elif phase == "watch" and not m.get("settled") and \
                    now - (m.get("merged_at") or 0) < self.rules["postMergeHoldMinutes"] * 60:
                holds.append(f"{what} was merged at {iso(m.get('merged_at'))}, its CI/CD runs on the default branch "
                             f"go first, for up to {self.rules['postMergeHoldMinutes']} minutes")
        wait = self.rules["ciQueuedSeconds"]
        for repo in self.managed_repos():
            gh = self.gh(repo)
            for status in ("queued", "in_progress"):
                try:
                    runs = gh.get(f"/repos/{repo}/actions/runs", {"status": status, "per_page": 30}) \
                        .get("workflow_runs", [])
                except GitHubError as e:
                    log.warning("%s: couldn't list its %s runs: %s", repo, status, e)
                    continue
                for r in runs:
                    if os.path.basename(r.get("path") or "").split("@")[0] in self.rules["ciExcludeWorkflows"]:
                        continue
                    try:
                        jobs = gh.get(f"/repos/{repo}/actions/runs/{r['id']}/jobs",
                                      {"filter": "latest", "per_page": 50}).get("jobs", [])
                    except GitHubError as e:
                        log.warning("%s: couldn't list run %s's jobs: %s", repo, r["id"], e)
                        continue
                    for j in jobs:
                        if j.get("status") not in ("queued", "waiting"):
                            continue
                        if all(matches(lb, self.rules["ciExcludeRunners"]) for lb in j.get("labels") or ["?"]):
                            continue
                        if now - parse_time(j.get("created_at")) < wait:
                            continue
                        holds.append(f"{repo}'s {r.get('name')} job {j.get('name')} has been waiting for a runner "
                                     f"since {j.get('created_at')}, {r.get('html_url')}")
                        break
        return holds

    # --- the nodes' CPU, issue #260

    def note_cpu(self, now: float) -> None:
        """Records when the CPU was last at or above rules.maxNodeCpu, from this tick's capacity reading."""
        limit = percent(self.rules["maxNodeCpu"])
        if limit is not None and self.capacity.get("cpuKnown") and self.capacity["cpuPercent"] >= limit:
            self._cpu_busy_at = now

    def cpu_busy(self, now: float) -> str:
        """Why the nodes' CPU holds new runs back, or "": at or above rules.maxNodeCpu now, or below it for less than
        rules.cpuCalmSeconds, so a moment's dip doesn't start a run into a burst. Unknown CPU, e.g. no metrics-server,
        holds nothing back."""
        limit = percent(self.rules["maxNodeCpu"])
        if limit is None or not self.capacity.get("cpuKnown"):
            return ""
        used = self.capacity["cpuPercent"]
        if used >= limit:
            return f"node CPU busy: {used:.0f}% used, new runs wait below {limit:g}%"
        calm = self.rules["cpuCalmSeconds"]
        if self._cpu_busy_at is not None and now - self._cpu_busy_at < calm:
            return (f"node CPU busy: {used:.0f}% used, below {limit:g}% since less than {calm}s, new runs wait until "
                    f"it has stayed below for {calm}s")
        return ""

    # --- the order

    def make_plan(self, snapshot: Dict[str, Dict], now: float) -> List[Dict]:
        rules = self.rules
        busy = [a for a in snapshot.values() if a["state"] in BUSY]
        per_class: Dict[str, int] = {}
        for a in busy:
            name = classify(rules, a)["name"]
            per_class[name] = per_class.get(name, 0) + 1
        slots = rules["maxRuns"] - len(busy) if rules["maxRuns"] else None
        agent = quantity(rules["agentMemory"])
        free = None
        if self.capacity.get("known"):
            # The runs it started that have no pod yet will take their memory
            starting = sum(1 for a in busy if a["state"] == DISPATCHED)
            free = self.capacity["free"] - quantity(rules["reserveMemory"]) - starting * agent
        cpu_why = self.cpu_busy(now)
        limit = percent(rules["maxNodeCpu"])
        agent_cpu = quantity(rules["agentCpu"])
        cpu_used = None
        if limit is not None and self.capacity.get("cpuKnown"):
            # The runs it started that have no pod yet, and those it starts now, will use CPU the reading doesn't show
            starting = sum(1 for a in busy if a["state"] == DISPATCHED)
            cpu_used = self.capacity["cpuUsed"] + starting * agent_cpu
        queued = [a for a in snapshot.values() if a["state"] == QUEUED and a["events"] and a.get("enriched")]
        entries = []
        for a in queued:
            name, prio = priority(rules, a)
            entries.append({"key": a["key"], "class": name, "priority": prio,
                            "since": a.get("queuedSince") or a["created"]})
        entries.sort(key=lambda e: (-e["priority"], e["since"], e["key"]))
        limits = {c["name"]: c["maxRuns"] for c in rules["classes"]}
        for position, e in enumerate(entries, 1):
            e["position"] = position
            e["start"] = False
            if self.holds:
                e["why"] = f"held: {self.holds[0]}"
            elif slots is not None and slots <= 0:
                e["why"] = f"{len(busy)} agent runs going, the most at once, maxRuns, is {rules['maxRuns']}"
            elif limits.get(e["class"]) and per_class.get(e["class"], 0) >= limits[e["class"]]:
                e["why"] = f"the {e['class']} class has its most runs at once, {limits[e['class']]}, going"
            elif free is not None and free < agent:
                e["why"] = (f"not enough memory: {mib(max(free, 0))} free after keeping {rules['reserveMemory']} for "
                            f"CI/CD, an agent run needs {rules['agentMemory']}")
            elif cpu_why:
                e["why"] = cpu_why
            elif cpu_used is not None and 100.0 * cpu_used / self.capacity["cpuAllocatable"] >= limit:
                e["why"] = (f"node CPU busy: {self.capacity['cpuPercent']:.0f}% used, "
                            f"{100.0 * cpu_used / self.capacity['cpuAllocatable']:.0f}% counting "
                            f"{rules['agentCpu']} for each run starting, new runs wait below {limit:g}%")
            else:
                e["start"], e["why"] = True, ""
                if cpu_used is not None:
                    cpu_used += agent_cpu
                if slots is not None:
                    slots -= 1
                if free is not None:
                    free -= agent
                per_class[e["class"]] = per_class.get(e["class"], 0) + 1
                busy.append(snapshot[e["key"]])
        return entries

    # --- starting a run

    def default_branch(self, gh: GitHub, repo: str) -> str:
        if repo.lower() not in self._branches:
            self._branches[repo.lower()] = gh.get(f"/repos/{repo}").get("default_branch") or "main"
        return self._branches[repo.lower()]

    def dispatch(self, key: str) -> None:
        a = self.activities.snapshot().get(key)
        if not a or a["state"] != QUEUED or not a["events"]:
            return
        event = a["events"][0]
        repo, now = a["repo"], self.clock()
        gh = self.gh(repo)
        self.post_context(key, a, gh)
        inputs = {"event": event["event"], "action": event.get("action") or "", "number": str(event["number"]),
                  "object-id": str(event.get("objectId") or 0), "sender": event.get("sender") or "",
                  "activity": key}
        try:
            branch = self.default_branch(gh, repo)
            answer = gh.send("POST", f"/repos/{repo}/actions/workflows/{self.config.agent_workflow}/dispatches",
                             {"ref": branch, "inputs": inputs, "return_run_details": True}) or {}
        except GitHubError as e:
            log.error("%s: couldn't start the agent for %s: %s", key, event["id"], e)
            self.actions.append(f"dispatch failed {key}")
            return
        run_id = answer.get("workflow_run_id") or answer.get("id")
        url = answer.get("html_url") or answer.get("run_url") or ""

        def started(x):
            for e in x["events"]:
                if e["id"] == event["id"]:
                    e["attempts"] = e.get("attempts", 0) + 1
            x["runs"] = (x["runs"] + [{"id": run_id, "url": url, "dispatchedAt": now, "event": event["id"],
                                       "number": event["number"], "status": "requested"}])[-MAX_RUNS:]
            x["state"] = DISPATCHED
            x["addressed"] = True
        self.activities.update(key, started)
        log.info("started the agent for %s, %s on #%s by %s, run %s", key, event["event"], event["number"],
                 event.get("sender"), run_id or "to be found")
        self.actions.append(f"dispatch {key} {event['id']}")

    # --- the alert context bundle, issue #251

    def post_context(self, key: str, a: Dict, gh: GitHub) -> None:
        """Before a run on an alert issue, posts the context bundle the agent starts its triage from: before the
        first run, and again when the last is contextBundle.refreshMinutes old. Never holds the run back: a failure is
        logged, and the agent gathers the context itself."""
        bundle = self.config.context_bundle
        if not bundle.enabled or a.get("pull") or self.config.alert_label not in (a.get("labels") or []):
            return
        last = a.get("context") or {}
        now = self.clock()
        if last.get("at") and (not bundle.refresh_minutes or now - last["at"] < bundle.refresh_minutes * 60):
            return
        repo, number = a["repo"], a["number"]
        try:
            issue = gh.get(f"/repos/{repo}/issues/{number}")
            builder = Builder(bundle, self.kube, self.gh, self.managed_repos(), self.safe, self.clock)
            # On a thread of its own, so one call the Builder's own deadline can't interrupt, e.g. a hung request, holds
            # the scheduler back no longer than deadlineSeconds and a few seconds more: it is then dropped
            result: Dict = {}

            def build():
                try:
                    result["text"] = builder.build(repo, number, issue.get("body") or "")
                except Exception as e:  # noqa: BLE001 - reported below
                    result["error"] = e
            worker = threading.Thread(target=build, name=f"context-{number}", daemon=True)
            worker.start()
            worker.join(bundle.deadline_seconds + self.context_grace)
            if "error" in result:
                raise result["error"]
            if "text" not in result:
                log.warning("%s: the alert context bundle took over %ss, starting the run without it", key,
                            bundle.deadline_seconds + self.context_grace)
                return
            text = result["text"]
            posted = self.comment(gh, repo, number, CONTEXT_KIND, text) or {}
        except Exception as e:  # noqa: BLE001 - the run starts without it
            log.warning("%s: couldn't post the alert context bundle: %s", key, e)
            return
        self.activities.update(key, lambda x: x.update(context={"at": now, "id": posted.get("id")}))
        log.info("%s: posted the alert context bundle, %s characters", key, len(text))

    # --- comments

    def safe(self, text: str) -> str:
        phrase = self.config.trigger_phrase
        return text.replace(phrase, phrase[0] + "​" + phrase[1:])

    def comment(self, gh: GitHub, repo: str, number: int, kind: str, text: str, edit: Optional[int] = None):
        body = f"{MARKER}: {kind} -->\n{self.safe(text)}"
        self.actions.append(f"{'edit' if edit else 'comment'} {repo}#{number} {kind}")
        if edit:
            return gh.send("PATCH", f"/repos/{repo}/issues/comments/{edit}", {"body": body})
        return gh.send("POST", f"/repos/{repo}/issues/{number}/comments", {"body": body})

    def describe(self, e: Dict) -> str:
        """An event, as Markdown, without mentioning its sender, so the notice doesn't notify them again."""
        name, action, sender = e.get("event"), e.get("action") or "", e.get("sender") or "unknown"
        what = {"issue_comment": "a comment", "pull_request_review": "a review",
                "pull_request_review_comment": "a review comment", "resume": "resuming the work it asked a run to pause",
                }.get(name) or ("the issue, opened" if action == "opened" else
                                "a label, added" if action == "labeled" else f"a `{name}` event")
        link = f"[{what}]({e['url']})" if e.get("url") else what
        when = e.get("time") or iso(e.get("receivedAt"))
        return link if name == "resume" else f"{link} by `{sender}` at {when}"

    def queue_text(self, a: Dict, p: Dict) -> str:
        events = a["events"]
        shown = [self.describe(e) for e in events[-5:]]
        more = f", and {len(events) - 5} earlier" if len(events) > 5 else ""
        return (f"⏳ **Queued for the Claude agent:** the orchestration server has seen {', '.join(shown)}{more}, and "
                f"queued the agent for it since {iso(a.get('queuedSince'))}.\n\n"
                f"**Why it waits:** number {p['position']} of {len(self.plan)} waiting, in the {p['class']} class, as "
                f"{p['why']}.\n\n"
                f"**What comes next:** the agent starts on it when it is next and there is room, nothing needs doing. "
                f"This comment is edited as its place changes, and the run's status comment replaces it when the run "
                f"starts. The queue: `agent-activities`, or the status API, see the orchestrator's README.")

    def post_notices(self, now: float) -> None:
        """Issue #272: one comment as soon as an event is queued rather than started, edited as its place in the queue
        changes, at most every notice.updateMinutes unless its events change, then when its run starts, and deleted
        once that run's own status comment is there, so each event has one comment."""
        notice = self.rules["notice"]
        if not notice["enabled"]:
            return
        planned = {p["key"]: p for p in self.plan}
        for key, a in self.activities.snapshot().items():
            current = a.get("notice")
            try:
                if current and a["state"] not in BUSY and (current.get("started") or a["state"] == IDLE):
                    # The run it announced has finished: its status comment may have come after the last tick looked,
                    # then the notice goes. Without one, e.g. a run that found an earlier run had handled it, its
                    # notice stays as it is. Either way the next events get a notice of their own, below the comments
                    # since
                    if current.get("started") and a["runs"]:
                        self.retire_notice(key, a, a["runs"][-1], current)
                    self.activities.update(key, lambda x: x.update(notice=None))
                    current = None
                if a["state"] == QUEUED and key in planned and not planned[key]["start"]:
                    if now - (a.get("queuedSince") or now) < notice["afterMinutes"] * 60:
                        continue
                    self.queue_notice(key, a, planned[key], current, now)
                elif a["state"] in BUSY and current and a["runs"]:
                    self.started_notice(key, a, current, now)
            except GitHubError as e:
                log.warning("%s: couldn't update its queue notice: %s", key, e)

    def queue_notice(self, key: str, a: Dict, p: Dict, current: Optional[Dict], now: float) -> None:
        text = self.queue_text(a, p)
        number = a["events"][0]["number"] if a["events"] else a["number"]
        events = [e["id"] for e in a["events"]]
        if current and current.get("id") and current.get("number") == number:
            if current.get("text") == text:
                return
            # Only its place or why changed: at most every updateMinutes, not on every tick
            if current.get("events") == events and \
                    now - current.get("at", 0) < self.rules["notice"]["updateMinutes"] * 60:
                return
            self.comment(self.gh(a["repo"]), a["repo"], number, "queue", text, edit=current["id"])
            new = dict(current, text=text, events=events, at=now)
        else:
            posted = self.comment(self.gh(a["repo"]), a["repo"], number, "queue", text) or {}
            new = {"id": posted.get("id"), "number": number, "text": text, "events": events, "at": now}
        self.activities.update(key, lambda x: x.update(notice=new))

    def started_notice(self, key: str, a: Dict, current: Dict, now: float) -> None:
        run = a["runs"][-1]
        repo, gh = a["repo"], self.gh(a["repo"])
        if not current.get("id"):
            return
        if not current.get("started"):
            text = (f"▶️ **The orchestration server started the Claude agent for this** at {iso(run['dispatchedAt'])}"
                    f"{': ' + run['url'] if run.get('url') else ''}. The run's status comment replaces this one once "
                    f"the run posts it.")
            self.comment(gh, repo, current["number"], "queue", text, edit=current["id"])
            self.activities.update(key, lambda x: x.update(notice=dict(current, text=text, started=True, at=now)))
            return
        if now - current.get("checked", 0) >= 60:
            self.retire_notice(key, a, run, current)
            self.activities.update(key, lambda x: x["notice"] and x["notice"].update(checked=now))

    def retire_notice(self, key: str, a: Dict, run: Dict, current: Dict) -> bool:
        """Deletes the notice once the run's own status comment is there, by the agent's login: each event then has one
        comment. Reads only the comments since the run was started, so a long thread costs one request."""
        if not run.get("id") or not current.get("id"):
            return False
        repo, gh = a["repo"], self.gh(a["repo"])
        marker = re.compile(rf"{re.escape(STATUS_MARKER)} run={run['id']}\b")
        since = iso(run["dispatchedAt"] - 60)
        if not any((c.get("user") or {}).get("login") == self.config.agent_bot and marker.match(c.get("body") or "")
                   for c in gh.paginate(f"/repos/{repo}/issues/{current['number']}/comments", {"since": since})):
            return False
        try:
            gh.send("DELETE", f"/repos/{repo}/issues/comments/{current['id']}")
        except GitHubError as e:
            if e.status != 404:
                raise
        self.actions.append(f"delete {repo}#{current['number']} queue")
        self.activities.update(key, lambda x: x.update(notice=None))
        return True

    # --- the last resort: asking a run to pause

    def maybe_pause(self, snapshot: Dict[str, Dict], now: float) -> None:
        pause = self.rules["pause"]
        if not pause["enabled"] or not self.plan:
            return
        first = self.plan[0]
        if first["start"] or self.holds:
            return  # it starts, or CI/CD goes first: pausing an agent for that is holding, not pausing
        if now - first["since"] < pause["afterMinutes"] * 60:
            return
        if any(a["state"] == PAUSING for a in snapshot.values()):
            return  # one at a time
        self._pauses = [t for t in self._pauses if now - t < 3600]
        if len(self._pauses) >= pause["maxPerHour"]:
            return
        running = []
        for a in snapshot.values():
            if a["state"] != RUNNING or not a["runs"]:
                continue
            started = a["runs"][-1].get("startedAt") or a["runs"][-1]["dispatchedAt"]
            if now - started < pause["minRunMinutes"] * 60:
                continue
            name, prio = priority(self.rules, a)
            if prio < first["priority"]:
                running.append((prio, -started, a))
        if not running:
            return
        _, _, victim = min(running, key=lambda t: (t[0], t[1]))
        run = victim["runs"][-1]
        number = run.get("number") or victim["number"]
        waiting = snapshot[first["key"]]
        gh = self.gh(victim["repo"])
        try:
            self.comment(gh, victim["repo"], number, "pause",
                         f"The orchestration server asks the Claude agent working here, run {run.get('url') or run.get('id')}, "
                         f"to pause at its next suitable point: {waiting['key']}, "
                         f"\"{waiting.get('title', '')}\", in the {first['class']} class, has waited since "
                         f"{iso(first['since'])} for room, and this work has a lower priority. Agent: finish the step "
                         f"you are on, push your work in progress to your branch, say on this issue or pull request what "
                         f"is done and what is left, and finish the run. Don't start anything new. The orchestration "
                         f"server starts you again on this, with your session, when there is room. Humans: nothing "
                         f"needs doing, this is a request, the run isn't cancelled.")
        except GitHubError as e:
            log.warning("%s: couldn't post the pause request: %s", victim["key"], e)
            return
        self._pauses.append(now)
        self.activities.update(victim["key"], lambda x: x.update(state=PAUSING,
                                                                  pause={"requestedAt": now, "for": first["key"]}))
        log.info("asked %s's run to pause, for %s", victim["key"], first["key"])

    # --- the status API

    def status(self) -> Dict:
        snapshot = self.activities.snapshot()
        planned = {p["key"]: p for p in self.plan}
        now = self.clock()
        view = []
        for key, a in snapshot.items():
            if a["state"] == IDLE and now - a.get("updated", 0) > 86400:
                continue
            name, prio = priority(self.rules, a)
            p = planned.get(key, {})
            run = a["runs"][-1] if a["runs"] and a["state"] in BUSY else None
            view.append({
                "key": key, "repo": a["repo"], "number": a["number"], "members": a["members"],
                "title": a.get("title", ""), "labels": a.get("labels", []), "class": name, "priority": prio,
                "addressed": a.get("addressed", False), "state": a["state"], "position": p.get("position"),
                "why": p.get("why", ""), "since": iso(a.get("queuedSince") if a["state"] == QUEUED else a.get("updated")),
                "events": [{"id": e["id"], "event": e["event"], "number": e["number"], "sender": e.get("sender"),
                            "url": e.get("url", "")} for e in a["events"]],
                "run": {k: run.get(k) for k in ("id", "url", "status", "number", "dispatchedAt", "startedAt")}
                if run else None,
                "pause": a.get("pause"), "origin": a.get("origin", ""),
            })
        order = {RUNNING: 0, PAUSING: 1, DISPATCHED: 2, QUEUED: 3, IDLE: 4}
        view.sort(key=lambda v: (order.get(v["state"], 9), v["position"] or 0, -v["priority"], v["key"]))
        return {"generated": iso(now), "dispatching": self.dispatching(),
                "capacity": {k: v for k, v in self.capacity.items() if k != "error"},
                "holds": self.holds, "rules": {"maxRuns": self.rules["maxRuns"],
                                               "agentMemory": self.rules["agentMemory"],
                                               "reserveMemory": self.rules["reserveMemory"],
                                               "maxNodeCpu": self.rules["maxNodeCpu"],
                                               "cpuCalmSeconds": self.rules["cpuCalmSeconds"],
                                               "agentCpu": self.rules["agentCpu"],
                                               "classes": [{"name": c["name"], "priority": c["priority"],
                                                            "maxRuns": c["maxRuns"]} for c in self.rules["classes"]],
                                               "addressedBoost": self.rules["addressedBoost"]},
                "activities": view}

    def status_text(self) -> str:
        return status_text(self.status())
