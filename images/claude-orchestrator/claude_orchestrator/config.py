"""The server's configuration, a JSON file the chart renders from its values, see the chart's values.yaml."""

import json
import re
from dataclasses import dataclass, field
from typing import Dict, List, Optional, Tuple

from .context import BundleConfig, parse_bundle

REPO_PART = re.compile(r"^[A-Za-z0-9_.-]{1,100}$")
NAMESPACE = re.compile(r"^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$")
# A file named VERSION at any depth, e.g. images/arc-runner/VERSION, issue #182
DEFAULT_VERSION_FILES = ("VERSION", "*/VERSION")
# The repository's file, read from its base branch, that groups its files into components, issue #189
DEFAULT_COMPONENTS_FILE = ".github/merge-components.json"
# The file, at the merge commit, whose text is the server's version a self-merge releases, issue #253
DEFAULT_SELF_VERSION_FILE = "images/claude-orchestrator/VERSION"
# How a self-merge's rollout is checked, issue #253: the new server checks itself, or an agent run does
ROLLOUT_CHECKS = ("self", "agent")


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
    # The file, read at the merge commit, whose text is the server version a merge touching a selfPath releases, issue
    # #253. When the repository hasn't got it, e.g. a configuration repository, only the HelmRelease and the merges
    # are checked
    self_version_file: str = DEFAULT_SELF_VERSION_FILE
    # Glob patterns, fnmatch's, where * also matches /, of the repository's image version files. Before merging, a pull
    # request that changes one the base branch has also changed since the pull request's merge base isn't merged, as its
    # version checks ran against a base without that release, and the agent is asked to rebase it, issue #182
    version_files: List[str] = field(default_factory=lambda: list(DEFAULT_VERSION_FILES))
    # A JSON file in the repository, read from the base branch's head, {"components": {name: regex}}, that groups its
    # files into components, e.g. by bin/ci-changes.sh's groups. Before merging, a pull request that changes a file, or
    # a component's files, that the base branch has also changed since the pull request's merge base isn't merged, as
    # its checks ran without the base's change, and the agent is asked to rebase it, issue #189. A repository without
    # the file has only the files both changed checked, "" turns both checks off
    components_file: str = DEFAULT_COMPONENTS_FILE
    # The namespace and ServiceAccount of the repository's general runners, arc-<owner>-<repository>-runners, where the
    # notify job of claude-agent.yaml runs and sends its events from, issue #204. Empty, the default, refuses the
    # repository's events, so its claude.yaml runs the agent directly
    events_namespace: str = ""
    events_service_account: str = "arc-runner-sa"

    @property
    def owner(self) -> str:
        return self.repo.split("/", 1)[0]

    @property
    def name(self) -> str:
        return self.repo.split("/", 1)[1]


# Never acted on, whatever the configuration says: config.actions.deniedNamespaces must name each of them, issue #166
DEFAULT_DENIED_NAMESPACES = ["kube-system", "kube-public", "kube-node-lease", "flux-system", "vault",
                             "external-secrets", "kyverno"]
MANDATORY_DENIED_NAMESPACES = tuple(DEFAULT_DENIED_NAMESPACES)

KIND_NAME = re.compile(r"^[A-Z][A-Za-z0-9]{0,62}$")
API_PATH = re.compile(r"^/api/v1$|^/apis/([a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?)/v[0-9]+((alpha|beta)[0-9]+)?$")
PLURAL = re.compile(r"^[a-z][a-z0-9]{0,62}$")
ALIAS = re.compile(r"^[a-z][a-z0-9]{0,62}$")


