"""The orchestration server's tools for the Claude agent, issue #259, served over MCP by mcp_server.py.

Each tool wraps what the server already does, with the same checks: the recovery actions API, the status API, the alert
context bundle, issue #251, the daily review's digest, issue #250, and starting the agent on another issue, issue #267. This module has no MCP dependency, so the tools
are tested as plain Python: definitions() lists them, with typed input schemas whose enums come from the configuration,
and call() runs one for the repository the caller's token maps to, returning a JSON object or raising ToolError.

The usage guidance for the recovery actions lives in cluster_action's description, so it is released with the server
that enforces it and can't drift from it.
"""

import json
import logging
import os
import re
import threading
import time
from typing import Callable, Dict, List, Optional

from .config import NAMESPACE, Config, Repository
from .context import NOTICE as CONTEXT_NOTICE
from .context import Builder
from .github import GitHubError

log = logging.getLogger(__name__)

NAME_PATTERN = r"^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$"
REPO_PATTERN = r"^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$"
DIGEST_FILE = re.compile(r"^\d{4}-\d{2}-\d{2}\.json$")
# A fresh context bundle reads the cluster and GitHub, so at most one an issue in this many seconds
REFRESH_SECONDS = 60
MAX_HOURS = 72

NUMBER = {"type": "integer", "minimum": 1, "maximum": 9999999999,
          "description": "The issue or pull request you are working on, in this run's repository."}

CLUSTER_ACTION = """\
Asks the orchestration server to take a recovery action in the cluster your runner is in, rather than writing \
commands for a human to run. It recreates or re-runs things, never changes their settings, which change by pull \
request. The server checks it, logs it, rate-limits it and posts a notice on the issue or pull request quoting your \
reason.

- restart: a Deployment, StatefulSet or DaemonSet, as kubectl rollout restart.
- delete: a Pod, Job, ReplicaSet, Deployment, StatefulSet, DaemonSet or Service that a controller or Flux recreates, \
e.g. a stuck pod, or an object whose immutable field changed in Git.
- reconcile: a Kustomization, HelmRelease or Flux source. force: a HelmRelease, reinstalled with the values in Git, \
as flux reconcile hr --force.
- suspend, resume: a Kustomization or HelmRelease. Only what an agent suspended can be resumed. Never suspend to \
silence an alert, and resume what you suspended once the fix is in.
- uninstall-without-hooks: a HelmRelease already being deleted whose Ready reason is UninstallFailed, e.g. a \
pre-delete hook Job that can't run: sets spec.uninstall.disableHooks and requests a reconcile. First read the chart's \
hooks and find what they clean up, e.g. an operator's custom resources; if any remain, run delete-custom-resources \
first. Say in your comment what the uninstall leaves behind.
- delete-custom-resources: a HelmRelease in the same state: deletes the custom resources in its status.inventory, in \
its namespace, of a kind whose CRD it installed, while the operator still runs. Repeat a minute apart until each is \
"already gone", then uninstall-without-hooks, which refuses while any remain. When one stays "waiting on its \
finalizers", read the operator's logs first. Custom resources another release or a human created remain.
- delete-orphaned: a PushSecret or Job a HelmRelease or Kustomization that no longer exists left behind, e.g. a Helm \
hook, with nothing owning it, and, for a PushSecret, deletionPolicy None or unset. Namespaces and PVCs need a human.

Secrets, PVCs, settings changes and Flux's, the system's and the agents' own namespaces are refused. Say in your \
comment what you did and why, and check it worked, e.g. the pods rolled or the Kustomization is Ready. Don't repeat an \
action that didn't fix it, find the cause. dryRun true means nothing changed. Errors are structured: status 429, the \
rate limit, has retryAfter: don't hand the problem to a human for that, say what you will do at that time and keep \
the issue. Read any other refusal's message before you try anything else."""


