"""The server's configuration, a JSON file the chart renders from its values, see the chart's values.yaml."""

import json
import re
from dataclasses import dataclass, field
from typing import List, Optional

REPO_PART = re.compile(r"^[A-Za-z0-9_.-]{1,100}$")
NAMESPACE = re.compile(r"^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$")


def valid_repo_part(part: str) -> bool:
    """An owner or repository name, as GitHub allows them, never . or .., so it is safe as a path part."""
    return bool(REPO_PART.match(part)) and part not in (".", "..")


@dataclass
class Repository:
    """A repository the server watches, and the runner namespace whose agent works on it."""

    repo: str
    namespace: str
    service_account: str = "claude-runner-sa"
    # Nudge the agent about unanswered comments and failed runs
    watch: bool = True
    # Merge the agent's approved pull requests, only once the repository's claude.yaml passes merge-on-approval: false
    merge: bool = False
    # Path prefixes in this repository that make up the orchestrator's own release, e.g. its chart or the apps.yaml that
    # pins its imageTag. Once a pull request touching one is merged and its runs on the default branch are watched, an
    # issue asks the agent to check the new orchestrator rolled out and works, issue #165
    self_paths: List[str] = field(default_factory=list)

    @property
    def owner(self) -> str:
        return self.repo.split("/", 1)[0]

    @property
    def name(self) -> str:
        return self.repo.split("/", 1)[1]


DEFAULT_DENIED_NAMESPACES = ["kube-system", "kube-public", "kube-node-lease", "flux-system", "vault",
                             "external-secrets", "kyverno"]


@dataclass
class Actions:
    """The recovery actions API, issue #136: restarts, deletes Flux or a controller recreates, reconciles and suspends,
    never a change to an object's settings. Off unless enabled, and a dry run until dry_run is false."""

    enabled: bool = False
    # Logs and posts "would ..." notices without acting. The server's own dryRun makes it a dry run too
    dry_run: bool = True
    # Never acted on, as well as the server's own namespace and every repository's runner namespace
    denied_namespaces: List[str] = field(default_factory=lambda: list(DEFAULT_DENIED_NAMESPACES))
    max_per_hour: int = 10
    # At most max_per_object actions on one object in per_object_window_minutes, by default once a minute, issue #144.
    # The older maxPerObjectPerHour is max_per_object in a 60 minute window
    max_per_object: int = 1
    per_object_window_minutes: int = 1
    # A suspend that lasts longer than this gets a reminder on its issue, then again every this many hours
    suspend_reminder_hours: int = 24