@dataclass(frozen=True)
class Kind:
    kind: str
    api: str  # the API group's path, e.g. /apis/apps/v1
    plural: str
    aliases: Tuple[str, ...] = ()

    def path(self, namespace: str, name: str = "") -> str:
        return f"{self.api}/namespaces/{namespace}/{self.plural}" + (f"/{name}" if name else "")

    @property
    def group(self) -> str:
        """The API group, "" for the core group, as RBAC and admission requests name it."""
        return "" if self.api == "/api/v1" else self.api.split("/")[2]

    @property
    def resource(self) -> str:
        """group/plural, as the chart's admission policy names it, e.g. apps/deployments or /pods."""
        return f"{self.group}/{self.plural}"


# The kinds the actions may name, issue #166: config.actions.kinds adds to these, or replaces one, by its kind
DEFAULT_KINDS: Dict[str, Kind] = {k.kind: k for k in [
    Kind("Deployment", "/apis/apps/v1", "deployments", ("deploy",)),
    Kind("StatefulSet", "/apis/apps/v1", "statefulsets", ("sts",)),
    Kind("DaemonSet", "/apis/apps/v1", "daemonsets", ("ds",)),
    Kind("ReplicaSet", "/apis/apps/v1", "replicasets", ("rs",)),
    Kind("Pod", "/api/v1", "pods", ("po",)),
    Kind("Service", "/api/v1", "services", ("svc",)),
    Kind("Job", "/apis/batch/v1", "jobs", ()),
    Kind("Kustomization", "/apis/kustomize.toolkit.fluxcd.io/v1", "kustomizations", ("ks",)),
    Kind("HelmRelease", "/apis/helm.toolkit.fluxcd.io/v2", "helmreleases", ("hr",)),
    Kind("GitRepository", "/apis/source.toolkit.fluxcd.io/v1", "gitrepositories", ("gitrepo",)),
    Kind("OCIRepository", "/apis/source.toolkit.fluxcd.io/v1", "ocirepositories", ("ocirepo",)),
    Kind("HelmRepository", "/apis/source.toolkit.fluxcd.io/v1", "helmrepositories", ("helmrepo",)),
    Kind("HelmChart", "/apis/source.toolkit.fluxcd.io/v1", "helmcharts", ("hc",)),
    Kind("PushSecret", "/apis/external-secrets.io/v1alpha1", "pushsecrets", ()),
]}

# The built-in verbs, and the kinds each is on for by default, today's behaviour. config.actions.allowed chooses which
# are on and for which kinds, but only within VALID: it can't add a verb, so it can't add a kind of change
DEFAULT_ALLOWED: Dict[str, Tuple[str, ...]] = {
    "restart": ("Deployment", "StatefulSet", "DaemonSet"),
    "delete": ("Pod", "Job", "ReplicaSet", "Deployment", "StatefulSet", "DaemonSet", "Service"),
    "reconcile": ("Kustomization", "HelmRelease", "GitRepository", "OCIRepository", "HelmRepository", "HelmChart"),
    "force": ("HelmRelease",),
    "suspend": ("Kustomization", "HelmRelease"),
    "resume": ("Kustomization", "HelmRelease"),
    "uninstall-without-hooks": ("HelmRelease",),
    "delete-custom-resources": ("HelmRelease",),
    # Issue #242: an object a removed HelmRelease or Kustomization left behind, e.g. a Helm hook, which Helm doesn't
    # delete on uninstall
    "delete-orphaned": ("PushSecret", "Job"),
}
VERBS = tuple(DEFAULT_ALLOWED)

FLUX_GROUP = re.compile(r"^[a-z0-9-]+\.toolkit\.fluxcd\.io$")
# What delete may never be on, whatever the configuration says: Secrets, volumes and the objects that grant access or
# hold the cluster's own configuration, and Flux's objects, whose deletion prunes or uninstalls what they manage
UNDELETABLE = {"/secrets", "/configmaps", "/persistentvolumeclaims", "/persistentvolumes", "/namespaces",
               "/serviceaccounts", "/nodes", "/resourcequotas", "/limitranges"}
