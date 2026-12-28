"""Step 1 of the agent scheduling design, issue #192, see WORKER-POOL.md: the events API, its store, the acknowledgement
comment and the scheduler in dry-run mode.

  POST /v1/events/<owner>/<repo>/<number>   an event claude-agent.yaml's or claude-reviewer.yaml's intake job has
                                            authorised, 202 once it is stored

The intake job runs on the repository's general runners and sends a projected ServiceAccount token for the events
audience, which a TokenReview checks. The token's namespace and ServiceAccount must be the repository's intakeNamespace
and intakeServiceAccount in config.repositories. The request carries the event's name, action, sender, the comment,
review or issue ID and URL, its time, and the workflow run's ID, never a comment body: the scheduler reads what it
needs from the GitHub API with the orchestrator's own App, so a job can't put words in the agent's mouth. The event's ID
is the key, so a rerun of the intake job doesn't add it twice. A repository whose RUNNER_PREFIX is another cluster's
gets 403.

Events join their item, the issue or pull request, in the queue file on the volume, written to a temporary file and
renamed, as state.json is. The scheduler orders the queued items by class, with ageing, then by their oldest event, and
works out which it would start with the built-in rules, two slots and at most one alert run. Step 2 moves the rules to
a ConfigMap. In this step it only logs what it would start, and marks the item done: the agent job still runs directly
after intake. With acknowledge on, each agent item gets one comment, marked <!-- claude-orchestrator: item -->, posted on
its first event and edited after that. It never mentions the trigger phrase, so it starts nothing.
"""

import copy
import json
import logging
import os
import re
import tempfile
import threading
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Callable, Dict, List, Optional, Tuple

from .config import Config
from .github import GitHub, GitHubError
from .orchestrator import read_runner_prefix

log = logging.getLogger(__name__)

ITEM_MARKER = "<!-- claude-orchestrator: item -->"
REPORT_MARKER = "<!-- claude-agent-report"
REVIEWER_MARKER = "<!-- claude-reviewer -->"

EVENTS = ("issues", "issue_comment", "pull_request_review", "pull_request_review_comment", "pull_request")
WORKFLOWS = ("agent", "reviewer")
EVENT_ID = re.compile(r"^[a-z_]{1,40}:[A-Za-z0-9_.:-]{1,120}$")
ACTION = re.compile(r"^[a-z_]{0,40}$")
LOGIN = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})(?:\[bot\])?$")
TIME = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:[0-9]{2})$")
URL_CHARS = re.compile(r"^[A-Za-z0-9_.~:/?#=&%+-]{1,300}$")
FIELDS = {"id", "event", "action", "sender", "objectId", "url", "time", "runId", "runAttempt", "workflow"}

# The states this step uses, of WORKER-POOL.md's "Items and the queue". dispatched, running, pausing and paused come
# with the scheduler, step 3
QUEUED, DONE = "queued", "done"
BUSY = ("dispatched", "running", "pausing")

MAX_EVENTS = 100     # events kept per item since its last start, the oldest dropped
MAX_SEEN = 500       # event IDs kept per item, for idempotency
KEEP_DONE_DAYS = 14  # how long a done item is kept, with its acknowledgement comment's ID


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
        "runAttempt": 1 if data.get("runAttempt") is None else data["runAttempt"], "workflow": data.get("workflow") or "agent",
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
    if event["workflow"] not in WORKFLOWS:
        raise ValueError(f"workflow must be one of {', '.join(WORKFLOWS)}")
    return event


def touch(item: dict) -> None:
    """Marks the item changed, so its acknowledgement comment is edited."""
    item["rev"] = item.get("rev", 0) + 1


def item_key(repo: str, number: int, workflow: str = "agent") -> str:
    """The item's key: the issue or pull request, and for the reviewer's runs their own item, so they don't merge with
    the agent's."""
    key = f"{repo.lower()}#{int(number)}"
    return key if workflow == "agent" else f"{key}:{workflow}"