@dataclass
class Config:
    repositories: List[Repository]
    actions: Actions = field(default_factory=Actions)
    agent_bot: str = "pc-dae-claude-agent[bot]"
    orchestrator_bot: str = "pc-dae-claude-orchestrator[bot]"
    trigger_phrase: str = "@claude"
    label: str = "claude"
    branch_prefix: str = "claude/"
    # The repositories' workflow that calls claude-agent.yaml
    agent_workflow: str = "claude.yaml"
    poll_seconds: int = 300
    merge_poll_seconds: int = 60
    # Log what it would do, without commenting, rerunning or merging
    dry_run: bool = True
    # How long a human's comment can go unanswered, with no agent run for it, before the agent is nudged
    nudge_after_minutes: int = 15
    # Comments older than this are left alone, so a first poll doesn't nudge about old conversations
    lookback_hours: int = 72
    max_reruns: int = 2
    # How long an agent run's job can stay queued, with none of its jobs in progress, before it is cancelled and rerun,
    # up to max_reruns attempts, e.g. when GitHub holds a job back from a runner scale set. 0 turns it off
    queued_rerun_minutes: int = 10
    # Issues with this label as well as the agent's are alerts, issue #144: when the alert workflow's still firing
    # comment shows it fired more than alert_renudge_minutes after the agent last answered, with no agent run going and
    # no open pull request referring to it, the agent is nudged, once per still firing count, up to alert_renudge_max
    # times per issue, then a notice asks a human to look. alert_renudge_max 0 turns it off
    alert_label: str = "alert"
    alert_renudge_minutes: int = 60
    alert_renudge_max: int = 3
    # How long after an approval the agent's runs and the workflow runs on the approved commit can still be going before
    # a notice says the merge is still waiting, issue #165. It keeps waiting, and fails only on a failed run, or when
    # they are still going merge_give_up_minutes after the approval. A merge that gave up merges on a later poll once
    # every run has passed, while the approval still stands on the head commit
    merge_wait_minutes: int = 60
    merge_give_up_minutes: int = 360
    merge_watch_minutes: int = 60
    settle_polls: int = 4
    transient_pattern: str = (
        r"runner has received a shutdown signal|lost communication with the server|runner .*(lost|went offline)|"
        r"the operation was canceled|connection reset by peer|connection timed out|i/o timeout|"
        r"tls handshake timeout|temporary failure in name resolution|could not resolve host|no such host|"
        r"econnreset|etimedout|eai_again|socket hang up|502 bad gateway|503 service unavailable|"
        r"504 gateway time-?out|toomanyrequests|too many requests|rate limit exceeded|net/http: request canceled"
    )
    data_dir: str = "/data"
    listen_port: int = 8080
    session_audience: str = "claude-session-store"
    max_session_mb: int = 64
    session_retention_days: int = 30
    github_api: str = "https://api.github.com"
    github_server: str = "https://github.com"
    # The RUNNER_PREFIX Actions variable value that means this cluster: it acts only on the repositories whose
    # variable, the repository's, else the organisation's, is this. Unset, "" and local all mean the kind cluster, as
    # bin/runner-prefix.sh and the workflows' runs-on treat them
    runner_prefix: str = "local"

    def repository(self, repo: str) -> Optional[Repository]:
        for r in self.repositories:
            if r.repo.lower() == repo.lower():
                return r
        return None

    def repository_for(self, namespace: str, service_account: str) -> Optional[Repository]:
        """The repository a runner's namespace and ServiceAccount serve, from configuration, not the name."""
        for r in self.repositories:
            if r.namespace == namespace and r.service_account == service_account:
                return r
        return None


_KEYS = {
    "agentBot": "agent_bot",
    "orchestratorBot": "orchestrator_bot",
    "triggerPhrase": "trigger_phrase",
    "label": "label",
    "branchPrefix": "branch_prefix",
    "agentWorkflow": "agent_workflow",
    "pollSeconds": "poll_seconds",
    "mergePollSeconds": "merge_poll_seconds",
    "dryRun": "dry_run",
    "nudgeAfterMinutes": "nudge_after_minutes",
    "lookbackHours": "lookback_hours",
    "maxReruns": "max_reruns",
    "queuedRerunMinutes": "queued_rerun_minutes",
    "alertLabel": "alert_label",
    "alertRenudgeMinutes": "alert_renudge_minutes",
    "alertRenudgeMax": "alert_renudge_max",
    "mergeWaitMinutes": "merge_wait_minutes",
    "mergeGiveUpMinutes": "merge_give_up_minutes",
    "mergeWatchMinutes": "merge_watch_minutes",
    "settlePolls": "settle_polls",
    "transientPattern": "transient_pattern",
    "dataDir": "data_dir",
    "listenPort": "listen_port",
    "sessionAudience": "session_audience",
    "maxSessionMB": "max_session_mb",
    "sessionRetentionDays": "session_retention_days",
    "githubApi": "github_api",
    "githubServer": "github_server",
    "runnerPrefix": "runner_prefix",
}


RUNNER_PREFIX = re.compile(r"^[a-z0-9]([-a-z0-9]*[a-z0-9])?$")


def runner_prefix(value: Optional[str]) -> str:
    """A RUNNER_PREFIX value, None when unset, normalised: unset, "" and local all mean the kind cluster, local."""
    value = (value or "").strip()
    return value or "local"