UNDELETABLE_GROUPS = {"rbac.authorization.k8s.io", "admissionregistration.k8s.io", "apiextensions.k8s.io",
                      "apiregistration.k8s.io", "authentication.k8s.io", "authorization.k8s.io",
                      "certificates.k8s.io", "storage.k8s.io", "policy", "kyverno.io"}


def valid_for(verb: str, kind: Kind) -> Optional[str]:
    """None when verb may be on for kind, else why not. Checked on the kind's API group and plural, never its name, so
    renaming a kind can't widen a verb. The chart's _helpers.tpl claude-orchestrator.validFor is the same rule."""
    group, plural = kind.group, kind.plural
    if verb == "restart":
        if group == "apps" and plural in ("deployments", "statefulsets", "daemonsets"):
            return None
        return "restart is only for a Deployment, StatefulSet or DaemonSet, apps/v1, whose pod template it annotates"
    if verb in ("delete", "delete-orphaned"):
        if kind.resource in UNDELETABLE or group in UNDELETABLE_GROUPS or FLUX_GROUP.match(group):
            return (f"{verb} is never for a Secret, ConfigMap, PVC, PV, Namespace, ServiceAccount, RBAC, admission, "
                    "storage or policy object, or a Flux object, whose deletion prunes what it manages")
        return None
    if verb in ("reconcile", "suspend", "resume"):
        if FLUX_GROUP.match(group):
            return None
        return f"{verb} is only for a Flux object, a *.toolkit.fluxcd.io kind"
    if verb in ("force", "uninstall-without-hooks", "delete-custom-resources"):
        if group == "helm.toolkit.fluxcd.io" and plural == "helmreleases":
            return None
        return f"{verb} is only for a HelmRelease, helm.toolkit.fluxcd.io"
    return f"{verb} isn't a built-in verb, only {', '.join(VERBS)}"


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
    # The kinds the actions may name, by kind, issue #166
    kinds: Dict[str, Kind] = field(default_factory=lambda: dict(DEFAULT_KINDS))
    # Each verb that is on, and the kinds it is on for, issue #166. A verb that isn't here is off
    allowed: Dict[str, Tuple[str, ...]] = field(default_factory=lambda: dict(DEFAULT_ALLOWED))

    def lookup(self, name: str) -> Optional[Kind]:
        """The kind a request names, by its kind, plural or an alias, in any case, with or without its group."""
        name = name.lower().split(".", 1)[0]
        for kind in self.kinds.values():
            if name in (kind.kind.lower(), kind.plural, *kind.aliases):
                return kind
        return None


# The give-ups that raise an issue for the agent, issue #252, by their giveUpIssues.kinds key
GIVE_UP_KINDS = ("merge", "queuedRerun", "failedRerun", "stillFiring")


@dataclass
class GiveUpIssues:
    """Issues for the agent when the server gives up, issue #252: a merge still waiting mergeGiveUpMinutes after its
    approval, merge, an agent run's job still queued after maxReruns, queuedRerun, an agent run still failing after
    maxReruns, failedRerun, and an alert still firing after alertRenudgeMax nudges, stillFiring. Each still posts its
    notice, which links the issue. One issue per kind and issue or pull request: a give-up while it is open nudges the
    agent on it, one that closed less than reopen_hours ago is reopened, and at most max_per_day issues, reopens and
    nudges are raised a day, UTC."""

    enabled: bool = True
    max_per_day: int = 10
    reopen_hours: int = 24
    kinds: Dict[str, bool] = field(default_factory=lambda: {k: True for k in GIVE_UP_KINDS})

    def on(self, kind: str) -> bool:
        return self.enabled and self.kinds.get(kind, True)


# The daily review's issue label, and its scheduler class's name, issue #250
DAILY_REVIEW_LABEL = "daily-review"
HHMM = re.compile(r"^([01][0-9]|2[0-3]):[0-5][0-9]$")
MODEL_NAME = re.compile(r"^[a-z0-9][a-z0-9.-]{0,39}$")
LABEL_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9 ._:-]{0,49}$")