START_ISSUE = """\
Starts the agent on another open issue of this run's repository that has the agent's label and waits on what you \
were following, e.g. an issue waiting for another's pull request to merge, once the merge job's report says it has. \
Your comments and label changes don't start another issue's agent, so use this rather than asking a human to mention \
the agent there. The server posts a notice on that issue quoting your reason and queues it, and the scheduler starts \
it when there is room, resuming its session. It refuses a pull request, a closed issue, one without the label, one \
already queued or running, then comment on it instead, without the trigger phrase, and more than 6 starts an hour a \
repository or one an issue in 30 minutes, status 429 with retryAfter. Say on your own issue which issue you started \
and why."""


class ToolError(Exception):
    """A tool's refusal, returned to the agent as a structured error: the HTTP status the API would answer, its message
    and, for a 429, when to try again."""

    def __init__(self, status: int, message: str, retry_after: Optional[str] = None):
        super().__init__(message)
        self.status = status
        self.retry_after = retry_after

    def as_dict(self) -> Dict:
        error = {"status": self.status, "message": str(self)}
        if self.retry_after:
            error["retryAfter"] = self.retry_after
        return {"error": error}


class Tools:
    """The tools, with the server's parts they wrap, any of which may be None when it isn't on: actions, the recovery
    actions, events, the status API's Events, scheduler, for the context bundle's cluster and GitHub clients, and
    client, a GitHub client for a repository."""

    def __init__(self, config: Config, actions=None, events=None, scheduler=None,
                 client: Optional[Callable[[str], object]] = None, clock: Callable[[], float] = time.time,
                 starter=None):
        self.config = config
        self.starter = starter
        self.actions = actions
        self.events = events
        self.scheduler = scheduler
        self.client = client
        self.clock = clock
        self.review_dir = os.path.join(config.data_dir, "daily-review")
        self._refreshed: Dict[str, float] = {}
        self._lock = threading.Lock()

    # --- the definitions

    def definitions(self) -> List[Dict]:
        tools = []
        if self.actions is not None:
            allowed = self.config.actions.allowed
            kinds = sorted({k for ks in allowed.values() for k in ks})
            tools.append({"name": "cluster_action", "description": CLUSTER_ACTION, "inputSchema": {
                "type": "object", "additionalProperties": False,
                "required": ["number", "action", "kind", "namespace", "name", "reason"],
                "properties": {
                    "number": NUMBER,
                    "action": {"type": "string", "enum": list(allowed)},
                    "kind": {"type": "string", "enum": kinds,
                             "description": "The kind, which the action must allow, see above."},
                    "namespace": {"type": "string", "pattern": NAMESPACE.pattern},
                    "name": {"type": "string", "pattern": NAME_PATTERN},
                    "reason": {"type": "string", "minLength": 1, "maxLength": 1000,
                               "description": "Why, with the evidence; the notice on the issue quotes it."},
                }}})
        if self.events is not None:
            tools.append({"name": "activities", "description": (
                "What the orchestration server's scheduler has running, queued and paused: each activity's priority, "
                "place in the queue and why it waits, what holds new runs back, and the cluster's room. Use it to see "
                "what other agents are working on before you change something they may be changing, or when an alert "
                "may share a cause with another's; tell that agent on its issue, without the trigger phrase."),
                "inputSchema": {"type": "object", "additionalProperties": False, "properties": {}}})
            tools.append({"name": "activity", "description": (
                "The activity an issue or pull request belongs to, a pull request joins the issue it closes: its "
                "state, priority, place in the queue, why it waits and its run."),
                "inputSchema": {"type": "object", "additionalProperties": False, "required": ["number"],
                                "properties": {"number": NUMBER, "repo": {
                                    "type": "string", "pattern": REPO_PATTERN,
                                    "description": "owner/repo, when not this run's repository."}}}})
        if self.starter is not None:
            tools.append({"name": "start_issue", "description": START_ISSUE, "inputSchema": {
                "type": "object", "additionalProperties": False, "required": ["number", "issue", "reason"],
                "properties": {
                    "number": NUMBER,
                    "issue": {"type": "integer", "minimum": 1, "maximum": 9999999999,
                              "description": "The issue to start the agent on, in this run's repository."},
                    "reason": {"type": "string", "minLength": 1, "maxLength": 1000,
                               "description": "Why it can start now, e.g. what merged; the notice on it quotes it."},
                }}})
        tools.append({"name": "issue_context", "description": (
            "The alert context bundle for an alert issue: the pods involved, their restarts and last termination, the "
            "namespace's or node's recent events, the containers' warning and error log lines, redacted, the Ready "
            "conditions of the namespace's HelmReleases and Kustomizations and the recent merges, with when it was "
            "gathered. Don't gather those again yourself. refresh true gathers it again now, without posting it, "
            "when the posted one is old or missing, at most once a minute an issue."),
            "inputSchema": {"type": "object", "additionalProperties": False, "required": ["number"],
                            "properties": {"number": NUMBER, "refresh": {"type": "boolean", "default": False}}}})
        if self.actions is not None:
            tools.append({"name": "recent_actions", "description": (
                "The recovery actions the server took, or in a dry run would have, in the last hours, newest first, "
                "filtered by namespace, kind and name: what, when, and the issue or pull request that asked, whose "
                "notice has the reason. Check it before you restart or reconcile something another agent just did. "
                "Kept since the server last started."),
                "inputSchema": {"type": "object", "additionalProperties": False, "properties": {
                    "namespace": {"type": "string", "pattern": NAMESPACE.pattern},
                    "kind": {"type": "string"},
                    "name": {"type": "string", "pattern": NAME_PATTERN},
                    "hours": {"type": "integer", "minimum": 1, "maximum": MAX_HOURS, "default": 24}}}})
        tools.append({"name": "daily_digest", "description": (
            "The latest daily review digest: agent activity, token use, repeated command shapes, the orchestration "
            "server's events and the observability sweep, compared with the day before."),
            "inputSchema": {"type": "object", "additionalProperties": False, "properties": {
                "format": {"type": "string", "enum": ["markdown", "json"], "default": "markdown"}}}})
        return tools

    # --- calling one

    def call(self, name: str, arguments: Optional[Dict], repository: Repository) -> Dict:
        """Runs a tool for the repository the caller's token maps to. Raises ToolError."""
        arguments = arguments or {}
        if not isinstance(arguments, dict):
            raise ToolError(400, "the arguments must be an object")
        handler = {t["name"]: getattr(self, t["name"]) for t in self.definitions()}.get(name)
        if handler is None:
            raise ToolError(404, f"there's no tool {name!r} on this server")
        try:
            return handler(repository, arguments)
        except GitHubError as e:
            raise ToolError(404 if e.status == 404 else 502, f"GitHub answered {e}")

    @staticmethod
    def _number(arguments: Dict) -> int:
        number = arguments.get("number")
        if isinstance(number, bool) or not isinstance(number, int) or not 0 < number < 10 ** 10:
            raise ToolError(400, "number is required, the issue or pull request number")
        return number

    def cluster_action(self, repository: Repository, arguments: Dict) -> Dict:
        number = self._number(arguments)
        body = {k: arguments.get(k) for k in ("action", "kind", "namespace", "name", "reason")}
        status, answer = self.actions.handle(repository, str(number), json.dumps(body).encode())
        if status != 200:
            raise ToolError(status, answer.get("message", ""), answer.get("retryAfter"))
        return answer

    def start_issue(self, repository: Repository, arguments: Dict) -> Dict:
        number = self._number(arguments)
        body = {k: arguments.get(k) for k in ("issue", "reason")}
        status, answer = self.starter.handle(repository, str(number), json.dumps(body).encode())
        if status not in (200, 202):
            raise ToolError(status, answer.get("message", ""), answer.get("retryAfter"))
        return answer

    def activities(self, repository: Repository, arguments: Dict) -> Dict:
        status, answer = self.events.status()
        if status != 200:
            raise ToolError(status, answer.get("message", ""))
        return answer

    def activity(self, repository: Repository, arguments: Dict) -> Dict:
        number = self._number(arguments)
        repo = arguments.get("repo") or repository.repo
        if not isinstance(repo, str) or not re.match(REPO_PATTERN, repo):
            raise ToolError(400, "repo must be owner/repo")
        status, answer = self.events.status(repo, number)
        if status != 200:
            raise ToolError(status, answer.get("message", ""))
        return answer

    def issue_context(self, repository: Repository, arguments: Dict) -> Dict:
        number = self._number(arguments)
        refresh = arguments.get("refresh", False)
        if not isinstance(refresh, bool):
            raise ToolError(400, "refresh must be true or false")
        if self.client is None:
            raise ToolError(503, "the server has no GitHub App to read the issue with")
        repo = repository.repo
        gh = self.client(repo)
        if not refresh:
            posted = self._posted_context(gh, repo, number, self.config.orchestrator_bot)
            if posted:
                return posted
        bundle = self.config.context_bundle
        if not bundle.enabled or self.scheduler is None:
            raise ToolError(404, f"{repo}#{number} has no alert context bundle, and contextBundle isn't turned on on "
                                 "this server to gather one")
        key = f"{repo.lower()}#{number}"
        now = self.clock()
        with self._lock:
            last = self._refreshed.get(key, 0)
            if now - last < REFRESH_SECONDS:
                when = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(last + REFRESH_SECONDS))
                raise ToolError(429, f"the context for {repo}#{number} was gathered less than a minute ago, try again "
                                     f"after {when}", when)
            self._refreshed = {k: t for k, t in self._refreshed.items() if now - t < REFRESH_SECONDS}
            self._refreshed[key] = now
        issue = gh.get(f"/repos/{repo}/issues/{number}")
        builder = Builder(bundle, self.scheduler.kube, self.scheduler.gh, self.scheduler.managed_repos(),
                          self.scheduler.safe, self.clock)
        text = builder.build(repo, number, issue.get("body") or "")
        log.info("gathered a fresh alert context bundle for %s, %s characters", key, len(text))
        return {"source": "gathered", "gatheredAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now)),
                "bundle": text}

    @staticmethod
    def _posted_context(gh, repo: str, number: int, bot: str) -> Optional[Dict]:
        """The latest context bundle the server posted on the issue, or None.

        Only the server's own comments count: the marker is plain text, anyone who can comment could post one, and
        the agent trusts the bundle rather than gathering the data again."""
        latest = None
        for c in gh.paginate(f"/repos/{repo}/issues/{number}/comments"):
            if (c.get("user") or {}).get("login") != bot:
                continue
            if (c.get("body") or "").startswith(CONTEXT_NOTICE):
                latest = c
        if latest is None:
            return None
        return {"source": "posted", "gatheredAt": latest.get("created_at", ""), "url": latest.get("html_url", ""),
                "bundle": latest["body"][len(CONTEXT_NOTICE):].lstrip("\n")}

    def recent_actions(self, repository: Repository, arguments: Dict) -> Dict:
        hours = arguments.get("hours", 24)
        if isinstance(hours, bool) or not isinstance(hours, int) or not 1 <= hours <= MAX_HOURS:
            raise ToolError(400, f"hours must be a whole number from 1 to {MAX_HOURS}")
        filters = {k: arguments.get(k) for k in ("namespace", "kind", "name") if arguments.get(k)}
        for k, v in filters.items():
            if not isinstance(v, str):
                raise ToolError(400, f"{k} must be a string")
        if "kind" in filters:
            kind = self.config.actions.lookup(filters["kind"])
            filters["kind"] = kind.kind if kind else filters["kind"]
        since = self.clock() - hours * 3600
        found = [a for a in self.actions.recent(since)
                 if all(str(a.get(k, "")).lower() == v.lower() for k, v in filters.items())]
        return {"since": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(since)), "actions": found}

    def daily_digest(self, repository: Repository, arguments: Dict) -> Dict:
        fmt = arguments.get("format", "markdown")
        if fmt not in ("markdown", "json"):
            raise ToolError(400, "format must be markdown or json")
        try:
            names = sorted(n for n in os.listdir(self.review_dir) if DIGEST_FILE.match(n))
        except OSError:
            names = []
        if not names:
            raise ToolError(404, "there's no daily digest yet: dailyReview isn't turned on, or hasn't run")
        with open(os.path.join(self.review_dir, names[-1]), encoding="utf-8") as f:
            digest = json.load(f)
        if fmt == "json":
            return {"date": digest.get("date", names[-1][:-5]), "digest": digest}
        from .review import markdown
        return {"date": digest.get("date", names[-1][:-5]), "markdown": markdown(digest)}
