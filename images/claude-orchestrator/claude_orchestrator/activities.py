"""The activities the orchestrator manages for the Claude agent, issue #204: the events API, the store and the status API.

  POST /v1/events/<owner>/<repo>/<number>      an event claude-agent.yaml's notify job has authorised, 202 once stored
  GET  /v1/activities[?format=text]            every activity the scheduler knows, for humans and agents
  GET  /v1/activities/<owner>/<repo>/<number>  the activity an issue or pull request belongs to

The notify job runs on the repository's general runners, after authorise, and sends a projected ServiceAccount token
for the events audience, which a TokenReview checks: the token's namespace and ServiceAccount must be the repository's
eventsNamespace and eventsServiceAccount in config.repositories. The request carries a reference to the event, its
name, action, sender, the comment, review or issue's ID and URL, its time, and the run's ID, never a comment's body.
The agent run the scheduler later starts reads the event from the GitHub API and authorises it again. The event's ID
is the key, so a rerun of the notify job doesn't add it twice. A repository whose RUNNER_PREFIX is another cluster's
gets 403, and the notify job runs the agent directly.

An activity is the work on one issue, with the pull requests that close it, or one pull request that closes none. Its
key is the issue's, owner/repo#number. An event on a pull request that closes an issue joins the issue's activity, so
the scheduler treats them as one piece of work: one agent run at a time, and the priority of work already being
addressed. The activities are kept in activities.json on the volume, written to a temporary file and renamed, so a
restart carries on.

The status API needs no token. The NetworkPolicy lets only the runners' namespaces in, and a human reads it with
kubectl port-forward. It shows the repositories, numbers, titles, states and run links, never a comment's body.
"""

import copy
import json
import logging
import os
import re
import tempfile
import threading
import time
from datetime import datetime, timezone
from typing import Callable, Dict, List, Optional, Tuple

from .config import Config
from .github import GitHub

log = logging.getLogger(__name__)

EVENTS = ("issues", "issue_comment", "pull_request_review", "pull_request_review_comment")
EVENT_ID = re.compile(r"^[a-z_]{1,40}:[A-Za-z0-9_.:-]{1,120}$")
ACTION = re.compile(r"^[a-z_]{0,40}$")
LOGIN = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})(?:\[bot\])?$")
TIME = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:[0-9]{2})$")
URL_CHARS = re.compile(r"^[A-Za-z0-9_.~:/?#=&%+-]{1,300}$")
FIELDS = {"id", "event", "action", "sender", "objectId", "url", "time", "runId", "runAttempt"}

# An activity's states. queued: it has events waiting for a run. dispatched: the scheduler asked GitHub for a run and
# hasn't seen it start. running: its run is going. pausing: the scheduler asked its run to pause, see scheduler.py.
# idle: nothing to do, until its next event
QUEUED, DISPATCHED, RUNNING, PAUSING, IDLE = "queued", "dispatched", "running", "pausing", "idle"
BUSY = (DISPATCHED, RUNNING, PAUSING)

MAX_EVENTS = 100     # events kept per activity waiting for a run, the oldest dropped
MAX_SEEN = 500       # event IDs kept per activity, for idempotency
MAX_RUNS = 20        # the runs kept per activity, newest last
KEEP_IDLE_DAYS = 14  # how long an idle activity is kept after its last change