class EventQueue:
    """The items and their events, in a JSON file on the volume, written to a temporary file and renamed."""

    def __init__(self, path: Optional[str], clock: Callable[[], float] = time.time):
        self.path = path
        self.clock = clock
        self.lock = threading.RLock()
        self.items: Dict[str, Dict] = {}
        if path and os.path.exists(path):
            try:
                with open(path, encoding="utf-8") as f:
                    self.items = (json.load(f) or {}).get("items") or {}
            except (OSError, ValueError, AttributeError) as e:
                log.error("couldn't read the queue file %s, starting afresh: %s", path, e)

    def save(self) -> None:
        if not self.path:
            return
        with self.lock:
            data = json.dumps({"items": self.items}, indent=1, sort_keys=True)
        directory = os.path.dirname(self.path) or "."
        os.makedirs(directory, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=directory, prefix=".queue-")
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

    def add(self, repo: str, number: int, event: dict) -> Tuple[str, bool]:
        """Stores the event on its item, and saves the queue before returning. Returns the item's key, and whether the
        event was there already, which changes nothing."""
        key = item_key(repo, number, event.get("workflow", "agent"))
        with self.lock:
            now = self.clock()
            item = self.items.get(key)
            if item is None:
                item = self.items[key] = {
                    "repo": repo, "number": int(number), "workflow": event.get("workflow", "agent"),
                    "state": DONE, "events": [], "seen": [], "oldest": now, "created": now,
                    "ack": {"id": None, "rev": 0}, "rev": 0,
                }
            if event["id"] in item["seen"]:
                return key, True
            if item["state"] == DONE:
                # Back in the queue: its events since the last start, and their wait from now
                item.update(state=QUEUED, events=[], oldest=now, startedAt=None)
            item["events"] = (item["events"] + [dict(event, receivedAt=now)])[-MAX_EVENTS:]
            item["seen"] = (item["seen"] + [event["id"]])[-MAX_SEEN:]
            item["updated"] = now
            touch(item)
            self.save()
        return key, False

    def snapshot(self) -> Dict[str, Dict]:
        with self.lock:
            return copy.deepcopy(self.items)

    def prune(self) -> int:
        """Forgets the done items not seen for KEEP_DONE_DAYS. Returns how many."""
        with self.lock:
            limit = self.clock() - KEEP_DONE_DAYS * 86400
            old = [k for k, i in self.items.items() if i["state"] == DONE and i.get("updated", 0) < limit]
            for k in old:
                del self.items[k]
            if old:
                self.save()
            return len(old)


# --- the rules, built in for this step, step 2 moves them to the claude-orchestrator-rules ConfigMap


@dataclass(frozen=True)
class Klass:
    name: str
    priority: int
    limit: Optional[int] = None


# WORKER-POOL.md's default classes, highest priority first, with other for anything no rule matches, e.g. the
# orchestrator's own issues. alert has limit 1, at most one alert run at a time, #173
CLASSES = (Klass("finishing", 100), Klass("human", 80), Klass("agents", 60), Klass("alert", 40, 1),
           Klass("other", 20))
CLASS = {k.name: k for k in CLASSES}
AGEING_MINUTES = 30
SLOTS = 2


def classify(event: dict, context: dict) -> str:
    """The event's class, by the first rule that matches. context has the issue or pull request's labels, whether it is
    a pull request the agent opened, agentPull, the event's author kind, human, agent-app, orchestrator-app,
    claude-reviewer or bot, and whether a comment starts with a report marker, report.

    The rules are tried in this order, which differs from the classes' priority order in one place: alert is tried
    before agents, as the alert workflow opens alert issues with the agents' App, and they would otherwise all be in
    agents. A human's comment on an alert issue is still human, and a report on one is alert."""
    author = context.get("author", "human")
    labels = set(context.get("labels") or ())
    name, action = event.get("event"), event.get("action")
    if event.get("workflow") == "reviewer":
        # Decision 6: the reviewer's runs are in the agents class
        return "agents"
    if context.get("agentPull") and (
            (name == "issue_comment" and author == "agent-app" and context.get("report")) or
            (name == "pull_request_review" and author == "claude-reviewer")):
        return "finishing"
    if author == "human":
        return "human"
    if context.get("alertLabel", "alert") in labels:
        return "alert"
    if (name == "issues" and action == "opened" and author in ("agent-app", "orchestrator-app")) or \
            (name == "issue_comment" and author == "agent-app" and context.get("report")) or \
            author == "orchestrator-app":
        return "agents"
    return "other"