def parse(data: dict) -> Config:
    repos = []
    seen = set()
    for item in data.get("repositories") or []:
        repo = item.get("repo", "")
        parts = repo.split("/")
        if len(parts) != 2 or not all(valid_repo_part(p) for p in parts):
            raise ValueError(f"repository {repo!r} isn't owner/name")
        namespace = item.get("namespace", "")
        if not NAMESPACE.match(namespace):
            raise ValueError(f"repository {repo}'s namespace {namespace!r} isn't a namespace name")
        if repo.lower() in seen:
            raise ValueError(f"repository {repo} is listed twice")
        seen.add(repo.lower())
        self_paths = item.get("selfPaths") or []
        if not isinstance(self_paths, list) or not all(isinstance(x, str) and x.strip() for x in self_paths):
            raise ValueError(f"repository {repo}'s selfPaths must be a list of paths")
        repos.append(
            Repository(
                repo=repo,
                namespace=namespace,
                service_account=item.get("serviceAccount", "claude-runner-sa"),
                watch=bool(item.get("watch", True)),
                merge=bool(item.get("merge", False)),
                self_paths=[x.strip().lstrip("/") for x in self_paths],
            )
        )
    kwargs = {"actions": parse_actions(data.get("actions") or {})}
    for key, attr in _KEYS.items():
        if key in data and data[key] is not None:
            kwargs[attr] = data[key]
    config = Config(repositories=repos, **kwargs)
    if config.trigger_phrase == "":
        raise ValueError("triggerPhrase is empty")
    for key in ("alert_renudge_minutes", "alert_renudge_max"):
        value = getattr(config, key)
        if not isinstance(value, int) or isinstance(value, bool) or value < 0:
            raise ValueError(f"{key} must be a whole number, 0 or above, not {value!r}")
    for key in ("merge_wait_minutes", "merge_give_up_minutes"):
        value = getattr(config, key)
        if not isinstance(value, int) or isinstance(value, bool) or value < 1:
            raise ValueError(f"{key} must be a whole number above 0, not {value!r}")
    if config.merge_give_up_minutes < config.merge_wait_minutes:
        raise ValueError(f"mergeGiveUpMinutes, {config.merge_give_up_minutes}, is less than mergeWaitMinutes, "
                         f"{config.merge_wait_minutes}")
    config.runner_prefix = runner_prefix(str(config.runner_prefix))
    if not RUNNER_PREFIX.match(config.runner_prefix):
        raise ValueError(f"runnerPrefix {config.runner_prefix!r} isn't a runner prefix, e.g. local or aws")
    return config


_ACTION_KEYS = {
    "enabled": "enabled",
    "dryRun": "dry_run",
    "deniedNamespaces": "denied_namespaces",
    "maxPerHour": "max_per_hour",
    "maxPerObject": "max_per_object",
    "perObjectWindowMinutes": "per_object_window_minutes",
    "suspendReminderHours": "suspend_reminder_hours",
}


def parse_actions(data: dict) -> Actions:
    data = dict(data)
    if data.get("maxPerObjectPerHour") is not None:
        # The older setting, before the window could be set, issue #144
        if data.get("maxPerObject") is not None or data.get("perObjectWindowMinutes") is not None:
            raise ValueError("actions: set maxPerObject and perObjectWindowMinutes, or the older maxPerObjectPerHour, "
                             "not both")
        data["maxPerObject"] = data["maxPerObjectPerHour"]
        data["perObjectWindowMinutes"] = 60
    data.pop("maxPerObjectPerHour", None)
    unknown = set(data) - set(_ACTION_KEYS)
    if unknown:
        raise ValueError(f"actions has unknown keys {sorted(unknown)}")
    kwargs = {attr: data[key] for key, attr in _ACTION_KEYS.items() if data.get(key) is not None}
    actions = Actions(**kwargs)
    actions.enabled = actions.enabled is True
    # Anything but an explicit false is a dry run
    actions.dry_run = actions.dry_run is not False
    for ns in actions.denied_namespaces:
        if not NAMESPACE.match(str(ns)):
            raise ValueError(f"actions.deniedNamespaces: {ns!r} isn't a namespace name")
    for key in ("max_per_hour", "max_per_object", "per_object_window_minutes", "suspend_reminder_hours"):
        value = getattr(actions, key)
        if not isinstance(value, int) or isinstance(value, bool) or value < 1:
            raise ValueError(f"actions.{key} must be a whole number above 0, not {value!r}")
    return actions


def load(path: str) -> Config:
    with open(path, encoding="utf-8") as f:
        return parse(json.load(f))