def parse_event(body: bytes, github_server: str, repo: str) -> dict:
    """The request's event, checked, or ValueError. Only the known fields, so a request can't carry a comment's body."""
    try:
        data = json.loads(body)
    except ValueError as e:
        raise ValueError(f"the body isn't JSON: {e}") from None
    if not isinstance(data, dict):
        raise ValueError("the body must be a JSON object")
    unknown = set(data) - FIELDS
    if unknown:
        raise ValueError(f"unknown fields {sorted(unknown)}, an event carries no bodies")
    event = {
        "id": data.get("id"), "event": data.get("event"), "action": data.get("action") or "",
        "sender": data.get("sender"), "objectId": data.get("objectId") or 0, "url": data.get("url") or "",
        "time": data.get("time") or "", "runId": str(data.get("runId") or ""),
        "runAttempt": 1 if data.get("runAttempt") is None else data["runAttempt"],
    }
    if not isinstance(event["id"], str) or not EVENT_ID.match(event["id"]):
        raise ValueError("id must be <event>:<the comment, review or issue ID, or the run>, e.g. issue_comment:123")
    if event["event"] not in EVENTS:
        raise ValueError(f"event must be one of {', '.join(EVENTS)}")
    if not isinstance(event["action"], str) or not ACTION.match(event["action"]):
        raise ValueError("action isn't an event's action, e.g. created")
    if not isinstance(event["sender"], str) or not LOGIN.match(event["sender"]):
        raise ValueError("sender isn't a GitHub login")
    if not isinstance(event["objectId"], int) or isinstance(event["objectId"], bool) or event["objectId"] < 0:
        raise ValueError("objectId must be the comment, review or issue's numeric ID")
    url = event["url"]
    prefix = f"{github_server.rstrip('/')}/{repo}/".lower()
    if url and (not isinstance(url, str) or not URL_CHARS.match(url) or not url.lower().startswith(prefix)):
        raise ValueError(f"url must be the event's page on {prefix}")
    if event["time"] and (not isinstance(event["time"], str) or not TIME.match(event["time"])):
        raise ValueError("time must be an ISO 8601 time, e.g. 2026-12-28T17:22:01Z")
    if not re.match(r"^[0-9]{1,20}$", event["runId"]):
        raise ValueError("runId must be the workflow run's ID")
    attempt = event["runAttempt"]
    if not isinstance(attempt, int) or isinstance(attempt, bool) or not 1 <= attempt <= 100:
        raise ValueError("runAttempt must be the run's attempt, 1 or above")
    return event


def ref(repo: str, number: int) -> str:
    return f"{repo.lower()}#{int(number)}"