def effective(klass: str, waited: float, ageing_minutes: int = AGEING_MINUTES) -> Klass:
    """The class an item waiting waited seconds has, one class higher for each ageing period it has waited, so alerts
    aren't starved while humans are busy."""
    order = sorted(CLASSES, key=lambda k: -k.priority)
    index = next((i for i, k in enumerate(order) if k.name == klass), len(order) - 1)
    steps = int(waited // (ageing_minutes * 60)) if ageing_minutes > 0 else 0
    return order[max(0, index - steps)]


def item_class(item: dict) -> str:
    """The item's class, the highest of its events' classes, an event joining an item gives it the higher priority."""
    classes = [e.get("class") or "other" for e in item.get("events") or []]
    return max(classes, key=lambda c: CLASS.get(c, CLASS["other"]).priority, default="other")


def plan(items: Dict[str, Dict], now: float, slots: int = SLOTS) -> Tuple[List[Dict], List[str]]:
    """The queued items in the order the scheduler takes them, each as {key, class, effective, ahead, start, why}, and
    the keys it would start now: the first ones that have a free slot and are within their class's limit."""
    busy = [i for i in items.values() if i["state"] in BUSY]
    in_use = len(busy)
    per_class: Dict[str, int] = {}
    for i in busy:
        per_class[item_class(i)] = per_class.get(item_class(i), 0) + 1
    queued = []
    for key, i in items.items():
        if i["state"] != QUEUED:
            continue
        klass = item_class(i)
        queued.append({"key": key, "class": klass, "effective": effective(klass, now - i["oldest"]).name,
                       "priority": effective(klass, now - i["oldest"]).priority, "oldest": i["oldest"]})
    queued.sort(key=lambda q: (-q["priority"], q["oldest"], q["key"]))
    start = []
    for position, q in enumerate(queued):
        q["ahead"] = position
        limit = CLASS.get(q["class"], CLASS["other"]).limit
        if in_use >= slots:
            q["start"], q["why"] = False, f"{in_use} of {slots} slots in use"
        elif limit is not None and per_class.get(q["class"], 0) >= limit:
            q["start"], q["why"] = False, f"the {q['class']} class's limit of {limit} at a time is reached"
        else:
            q["start"], q["why"] = True, ""
            start.append(q["key"])
            in_use += 1
            per_class[q["class"]] = per_class.get(q["class"], 0) + 1
    return queued, start


class Managed:
    """Whether this server manages a repository, its RUNNER_PREFIX read with the App and cached for five minutes: True,
    False, or None when it can't be read."""

    def __init__(self, config: Config, client: Optional[Callable[[str], GitHub]], ttl: float = 300,
                 clock: Callable[[], float] = time.monotonic):
        self.config = config
        self.client = client
        self.ttl = ttl
        self.clock = clock
        self._cache: Dict[str, Tuple[float, str]] = {}
        self._lock = threading.Lock()

    def prefix(self, repo: str) -> Optional[str]:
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
    """What the HTTP server needs for the events API: the token check, the store, the RUNNER_PREFIX check, and the
    scheduler to wake."""

    def __init__(self, reviewer, queue: EventQueue, managed: Managed, notify: Callable[[], None] = lambda: None):
        self.reviewer = reviewer
        self.queue = queue
        self.managed = managed
        self.notify = notify

    def handle(self, config: Config, repo: str, number: str, body: bytes) -> Tuple[int, dict]:
        try:
            event = parse_event(body, config.github_server, repo)
        except ValueError as e:
            return 400, {"message": str(e)}
        prefix = self.managed.prefix(repo)
        if prefix is None:
            return 503, {"message": f"couldn't read {repo}'s RUNNER_PREFIX, try again"}
        if prefix != config.runner_prefix:
            log.warning("refused an event for %s#%s: its RUNNER_PREFIX is %s, this is the %s cluster's server",
                        repo, number, prefix, config.runner_prefix)
            return 403, {"message": f"{repo}'s RUNNER_PREFIX is {prefix}, so the {prefix} cluster's server manages it, "
                                    f"this is the {config.runner_prefix} cluster's"}
        try:
            key, duplicate = self.queue.add(repo, int(number), event)
        except OSError as e:
            log.error("couldn't store an event for %s#%s: %s", repo, number, e)
            return 503, {"message": "couldn't store the event, try again"}
        log.info("%s event %s on %s, %s by %s, run %s", "duplicate" if duplicate else "stored", event["id"], key,
                 f"{event['event']} {event['action']}".strip(), event["sender"], event["runId"])
        if not duplicate:
            self.notify()
        return 202, {"message": "already stored" if duplicate else "stored", "item": key, "duplicate": duplicate}


# --- the scheduler, in dry-run mode in this step


def hhmm(ts: float) -> str:
    return datetime.fromtimestamp(ts, timezone.utc).strftime("%H:%M UTC on %d %B")


class Scheduler:
    """Each tick, every 15 seconds and when an event arrives: classifies new events, from the GitHub API, orders the
    queued items and logs what it would start. In this step it starts nothing, the agent job runs directly after
    intake, so an item it would start is marked done. Posts or edits each agent item's acknowledgement comment when
    acknowledge is on."""

    def __init__(self, config: Config, queue: EventQueue, client: Optional[Callable[[str], GitHub]],
                 clock: Callable[[], float] = time.time, interval: float = 15):
        self.config = config
        self.queue = queue
        self.client = client
        self.clock = clock
        self.interval = interval
        self.wake = threading.Event()
        self.actions: List[str] = []  # what it did or would do, for the tests and the log
        self._last_plan = ""

    def notify(self) -> None:
        self.wake.set()

    def run(self, stop: threading.Event) -> None:
        while not stop.is_set():
            try:
                self.tick()
            except Exception:  # noqa: BLE001 - keep scheduling
                log.exception("the scheduler's tick failed")
            self.wake.wait(self.interval)
            self.wake.clear()

    # --- classification

    def author(self, login: str, body: str = "") -> str:
        if login == self.config.agent_bot:
            return "claude-reviewer" if REVIEWER_MARKER in body else "agent-app"
        if login == self.config.orchestrator_bot:
            return "orchestrator-app"
        if login.endswith("[bot]"):
            return "bot"
        return "human"

    def context(self, gh: Optional[GitHub], item: dict, event: dict) -> dict:
        """What the rules match on, read with the orchestrator's App: the issue's labels, whether it is the agent's
        pull request, and, for the agents' App's comments and reviews, their body's marker, never the body itself."""
        context = {"author": self.author(event["sender"]), "labels": [], "agentPull": False,
                   "alertLabel": self.config.alert_label}
        if gh is None:
            return context
        repo, number = item["repo"], item["number"]
        try:
            issue = gh.get(f"/repos/{repo}/issues/{number}") or {}
            context["labels"] = [label.get("name", "") for label in issue.get("labels") or []]
            context["agentPull"] = bool(issue.get("pull_request")) and \
                (issue.get("user") or {}).get("login") == self.config.agent_bot
        except GitHubError as e:
            log.warning("couldn't read %s#%s to classify its event: %s", repo, number, e)
        if event["sender"] == self.config.agent_bot and event["objectId"]:
            path = {"issue_comment": f"/repos/{repo}/issues/comments/{event['objectId']}",
                    "pull_request_review": f"/repos/{repo}/pulls/{number}/reviews/{event['objectId']}"}.get(
                        event["event"])
            if path:
                try:
                    body = (gh.get(path) or {}).get("body") or ""
                    context["author"] = self.author(event["sender"], body)
                    context["report"] = body.startswith(REPORT_MARKER)
                except GitHubError as e:
                    log.warning("couldn't read %s's %s %s to classify it: %s", repo, event["event"],
                                event["objectId"], e)
        return context

    def classify_new(self) -> None:
        """Gives each new event its class, outside the queue's lock, as it reads GitHub."""
        for key, item in self.queue.snapshot().items():
            todo = [e for e in item["events"] if not e.get("class")]
            if not todo:
                continue
            gh = self.client(item["repo"]) if self.client else None
            classes = {e["id"]: classify(e, self.context(gh, item, e)) for e in todo}
            with self.queue.lock:
                live = self.queue.items.get(key)
                for e in (live or {}).get("events") or []:
                    if e["id"] in classes and not e.get("class"):
                        e["class"] = classes[e["id"]]
                        log.info("%s: event %s is in class %s", key, e["id"], e["class"])
                if live:
                    touch(live)
            self.queue.save()

    # --- the tick

    def tick(self) -> None:
        self.classify_new()
        now = self.clock()
        with self.queue.lock:
            order, start = plan(self.queue.items, now)
            summary = "; ".join(f"{q['key']} {q['class']}" + (f" (aged to {q['effective']})"
                                                               if q["effective"] != q["class"] else "") +
                                (" would start" if q["start"] else f" would wait, {q['why']}") for q in order)
            if summary and summary != self._last_plan:
                log.info("dry run, the queue: %s", summary)
            self._last_plan = summary
            for q in order:
                item = self.queue.items[q["key"]]
                if (item.get("ahead"), item.get("why")) != (q["ahead"], q["why"]):
                    item["ahead"], item["why"] = q["ahead"], q["why"]
                    touch(item)
                if q["start"]:
                    # Dry run: the agent job has started directly, so the item is done
                    self.actions.append(f"would start {q['key']}, class {q['class']}")
                    log.info("dry run, would start %s, class %s, now", q["key"], q["class"])
                    item.update(state=DONE, startedAt=now, startedClass=q["class"], updated=now)
                    touch(item)
            if order:
                self.queue.save()
        self.acknowledge()
        self.queue.prune()

    # --- the acknowledgement comment

    def describe(self, event: dict) -> str:
        who = f"`{self.safe(event['sender'])}`"
        what = {
            "issue_comment": f"a comment by {who}",
            "pull_request_review": f"a review by {who}",
            "pull_request_review_comment": f"a review comment by {who}",
            "pull_request": f"a pull request {event['action'] or 'event'} by {who}",
        }.get(event["event"])
        if event["event"] == "issues":
            what = {"opened": f"the issue, opened by {who}", "labeled": f"a label added by {who}"}.get(
                event["action"], f"an issue {event['action'] or 'event'} by {who}")
        return f"[{what}]({event['url']})" if event.get("url") else what

    def safe(self, text: str) -> str:
        phrase = self.config.trigger_phrase
        return text.replace(phrase, phrase[0] + "​" + phrase[1:])

    def ack_text(self, item: dict) -> str:
        events = item.get("events") or []
        latest = events[-1] if events else None
        received = f"Received {self.describe(latest)}" if latest else "Received an event"
        if len(events) > 1:
            received += f", and {len(events) - 1} earlier event{'s' if len(events) > 2 else ''} since the last run"
        klass = item.get("startedClass") or item_class(item)
        if item["state"] == DONE and item.get("startedAt"):
            state = f"Class {klass}. The scheduler would have started it at {hhmm(item['startedAt'])}."
        else:
            ahead = item.get("ahead", 0)
            state = f"Queued: class {klass}, {ahead} ahead of it" + (f", waiting as {item['why']}" if item.get("why")
                                                                      else "") + "."
        return (f"{ITEM_MARKER}\n{received}. {state}\n\n"
                "The orchestrator's scheduler is in dry-run mode, so the agent's run starts directly, as before. "
                "This comment is edited as the item moves through the queue.")

    def acknowledge(self) -> None:
        for key, item in self.queue.snapshot().items():
            rev = item.get("rev", 0)
            if item["ack"].get("rev") == rev:
                continue
            # Only the agent's items, the reviewer posts its review, and only once its events are classified
            if item.get("workflow", "agent") != "agent" or any(not e.get("class") for e in item["events"]):
                if item.get("workflow", "agent") != "agent":
                    self._ack_done(key, None, rev)
                continue
            if not self.config.acknowledge or self.client is None:
                self._ack_done(key, item["ack"].get("id"), rev)
                continue
            text = self.safe(self.ack_text(item))
            repo, number, comment_id = item["repo"], item["number"], item["ack"].get("id")
            if self.config.dry_run:
                self.actions.append(f"would {'edit' if comment_id else 'post'} the acknowledgement on {key}")
                log.info("dry run, would %s the acknowledgement comment on %s", "edit" if comment_id else "post", key)
                self._ack_done(key, comment_id, rev)
                continue
            gh = self.client(repo)
            try:
                if comment_id:
                    try:
                        gh.send("PATCH", f"/repos/{repo}/issues/comments/{comment_id}", {"body": text})
                        self.actions.append(f"edit the acknowledgement on {key}")
                    except GitHubError as e:
                        if e.status != 404:
                            raise
                        comment_id = None  # deleted, post another
                if not comment_id:
                    posted = gh.send("POST", f"/repos/{repo}/issues/{number}/comments", {"body": text}) or {}
                    comment_id = posted.get("id")
                    self.actions.append(f"post the acknowledgement on {key}")
                self._ack_done(key, comment_id, rev)
            except GitHubError as e:
                log.warning("couldn't post or edit the acknowledgement comment on %s, trying again next tick: %s",
                            key, e)

    def _ack_done(self, key: str, comment_id, rev: int) -> None:
        """Records the comment, up to date with revision rev of the item: a change since leaves it to edit again."""
        with self.queue.lock:
            item = self.queue.items.get(key)
            if item:
                item["ack"] = {"id": comment_id, "rev": rev}
        self.queue.save()