@dataclass
class DailyReview:
    """The daily review, issue #250: a digest of the last day's agent activity, the server's events and an
    observability sweep, built in code, for one low-priority agent run. Off unless enabled, see review.py."""

    enabled: bool = False
    # When it runs each day, HH:MM, UTC
    time: str = "06:00"
    # The most issues the agent may raise from one review, in its instructions
    max_issues: int = 3
    # The agent's model for the review, a name from claude-agent.yaml's models, put on the issue as a model:<name>
    # label, "" for the workflow's default
    model: str = "sonnet"
    # The scheduler class it adds, before the last class, when the rules have none named daily-review: below issue's
    # 100, so the review only runs when there is room
    priority: int = 50
    # Logs the digest and opens no issue. The server's own dryRun makes it one too
    dry_run: bool = False
    # The repository its issue is opened on, one of repositories, the first when empty
    repo: str = ""
    label: str = DAILY_REVIEW_LABEL
    # New Relic, for the observability sweep, only run when the account and the NEW_RELIC_API_KEY environment
    # variable are set. cluster is the cluster's name in New Relic, clusterName, or cluster_name on logs
    newrelic_account: str = ""
    newrelic_region: str = "US"
    newrelic_cluster: str = ""


@dataclass
class Config:
    repositories: List[Repository]
    actions: Actions = field(default_factory=Actions)
    give_up_issues: GiveUpIssues = field(default_factory=GiveUpIssues)
    daily_review: DailyReview = field(default_factory=DailyReview)
    agent_bot: str = "pc-dae-claude-agent[bot]"
    orchestrator_bot: str = "pc-dae-claude-orchestrator[bot]"
    trigger_phrase: str = "@claude"
    label: str = "claude"
    branch_prefix: str = "claude/"
    # The repositories' workflow that calls claude-agent.yaml
    agent_workflow: str = "claude.yaml"
    # The repositories' workflow that calls claude-reviewer.yaml, whose runs a merge doesn't wait for: an approval
    # cancels the review in progress, issue #235, and a review is advice, not a check. Empty to wait for them
    reviewer_workflow: str = "claude-review.yaml"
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
    # After merging a pull request that touches a selfPath, issue #253: self, the server records the version it
    # expects, and the new server checks its own version, its HelmRelease and that it resumed the merges in progress,
    # posting a notice on the pull request, and raises an issue for the agent only when a check fails, or the version
    # hasn't rolled out rollout_timeout_minutes after the merge. agent, an issue asks the agent to check it every time
    rollout_check: str = "self"
    rollout_timeout_minutes: int = 90
    # The server's own HelmRelease, in its own namespace, whose Ready condition the self check reads. "" skips it
    rollout_helm_release: str = "claude-orchestrator"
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
    # The events API, issue #204: the audience of the notify job's projected ServiceAccount token
    events_audience: str = "claude-orchestrator-events"
    # The scheduler's rules, a JSON file from its own ConfigMap, read again whenever it changes, see scheduler.py. Not in
    # config.json, so a change to the rules doesn't restart the server, and older releases never see its keys
    scheduler_file: str = "/etc/claude-orchestrator-scheduler/scheduler.json"
    # The alert context bundle, issue #251, posted on an alert issue before the scheduler starts the agent on it
    context_bundle: BundleConfig = field(default_factory=BundleConfig)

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

    def events_repository_for(self, namespace: str, service_account: str) -> Optional[Repository]:
        """The repository whose notify job runs in a general runner's namespace with its ServiceAccount, issue #204."""
        for r in self.repositories:
            if r.events_namespace and r.events_namespace == namespace and r.events_service_account == service_account:
                return r
        return None