def iso(ts: Optional[float]) -> str:
    return datetime.fromtimestamp(ts, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ") if ts else ""


class Activities:
    """The activities, an alias for each issue or pull request that has joined another's, in a JSON file on the volume.
    Every method takes the lock, the HTTP server's threads, the scheduler and the poll all use it."""

    def __init__(self, path: Optional[str], clock: Callable[[], float] = time.time):
        self.path = path
        self.clock = clock
        self.lock = threading.RLock()
        self.activities: Dict[str, Dict] = {}
        self.aliases: Dict[str, str] = {}
        if path and os.path.exists(path):
            try:
                with open(path, encoding="utf-8") as f:
                    data = json.load(f) or {}
                self.activities = data.get("activities") or {}
                self.aliases = data.get("aliases") or {}
            except (OSError, ValueError, AttributeError) as e:
                log.error("couldn't read the activities file %s, starting afresh: %s", path, e)

    def save(self) -> None:
        if not self.path:
            return
        with self.lock:
            data = json.dumps({"activities": self.activities, "aliases": self.aliases}, indent=1, sort_keys=True)
        directory = os.path.dirname(self.path) or "."
        os.makedirs(directory, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=directory, prefix=".activities-")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(data)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, self.path)
        except BaseException:
            try:
                os.unlink(tmp)
            except FileNotFoundError:
                pass
            raise

    def key_for(self, repo: str, number: int) -> str:
        with self.lock:
            r = ref(repo, number)
            return self.aliases.get(r, r)

    def get(self, repo: str, number: int) -> Optional[Dict]:
        with self.lock:
            a = self.activities.get(self.key_for(repo, number))
            return copy.deepcopy(a) if a else None

    def new(self, repo: str, number: int) -> Dict:
        now = self.clock()
        return {"key": ref(repo, number), "repo": repo, "number": int(number), "title": "", "pull": None,
                "labels": [], "members": [int(number)], "origin": "", "state": IDLE, "events": [], "seen": [],
                "runs": [], "addressed": False, "enriched": False, "created": now, "updated": now,
                "queuedSince": None, "pause": None, "notice": None}

    def add(self, repo: str, number: int, event: dict) -> Tuple[str, bool]:
        """Stores the event on its activity, and saves before returning. Returns the activity's key, and whether the
        event was there already, which changes nothing."""
        with self.lock:
            now = self.clock()
            key = self.key_for(repo, number)
            a = self.activities.get(key)
            if a is None:
                a = self.activities[key] = self.new(repo, number)
            if event["id"] in a["seen"]:
                return key, True
            a["events"] = (a["events"] + [dict(event, number=int(number), receivedAt=now)])[-MAX_EVENTS:]
            a["seen"] = (a["seen"] + [event["id"]])[-MAX_SEEN:]
            if a["state"] == IDLE:
                a["state"] = QUEUED
                a["queuedSince"] = now
            a["updated"] = now
            # The labels and links may have changed, e.g. labelled alert, or a pull request now closes an issue
            a["enriched"] = False
            self.save()
        return key, False

    def join(self, issue_repo: str, issue: int, pull: int) -> Optional[str]:
        """The pull request's activity joins the issue's, which it closes: its events, runs and seen IDs move, and its
        number becomes an alias. Not while the pull request's activity has a run going, the scheduler tries again once
        it has finished. Returns the issue activity's key, or None when it didn't join."""
        with self.lock:
            target_key = self.key_for(issue_repo, issue)
            source_key = self.key_for(issue_repo, pull)
            if target_key == source_key:
                return target_key
            source = self.activities.get(source_key)
            if source and source["state"] in BUSY:
                return None
            target = self.activities.get(target_key)
            if target is None:
                target = self.activities[target_key] = self.new(issue_repo, issue)
            if source:
                target["events"] = sorted(target["events"] + source["events"],
                                          key=lambda e: e.get("receivedAt", 0))[-MAX_EVENTS:]
                target["seen"] = (target["seen"] + source["seen"])[-MAX_SEEN:]
                target["runs"] = sorted(target["runs"] + source["runs"],
                                        key=lambda r: r.get("dispatchedAt", 0))[-MAX_RUNS:]
                target["addressed"] = target["addressed"] or source["addressed"]
                for m in source["members"]:
                    if m not in target["members"]:
                        target["members"].append(m)
                if target["events"] and target["state"] == IDLE:
                    target["state"] = QUEUED
                    target["queuedSince"] = min(t for t in (source.get("queuedSince"), self.clock()) if t)
                del self.activities[source_key]
            if pull not in target["members"]:
                target["members"].append(pull)
            # A pull request that closes the issue means the work is being addressed
            target["addressed"] = True
            for alias, k in list(self.aliases.items()):
                if k == source_key:
                    self.aliases[alias] = target_key
            self.aliases[ref(issue_repo, pull)] = target_key
            target["updated"] = self.clock()
            self.save()
            log.info("%s joins %s, which it closes", ref(issue_repo, pull), target_key)
            return target_key

    def update(self, key: str, fn: Callable[[Dict], None]) -> None:
        """Changes an activity under the lock, then saves."""
        with self.lock:
            a = self.activities.get(key)
            if a is None:
                return
            fn(a)
            a["updated"] = self.clock()
            self.save()

    def snapshot(self) -> Dict[str, Dict]:
        with self.lock:
            return copy.deepcopy(self.activities)

    def busy(self, repo: str, number: int) -> bool:
        """Whether the issue or pull request's activity is queued, or has a run starting or going: the poll doesn't
        nudge about a comment the scheduler is holding."""
        with self.lock:
            a = self.activities.get(self.key_for(repo, number))
            return bool(a) and a["state"] != IDLE

    def prune(self) -> int:
        """Forgets the idle activities not changed for KEEP_IDLE_DAYS, and their aliases. Returns how many."""
        with self.lock:
            limit = self.clock() - KEEP_IDLE_DAYS * 86400
            old = [k for k, a in self.activities.items() if a["state"] == IDLE and a.get("updated", 0) < limit]
            for k in old:
                del self.activities[k]
            for alias in [x for x, k in self.aliases.items() if k in old]:
                del self.aliases[alias]
            if old:
                self.save()
            return len(old)


class Managed:
    """Whether this server manages a repository, its RUNNER_PREFIX read with the App and cached for five minutes: the
    prefix, or None when it can't be read."""

    def __init__(self, config: Config, client: Optional[Callable[[str], GitHub]], ttl: float = 300,
                 clock: Callable[[], float] = time.monotonic):
        self.config = config
        self.client = client
        self.ttl = ttl
        self.clock = clock
        self._cache: Dict[str, Tuple[float, str]] = {}
        self._lock = threading.Lock()

    def prefix(self, repo: str) -> Optional[str]:
        from .orchestrator import read_runner_prefix  # the orchestrator imports this module
        now = self.clock()
        with self._lock:
            cached = self._cache.get(repo.lower())
            if cached and cached[0] > now:
                return cached[1]
        if self.client is None:
            return None
        try:
            prefix = read_runner_prefix(self.client(repo), repo)
        except Exception as e:  # noqa: BLE001 - fails safe, the caller refuses for now
            log.warning("%s: couldn't read its RUNNER_PREFIX for an event: %s", repo, e)
            return None
        with self._lock:
            self._cache[repo.lower()] = (now + self.ttl, prefix)
        return prefix