_KEYS = {
    "agentBot": "agent_bot",
    "orchestratorBot": "orchestrator_bot",
    "triggerPhrase": "trigger_phrase",
    "label": "label",
    "branchPrefix": "branch_prefix",
    "agentWorkflow": "agent_workflow",
    "reviewerWorkflow": "reviewer_workflow",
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
    "rolloutCheck": "rollout_check",
    "rolloutTimeoutMinutes": "rollout_timeout_minutes",
    "rolloutHelmRelease": "rollout_helm_release",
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
    "eventsAudience": "events_audience",
    "schedulerFile": "scheduler_file",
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
        self_version_file = item.get("selfVersionFile")
        if self_version_file is None:
            self_version_file = DEFAULT_SELF_VERSION_FILE
        if (not isinstance(self_version_file, str) or not self_version_file.strip()
                or ".." in self_version_file.split("/")):
            raise ValueError(f"repository {repo}'s selfVersionFile must be a path in the repository")
        version_files = item.get("versionFiles")
        if version_files is None:
            version_files = list(DEFAULT_VERSION_FILES)
        if not isinstance(version_files, list) or not all(isinstance(x, str) and x.strip() for x in version_files):
            raise ValueError(f"repository {repo}'s versionFiles must be a list of glob patterns")
        components_file = item.get("componentsFile")
        if components_file is None:
            components_file = DEFAULT_COMPONENTS_FILE
        if not isinstance(components_file, str) or ".." in components_file.split("/"):
            raise ValueError(f"repository {repo}'s componentsFile must be a path in the repository, or \"\"")
        events_namespace = item.get("eventsNamespace") or ""
        if events_namespace and not NAMESPACE.match(events_namespace):
            raise ValueError(f"repository {repo}'s eventsNamespace {events_namespace!r} isn't a namespace name")
        events_service_account = item.get("eventsServiceAccount") or "arc-runner-sa"
        if not NAMESPACE.match(events_service_account):
            raise ValueError(f"repository {repo}'s eventsServiceAccount {events_service_account!r} isn't a "
                             "ServiceAccount name")
        repos.append(
            Repository(
                repo=repo,
                namespace=namespace,
                service_account=item.get("serviceAccount", "claude-runner-sa"),
                watch=bool(item.get("watch", True)),
                merge=bool(item.get("merge", False)),
                self_paths=[x.strip().lstrip("/") for x in self_paths],
                self_version_file=self_version_file.strip().lstrip("/"),
                version_files=[x.strip().lstrip("/") for x in version_files],
                components_file=components_file.strip().lstrip("/"),
                events_namespace=events_namespace,
                events_service_account=events_service_account,
            )
        )
    kwargs = {"actions": parse_actions(data.get("actions") or {}),
              "give_up_issues": parse_give_up_issues(data.get("giveUpIssues") or {}),
              "context_bundle": parse_bundle(data.get("contextBundle")),
              "daily_review": parse_daily_review(data.get("dailyReview") or {}, repos)}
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
    if config.rollout_check not in ROLLOUT_CHECKS:
        raise ValueError(f"rolloutCheck must be one of {', '.join(ROLLOUT_CHECKS)}, not {config.rollout_check!r}")
    value = config.rollout_timeout_minutes
    if not isinstance(value, int) or isinstance(value, bool) or value < 1:
        raise ValueError(f"rolloutTimeoutMinutes must be a whole number above 0, not {value!r}")
    if not isinstance(config.rollout_helm_release, str) or (
            config.rollout_helm_release and not NAMESPACE.match(config.rollout_helm_release)):
        raise ValueError(f"rolloutHelmRelease {config.rollout_helm_release!r} isn't a HelmRelease name, or \"\"")
    if not isinstance(config.events_audience, str) or not config.events_audience.strip():
        raise ValueError("eventsAudience is empty")
    if config.events_audience == config.session_audience:
        raise ValueError("eventsAudience must differ from sessionAudience, so a session store token can't send events")
    seen_events = {(r.namespace, r.service_account) for r in repos}
    for r in repos:
        if r.events_namespace:
            identity = (r.events_namespace, r.events_service_account)
            if identity in seen_events:
                raise ValueError(f"repository {r.repo}'s eventsNamespace and eventsServiceAccount are a Claude "
                                 "runner's or another repository's, each repository's events need their own")
            seen_events.add(identity)
    config.runner_prefix = runner_prefix(str(config.runner_prefix))
    if not RUNNER_PREFIX.match(config.runner_prefix):
        raise ValueError(f"runnerPrefix {config.runner_prefix!r} isn't a runner prefix, e.g. local or aws")
    return config


def whole(value, minimum: int) -> bool:
    return isinstance(value, int) and not isinstance(value, bool) and value >= minimum


def parse_give_up_issues(data: dict) -> GiveUpIssues:
    """config.giveUpIssues, issue #252: {enabled, maxPerDay, reopenHours, kinds: {merge, queuedRerun, failedRerun,
    stillFiring}}, each key optional."""
    if not isinstance(data, dict):
        raise ValueError("giveUpIssues must be a map")
    unknown = set(data) - {"enabled", "maxPerDay", "reopenHours", "kinds"}
    if unknown:
        raise ValueError(f"giveUpIssues has unknown keys: {', '.join(sorted(unknown))}")
    result = GiveUpIssues()
    if data.get("enabled") is not None:
        if not isinstance(data["enabled"], bool):
            raise ValueError(f"giveUpIssues.enabled must be true or false, not {data['enabled']!r}")
        result.enabled = data["enabled"]
    if data.get("maxPerDay") is not None:
        if not whole(data["maxPerDay"], 0):
            raise ValueError(f"giveUpIssues.maxPerDay must be a whole number, 0 or above, not {data['maxPerDay']!r}")
        result.max_per_day = data["maxPerDay"]
    if data.get("reopenHours") is not None:
        if not whole(data["reopenHours"], 0):
            raise ValueError(f"giveUpIssues.reopenHours must be a whole number, 0 or above, not "
                             f"{data['reopenHours']!r}")
        result.reopen_hours = data["reopenHours"]
    kinds = data.get("kinds") or {}
    if not isinstance(kinds, dict):
        raise ValueError("giveUpIssues.kinds must be a map")
    for kind, on in kinds.items():
        if kind not in GIVE_UP_KINDS:
            raise ValueError(f"giveUpIssues.kinds.{kind} isn't a give-up, one of {', '.join(GIVE_UP_KINDS)}")
        if not isinstance(on, bool):
            raise ValueError(f"giveUpIssues.kinds.{kind} must be true or false, not {on!r}")
        result.kinds[kind] = on
    return result


_ACTION_KEYS = {
    "enabled": "enabled",
    "dryRun": "dry_run",
    "deniedNamespaces": "denied_namespaces",
    "maxPerHour": "max_per_hour",
    "maxPerObject": "max_per_object",
    "perObjectWindowMinutes": "per_object_window_minutes",
    "suspendReminderHours": "suspend_reminder_hours",
}
# Parsed by parse_kinds and parse_allowed, issue #166
_ACTION_TABLES = {"kinds", "allowed"}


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
    unknown = set(data) - set(_ACTION_KEYS) - _ACTION_TABLES
    if unknown:
        raise ValueError(f"actions has unknown keys {sorted(unknown)}")
    kwargs = {attr: data[key] for key, attr in _ACTION_KEYS.items() if data.get(key) is not None}
    kwargs["kinds"] = parse_kinds(data.get("kinds"))
    kwargs["allowed"] = parse_allowed(data.get("allowed"), kwargs["kinds"])
    actions = Actions(**kwargs)
    actions.enabled = actions.enabled is True
    # Anything but an explicit false is a dry run
    actions.dry_run = actions.dry_run is not False
    for ns in actions.denied_namespaces:
        if not NAMESPACE.match(str(ns)):
            raise ValueError(f"actions.deniedNamespaces: {ns!r} isn't a namespace name")
    missing = [ns for ns in MANDATORY_DENIED_NAMESPACES if ns not in actions.denied_namespaces]
    if missing:
        mandatory = ", ".join(MANDATORY_DENIED_NAMESPACES)
        raise ValueError(f"actions.deniedNamespaces doesn't name {', '.join(missing)}: the cluster's system, Flux's, "
                         f"secrets' and policy namespaces are always denied, list {mandatory} as well as any others")
    for key in ("max_per_hour", "max_per_object", "per_object_window_minutes", "suspend_reminder_hours"):
        value = getattr(actions, key)
        if not isinstance(value, int) or isinstance(value, bool) or value < 1:
            raise ValueError(f"actions.{key} must be a whole number above 0, not {value!r}")
    return actions


_DAILY_REVIEW_KEYS = {"enabled": "enabled", "time": "time", "maxIssues": "max_issues", "model": "model",
                      "priority": "priority", "dryRun": "dry_run", "repo": "repo", "label": "label"}
_NEWRELIC_KEYS = {"accountId": "newrelic_account", "region": "newrelic_region", "cluster": "newrelic_cluster"}


def parse_daily_review(data: dict, repos: List[Repository]) -> DailyReview:
    """config.dailyReview, issue #250, checked, so a typo stops the server rather than being ignored."""
    if not isinstance(data, dict):
        raise ValueError("dailyReview must be an object")
    unknown = set(data) - set(_DAILY_REVIEW_KEYS) - {"newRelic"}
    if unknown:
        raise ValueError(f"dailyReview has unknown keys {sorted(unknown)}")
    kwargs = {attr: data[key] for key, attr in _DAILY_REVIEW_KEYS.items() if data.get(key) is not None}
    newrelic = data.get("newRelic") or {}
    if not isinstance(newrelic, dict) or set(newrelic) - set(_NEWRELIC_KEYS):
        raise ValueError(f"dailyReview.newRelic may only have {sorted(_NEWRELIC_KEYS)}")
    kwargs.update({attr: str(newrelic[key]) for key, attr in _NEWRELIC_KEYS.items() if newrelic.get(key) is not None})
    review = DailyReview(**kwargs)
    for key in ("enabled", "dry_run"):
        if not isinstance(getattr(review, key), bool):
            raise ValueError(f"dailyReview.{key} must be true or false")
    if not isinstance(review.time, str) or not HHMM.match(review.time):
        raise ValueError(f"dailyReview.time {review.time!r} isn't HH:MM, UTC, e.g. 06:00")
    if not isinstance(review.max_issues, int) or isinstance(review.max_issues, bool) or not 0 <= review.max_issues <= 20:
        raise ValueError(f"dailyReview.maxIssues must be a whole number from 0 to 20, not {review.max_issues!r}")
    if not isinstance(review.priority, int) or isinstance(review.priority, bool):
        raise ValueError(f"dailyReview.priority must be a whole number, not {review.priority!r}")
    if not isinstance(review.model, str) or (review.model and not MODEL_NAME.match(review.model)):
        raise ValueError(f"dailyReview.model {review.model!r} isn't a model's name, e.g. sonnet, or \"\"")
    if not isinstance(review.label, str) or not LABEL_NAME.match(review.label):
        raise ValueError(f"dailyReview.label {review.label!r} isn't a label's name")
    if review.repo and not any(r.repo.lower() == str(review.repo).lower() for r in repos):
        raise ValueError(f"dailyReview.repo {review.repo} isn't one of repositories")
    if review.enabled and not repos:
        raise ValueError("dailyReview is enabled, but there are no repositories to open its issue on")
    if review.newrelic_account and not re.match(r"^[0-9]{1,12}$", review.newrelic_account):
        raise ValueError(f"dailyReview.newRelic.accountId {review.newrelic_account!r} isn't an account's ID")
    review.newrelic_region = review.newrelic_region.upper()
    if review.newrelic_region not in ("US", "EU"):
        raise ValueError(f"dailyReview.newRelic.region {review.newrelic_region!r} isn't US or EU")
    if not re.match(r"^[A-Za-z0-9._-]{0,100}$", review.newrelic_cluster):
        raise ValueError(f"dailyReview.newRelic.cluster {review.newrelic_cluster!r} isn't a cluster's name")
    return review


def parse_kinds(data) -> Dict[str, Kind]:
    """config.actions.kinds, {Kind: {api, plural, aliases}}, on top of DEFAULT_KINDS: an entry adds a kind, or replaces
    the default one of that name. null or absent leaves the defaults."""
    kinds = dict(DEFAULT_KINDS)
    if data is None:
        return kinds
    if not isinstance(data, dict):
        raise ValueError("actions.kinds must be a map of kind to its api, plural and aliases")
    for name, spec in data.items():
        if spec is None:
            continue
        if not isinstance(name, str) or not KIND_NAME.match(name):
            raise ValueError(f"actions.kinds: {name!r} isn't a kind, e.g. StatefulSet")
        if not isinstance(spec, dict) or set(spec) - {"api", "plural", "aliases"}:
            raise ValueError(f"actions.kinds.{name} must have only api, plural and aliases")
        api, plural, aliases = spec.get("api"), spec.get("plural"), spec.get("aliases") or []
        if not isinstance(api, str) or not API_PATH.match(api):
            raise ValueError(f"actions.kinds.{name}.api {api!r} isn't an API path, /api/v1 or /apis/<group>/<version>")
        if not isinstance(plural, str) or not PLURAL.match(plural):
            raise ValueError(f"actions.kinds.{name}.plural {plural!r} isn't a resource's plural, e.g. statefulsets")
        if not isinstance(aliases, list) or not all(isinstance(a, str) and ALIAS.match(a) for a in aliases):
            raise ValueError(f"actions.kinds.{name}.aliases must be a list of lower case short names")
        kinds[name] = Kind(name, api, plural, tuple(aliases))
    seen: Dict[str, str] = {}
    for kind in kinds.values():
        for alias in {kind.kind.lower(), kind.plural, *kind.aliases}:
            if alias in seen:
                raise ValueError(f"actions.kinds: {alias} names both {seen[alias]} and {kind.kind}")
            seen[alias] = kind.kind
    return kinds


def parse_allowed(data, kinds: Dict[str, Kind]) -> Dict[str, Tuple[str, ...]]:
    """config.actions.allowed, {verb: [Kind, ...]}: the verbs that are on, each for its kinds. Absent is the defaults,
    a verb that isn't listed, or has no kinds, is off. An unknown verb or kind, or a kind the verb isn't valid for, is
    an error, so the server doesn't start rather than ignore it."""
    if data is None:
        data = {verb: list(k) for verb, k in DEFAULT_ALLOWED.items()}
    if not isinstance(data, dict):
        raise ValueError("actions.allowed must be a map of verb to the kinds it is on for")
    allowed: Dict[str, Tuple[str, ...]] = {}
    for verb, names in data.items():
        if verb not in VERBS:
            raise ValueError(f"actions.allowed: {verb!r} isn't a built-in verb, only {', '.join(VERBS)}")
        names = names or []
        if not isinstance(names, list) or not all(isinstance(n, str) for n in names):
            raise ValueError(f"actions.allowed.{verb} must be a list of kinds")
        for name in names:
            if name not in kinds:
                raise ValueError(f"actions.allowed.{verb}: {name} isn't in actions.kinds, add its api and plural there")
            why = valid_for(verb, kinds[name])
            if why:
                raise ValueError(f"actions.allowed.{verb}: {name} ({kinds[name].resource}) isn't valid: {why}")
        if names:
            allowed[verb] = tuple(dict.fromkeys(names))
    return allowed


def load(path: str) -> Config:
    with open(path, encoding="utf-8") as f:
        return parse(json.load(f))