class Events:
    """What the HTTP server needs for the events and status APIs: the token check, the store, the RUNNER_PREFIX check,
    the scheduler to wake and to describe the queue."""

    def __init__(self, reviewer, activities: Activities, managed: Managed, scheduler=None):
        self.reviewer = reviewer
        self.activities = activities
        self.managed = managed
        self.scheduler = scheduler

    def handle(self, config: Config, repo: str, number: str, body: bytes) -> Tuple[int, dict]:
        try:
            event = parse_event(body, config.github_server, repo)
        except ValueError as e:
            return 400, {"message": str(e)}
        if self.scheduler is not None and not self.scheduler.dispatching():
            # The server can't start runs, e.g. it has no GitHub App, or the scheduler is off: the notify job runs the
            # agent directly
            return 503, {"message": "this server isn't starting agent runs, the scheduler is off or has no GitHub App"}
        prefix = self.managed.prefix(repo)
        if prefix is None:
            return 503, {"message": f"couldn't read {repo}'s RUNNER_PREFIX, try again"}
        if prefix != config.runner_prefix:
            log.warning("refused an event for %s#%s: its RUNNER_PREFIX is %s, this is the %s cluster's server",
                        repo, number, prefix, config.runner_prefix)
            return 403, {"message": f"{repo}'s RUNNER_PREFIX is {prefix}, so the {prefix} cluster's server manages it, "
                                    f"this is the {config.runner_prefix} cluster's"}
        try:
            key, duplicate = self.activities.add(repo, int(number), event)
        except OSError as e:
            log.error("couldn't store an event for %s#%s: %s", repo, number, e)
            return 503, {"message": "couldn't store the event, try again"}
        log.info("%s event %s on %s, %s by %s, run %s", "duplicate" if duplicate else "stored", event["id"], key,
                 f"{event['event']} {event['action']}".strip(), event["sender"], event["runId"])
        if not duplicate and self.scheduler is not None:
            self.scheduler.notify()
        return 202, {"message": "already stored" if duplicate else "stored, the orchestration server starts the agent "
                     "when there is room", "activity": key, "duplicate": duplicate}

    def status(self, repo: Optional[str] = None, number: Optional[int] = None) -> Tuple[int, dict]:
        """The status API's answer: every activity, or the one an issue or pull request belongs to."""
        view = self.scheduler.status() if self.scheduler is not None else {"activities": []}
        if repo is None:
            return 200, view
        key = self.activities.key_for(repo, number)
        found = next((a for a in view["activities"] if a["key"] == key), None)
        if found is None:
            return 404, {"message": f"no activity for {repo}#{number}"}
        return 200, found


def status_text(view: dict) -> str:
    """The status API's answer as a table, for a human or an agent reading it in a terminal."""
    lines = [f"Claude agent activities, {view.get('generated', '')}"]
    capacity = view.get("capacity") or {}
    if capacity:
        lines.append(f"Capacity: {capacity.get('summary', '')}")
    for hold in view.get("holds") or []:
        lines.append(f"Hold: {hold}")
    lines.append("")
    lines.append(f"{'STATE':<10} {'POS':>3} {'CLASS':<12} {'PRIO':>5} {'ACTIVITY':<40} {'SINCE':<20} TITLE / RUN")
    for a in view.get("activities") or []:
        pos = str(a.get("position") or "")
        detail = a.get("title", "")
        if a.get("run"):
            detail += f"  {a['run'].get('url', '')}"
        if a.get("why"):
            detail += f"  ({a['why']})"
        lines.append(f"{a['state']:<10} {pos:>3} {a.get('class', ''):<12} {a.get('priority', 0):>5} "
                     f"{a['key'] + (' +' + ','.join('#' + str(m) for m in a['members'][1:]) if len(a.get('members') or []) > 1 else ''):<40} "
                     f"{a.get('since', ''):<20} {detail}")
    return "\n".join(lines) + "\n"
