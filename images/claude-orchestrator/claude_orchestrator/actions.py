"""The recovery actions API, issue #136: the agent asks the server to restart, delete so it is recreated, reconcile,
suspend or resume something in this cluster, rather than writing commands for a human to run.

  POST /v1/actions/<owner>/<repo>/<number>
  {"action": "restart", "kind": "Deployment", "namespace": "voters", "name": "sim-manager", "reason": "..."}

The rule: it may recreate or re-run things, never change their settings, which change by pull request. So the server
builds every patch itself from the action, never from the request, and only these:

  restart    Deployment, StatefulSet, DaemonSet: the pod template's kubectl.kubernetes.io/restartedAt annotation
  delete     Pod, Job, ReplicaSet, Deployment, StatefulSet, DaemonSet, Service, only one with a controller owner or Flux's
             kustomize.toolkit.fluxcd.io/name or helm.toolkit.fluxcd.io/name label, so something recreates it
  reconcile  Kustomization, HelmRelease, GitRepository, OCIRepository, HelmRepository, HelmChart: reconcile.fluxcd.io/requestedAt
  force      HelmRelease: requestedAt and reconcile.fluxcd.io/forceAt, as flux reconcile hr --force
  suspend    Kustomization, HelmRelease: spec.suspend true, annotated with the issue that suspended it
  resume     Kustomization, HelmRelease: spec.suspend false, only one this server suspended, never one a human did
  uninstall-without-hooks
             HelmRelease: spec.uninstall.disableHooks true and requestedAt, issue #161, only one already being deleted,
             a metadata.deletionTimestamp, whose Ready condition's reason is UninstallFailed, e.g. a pre-delete hook
             that can't run. It changes how an object already being deleted is removed, never what is still live

The request is authorised as the session store's are, a runner's projected token, a TokenReview and the repository its
namespace maps to, and the issue or pull request must be open. Every request is logged, and every action taken, or in a
dry run that would be, posts a notice on the issue or pull request. The chart's RBAC and ValidatingAdmissionPolicy
enforce the same rule in the API server, should this code ever get it wrong.
"""

import json
import logging
import re
import threading
import time
from collections import deque
from dataclasses import dataclass
from typing import Callable, Deque, Dict, List, Optional, Tuple

from .config import NAMESPACE, Config, Repository
from .github import GitHub, GitHubError
from .kube import Kube, KubeError
from .orchestrator import MARKER, iso, parse_time, read_runner_prefix

log = logging.getLogger(__name__)

NAME = re.compile(r"^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$")
RESTARTED_AT = "kubectl.kubernetes.io/restartedAt"
REQUESTED_AT = "reconcile.fluxcd.io/requestedAt"
FORCE_AT = "reconcile.fluxcd.io/forceAt"
SUSPENDED_BY = "claude-orchestrator/suspended-by"
SUSPENDED_AT = "claude-orchestrator/suspended-at"
FLUX_LABELS = ("kustomize.toolkit.fluxcd.io/name", "helm.toolkit.fluxcd.io/name")
SUSPENDER = re.compile(r"^([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#([0-9]+)$")
FIELDS = {"action", "kind", "namespace", "name", "reason"}
MAX_REASON = 1000


@dataclass(frozen=True)
class Kind:
    kind: str
    api: str  # the API group's path, e.g. /apis/apps/v1
    plural: str

    def path(self, namespace: str, name: str = "") -> str:
        return f"{self.api}/namespaces/{namespace}/{self.plural}" + (f"/{name}" if name else "")


_KINDS = [
    (Kind("Deployment", "/apis/apps/v1", "deployments"), ("deploy",)),
    (Kind("StatefulSet", "/apis/apps/v1", "statefulsets"), ("sts",)),
    (Kind("DaemonSet", "/apis/apps/v1", "daemonsets"), ("ds",)),
    (Kind("ReplicaSet", "/apis/apps/v1", "replicasets"), ("rs",)),
    (Kind("Pod", "/api/v1", "pods"), ("po",)),
    (Kind("Service", "/api/v1", "services"), ("svc",)),
    (Kind("Job", "/apis/batch/v1", "jobs"), ()),
    (Kind("Kustomization", "/apis/kustomize.toolkit.fluxcd.io/v1", "kustomizations"), ("ks",)),
    (Kind("HelmRelease", "/apis/helm.toolkit.fluxcd.io/v2", "helmreleases"), ("hr",)),
    (Kind("GitRepository", "/apis/source.toolkit.fluxcd.io/v1", "gitrepositories"), ("gitrepo",)),
    (Kind("OCIRepository", "/apis/source.toolkit.fluxcd.io/v1", "ocirepositories"), ("ocirepo",)),
    (Kind("HelmRepository", "/apis/source.toolkit.fluxcd.io/v1", "helmrepositories"), ("helmrepo",)),
    (Kind("HelmChart", "/apis/source.toolkit.fluxcd.io/v1", "helmcharts"), ("hc",)),
]
# Each kind by its name, plural and short name, lower case
KINDS: Dict[str, Kind] = {}
for _kind, _aliases in _KINDS:
    for _alias in (_kind.kind.lower(), _kind.plural, *_aliases):
        KINDS[_alias] = _kind

ACTIONS: Dict[str, Tuple[str, ...]] = {
    "restart": ("Deployment", "StatefulSet", "DaemonSet"),
    "delete": ("Pod", "Job", "ReplicaSet", "Deployment", "StatefulSet", "DaemonSet", "Service"),
    "reconcile": ("Kustomization", "HelmRelease", "GitRepository", "OCIRepository", "HelmRepository", "HelmChart"),
    "force": ("HelmRelease",),
    "suspend": ("Kustomization", "HelmRelease"),
    "resume": ("Kustomization", "HelmRelease"),
    "uninstall-without-hooks": ("HelmRelease",),
}
PAST = {"restart": "restarted", "delete": "deleted", "reconcile": "asked Flux to reconcile",
        "force": "asked Flux to force a reinstall of", "suspend": "suspended", "resume": "resumed",
        "uninstall-without-hooks": "set spec.uninstall.disableHooks and asked Flux to retry the uninstall of"}
# The Ready condition's reason helm-controller sets when an uninstall fails
UNINSTALL_FAILED = "UninstallFailed"


class Refused(Exception):
    def __init__(self, status: int, message: str):
        self.status = status
        super().__init__(message)


def window_text(minutes: int) -> str:
    if minutes == 60:
        return "hour"
    return "minute" if minutes == 1 else f"{minutes} minutes"


class RateLimiter:
    """At most per_repo actions an hour for a repository, and per_object for one object in object_window_minutes, by
    default once a minute, in memory."""

    def __init__(self, per_repo: int, per_object: int, clock: Callable[[], float], object_window_minutes: int = 60):
        self.per_repo = per_repo
        self.per_object = per_object
        self.object_window = object_window_minutes * 60
        self.object_window_minutes = object_window_minutes
        self.clock = clock
        self._times: Dict[str, Deque[float]] = {}
        self._lock = threading.Lock()

    def _recent(self, key: str, now: float, window: float = 3600) -> Deque[float]:
        times = self._times.setdefault(key, deque())
        while times and times[0] <= now - window:
            times.popleft()
        return times

    def take(self, repo: str, obj: str, object_limit: bool = True) -> Optional[str]:
        """Counts an action, or returns why it can't. object_limit False counts it only against the repository's
        limit, for a resume, which undoes the agent's own suspend and can't loop, as resuming what isn't suspended is
        refused."""
        now = self.clock()
        with self._lock:
            by_repo = self._recent(f"repo:{repo.lower()}", now)
            # The repository's actions are kept an hour, its window, whatever the object's
            by_object = self._recent(f"object:{obj}", now, self.object_window)
            if len(by_repo) >= self.per_repo:
                return (f"{repo} has had {self.per_repo} actions in the last hour, the most allowed, try again after "
                        f"{iso(by_repo[0] + 3600)}")
            if object_limit and len(by_object) >= self.per_object:
                return (f"{obj} has had {self.per_object} action{'' if self.per_object == 1 else 's'} in the last "
                        f"{window_text(self.object_window_minutes)}, the most allowed, try again after "
                        f"{iso(by_object[0] + self.object_window)}. A loop of them would hide a real fault: when "
                        "the earlier ones didn't fix it, find the cause, or ask a human")
            by_repo.append(now)
            by_object.append(now)
            return None


class Actions:
    def __init__(self, config: Config, kube: Kube, client: Callable[[str], GitHub], namespace: str,
                 clock: Callable[[], float] = time.time):
        self.config = config
        self.settings = config.actions
        self.kube = kube
        self.client = client
        self.clock = clock
        self.denied = set(self.settings.denied_namespaces) | {r.namespace for r in config.repositories}
        if namespace:
            self.denied.add(namespace)
        self.limits = RateLimiter(self.settings.max_per_hour, self.settings.max_per_object, clock,
                                  self.settings.per_object_window_minutes)

    @property
    def dry_run(self) -> bool:
        return self.settings.dry_run or self.config.dry_run

    # --- the request

    def handle(self, repository: Repository, number: str, raw: bytes) -> Tuple[int, dict]:
        """Answers an authorised request for repository's issue or pull request number, and logs it."""
        request: Dict = {}
        try:
            request = self.parse(raw)
            status, answer = 200, self.act(repository, int(number), request)
        except Refused as e:
            status, answer = e.status, {"message": str(e)}
        obj = f"{request.get('kind', '?')} {request.get('namespace', '?')}/{request.get('name', '?')}"
        log.info("action %s %s for %s#%s: %d %s", request.get("action", "?"), obj, repository.repo, number, status,
                 answer["message"])
        return status, answer

    def parse(self, raw: bytes) -> Dict:
        if not self.settings.enabled:
            raise Refused(404, "recovery actions aren't turned on on this server, config.actions.enabled")
        try:
            request = json.loads(raw or b"")
        except ValueError:
            raise Refused(400, "the body must be a JSON object")
        if not isinstance(request, dict):
            raise Refused(400, "the body must be a JSON object")
        unknown = sorted(set(request) - FIELDS)
        if unknown:
            raise Refused(400, f"unknown fields {unknown}: the server builds every change itself, it never takes a "
                               "patch, settings change by pull request")
        for key in FIELDS:
            if not isinstance(request.get(key), str):
                raise Refused(400, f"{key} is required, a string")
        action = request["action"].lower()
        if action not in ACTIONS:
            raise Refused(400, f"{request['action']!r} isn't an action, only {', '.join(ACTIONS)}: anything else, and "
                               "any change to an object's settings, goes through a pull request")
        kind = KINDS.get(request["kind"].lower().split(".", 1)[0])
        if not kind or kind.kind not in ACTIONS[action]:
            raise Refused(400, f"{action} isn't allowed for {request['kind']}, only {', '.join(ACTIONS[action])}")
        if not NAMESPACE.match(request["namespace"]):
            raise Refused(400, "namespace isn't a namespace name")
        if not NAME.match(request["name"]):
            raise Refused(400, "name isn't an object name")
        reason = " ".join(request["reason"].split())
        if not reason:
            raise Refused(400, "reason is required: say why, the notice on the issue quotes it")
        if len(reason) > MAX_REASON:
            raise Refused(400, f"reason is longer than {MAX_REASON} characters")
        return {"action": action, "kind": kind.kind, "namespace": request["namespace"], "name": request["name"],
                "reason": reason, "_kind": kind}

    def act(self, repository: Repository, number: int, request: Dict) -> dict:
        action, kind, namespace, name = request["action"], request["_kind"], request["namespace"], request["name"]
        obj = f"{kind.kind} {namespace}/{name}"
        if namespace in self.denied:
            raise Refused(403, f"namespace {namespace} is denied: the cluster's system, Flux's, secrets' and the "
                               "agents' own namespaces need a human, write the commands for a human to run")
        gh = self.client(repository.repo)
        self.check_github(gh, repository.repo, number)
        path = kind.path(namespace, name)
        try:
            current = self.kube.get(path) or {}
        except KubeError as e:
            if e.status == 404:
                raise Refused(404, f"there's no {obj}")
            raise Refused(502, f"couldn't read {obj}: {e}")
        now = iso(self.clock())
        patch = self.plan(action, kind, current, repository, number, now)
        why = self.limits.take(repository.repo, f"{kind.kind}/{namespace}/{name}", action != "resume")
        if why:
            raise Refused(429, why)
        if self.dry_run:
            result = f"Dry run: would have {PAST[action]} {obj}, nothing was changed"
        else:
            try:
                if action == "delete":
                    self.kube.delete(path, current["metadata"]["uid"])
                else:
                    self.kube.merge_patch(path, patch)
            except KubeError as e:
                if e.status == 404:
                    raise Refused(404, f"{obj} has gone")
                if e.status == 409:
                    raise Refused(409, f"{obj} changed while it was being checked, try again: {e}")
                if e.status in (403, 422):
                    raise Refused(403, f"the cluster refused it, its RBAC or admission policy: {e}")
                raise Refused(502, f"couldn't {action} {obj}: {e}")
            result = f"{PAST[action][0].upper()}{PAST[action][1:]} {obj}"
        self.notice(gh, repository.repo, number, request, result)
        return {"message": result, "dryRun": self.dry_run, "action": action, "kind": kind.kind,
                "namespace": namespace, "name": name}

    def check_github(self, gh: GitHub, repo: str, number: int) -> None:
        try:
            prefix = read_runner_prefix(gh, repo)
        except Exception as e:  # noqa: BLE001 - fails safe, as the poll does
            raise Refused(503, f"couldn't read {repo}'s RUNNER_PREFIX, so can't tell this server manages it: {e}")
        if prefix != self.config.runner_prefix:
            raise Refused(403, f"{repo}'s RUNNER_PREFIX is {prefix}, the {prefix} cluster's server acts for it, "
                               f"not this, the {self.config.runner_prefix} cluster's")
        try:
            item = gh.get(f"/repos/{repo}/issues/{number}") or {}
        except GitHubError as e:
            if e.status in (404, 410):
                raise Refused(403, f"{repo}#{number} isn't an issue or pull request")
            raise Refused(503, f"couldn't read {repo}#{number}: {e}")
        if item.get("state") != "open":
            raise Refused(403, f"{repo}#{number} isn't open, actions are only for an open issue or pull request")

    def plan(self, action: str, kind: Kind, current: dict, repository: Repository, number: int, now: str) -> dict:
        """The patch for the action, built here from the action alone, or refuses when the object's state doesn't
        allow it."""
        meta = current.get("metadata") or {}
        spec = current.get("spec") or {}
        annotations = meta.get("annotations") or {}
        obj = f"{kind.kind} {meta.get('namespace')}/{meta.get('name')}"
        if action == "uninstall-without-hooks":
            return self.plan_uninstall_without_hooks(obj, current, now)
        if meta.get("deletionTimestamp"):
            raise Refused(409, f"{obj} is already being deleted")
        if action == "restart":
            if spec.get("paused"):
                raise Refused(409, f"{obj} is paused, a restart wouldn't roll it")
            return {"spec": {"template": {"metadata": {"annotations": {RESTARTED_AT: now}}}}}
        if action == "delete":
            owners = [o for o in meta.get("ownerReferences") or [] if o.get("controller") is True]
            labels = meta.get("labels") or {}
            if not owners and not any(label in labels for label in FLUX_LABELS):
                raise Refused(403, f"nothing would recreate {obj}: it has no controller owner and no Flux "
                                   f"{' or '.join(FLUX_LABELS)} label")
            if not meta.get("uid"):
                raise Refused(502, f"{obj} has no uid")
            return {}
        if action == "reconcile":
            return {"metadata": {"annotations": {REQUESTED_AT: now}}}
        if action == "force":
            return {"metadata": {"annotations": {REQUESTED_AT: now, FORCE_AT: now}}}
        if action == "suspend":
            if spec.get("suspend") is True:
                by = annotations.get(SUSPENDED_BY)
                raise Refused(409, f"{obj} is already suspended" + (f", by {by}" if by else ", by a human"))
            return {"spec": {"suspend": True},
                    "metadata": {"annotations": {SUSPENDED_BY: f"{repository.repo}#{number}", SUSPENDED_AT: now}}}
        if action == "resume":
            if spec.get("suspend") is not True:
                raise Refused(409, f"{obj} isn't suspended")
            if SUSPENDED_BY not in annotations:
                raise Refused(409, f"a human suspended {obj}, not the agent, so it stays suspended until a human "
                                   "resumes it")
            return {"spec": {"suspend": False},
                    "metadata": {"annotations": {SUSPENDED_BY: None, SUSPENDED_AT: None, REQUESTED_AT: now}}}
        raise Refused(400, f"{action} isn't an action")

    @staticmethod
    def plan_uninstall_without_hooks(obj: str, current: dict, now: str) -> dict:
        """Issue #161: a HelmRelease that Git no longer has, being deleted, whose uninstall fails, e.g. on a chart's
        invalid pre-delete hook Job. Nothing in Git owns it any more, so a pull request can't set disableHooks, and
        delete and force don't help. Only then may the server set it, which changes nothing still live."""
        meta = current.get("metadata") or {}
        spec = current.get("spec") or {}
        if not meta.get("deletionTimestamp"):
            raise Refused(409, f"{obj} isn't being deleted: uninstall-without-hooks is only for a HelmRelease that is "
                               "already being deleted and whose uninstall failed, change a live one's "
                               "spec.uninstall by pull request")
        ready = [c for c in (current.get("status") or {}).get("conditions") or [] if c.get("type") == "Ready"]
        reason = ready[0].get("reason") if ready else None
        if reason != UNINSTALL_FAILED:
            raise Refused(409, f"{obj}'s Ready condition's reason is {reason or 'not set'}, not {UNINSTALL_FAILED}: "
                               "uninstall-without-hooks is only for an uninstall that failed")
        if (spec.get("uninstall") or {}).get("disableHooks") is True:
            raise Refused(409, f"{obj} already has spec.uninstall.disableHooks, and its uninstall still fails: "
                               "find the cause in helm-controller's logs and the HelmRelease's events")
        return {"spec": {"uninstall": {"disableHooks": True}}, "metadata": {"annotations": {REQUESTED_AT: now}}}

    # --- notices

    @staticmethod
    def quote(text: str) -> str:
        """The agent's reason, quoted on one line, with no HTML, so it can't add a marker or hide anything."""
        return " ".join(text.split()).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")

    def comment(self, gh: GitHub, repo: str, number: int, kind: str, text: str) -> None:
        """A notice, which never starts the agent: the trigger phrase broken up, as the poll's notices."""
        phrase = self.config.trigger_phrase
        body = f"{MARKER}: {kind} -->\n" + text.replace(phrase, phrase[0] + "​" + phrase[1:])
        if self.config.dry_run:
            log.info("dry run, would comment on %s#%s: %s", repo, number, kind)
            return
        try:
            gh.send("POST", f"/repos/{repo}/issues/{number}/comments", {"body": body})
        except GitHubError as e:
            log.error("couldn't post the %s notice on %s#%s: %s", kind, repo, number, e)

    def notice(self, gh: GitHub, repo: str, number: int, request: Dict, result: str) -> None:
        obj = f"`{request['kind']} {request['namespace']}/{request['name']}`"
        text = (f"The Claude agent asked the orchestration server to **{request['action']}** {obj} in the "
                f"{self.config.runner_prefix} cluster.\n\n"
                f"- **Reason:** {self.quote(request['reason'])}\n"
                f"- **Result:** {result}\n")
        if request["action"] == "suspend" and not self.dry_run:
            text += (f"\nIt stays suspended until the agent resumes it, or a human does, e.g. "
                     f"`flux resume {request['kind'].lower()} {request['name']} -n {request['namespace']}`. "
                     f"A reminder follows here every {self.settings.suspend_reminder_hours} hours while it is.\n")
        if request["action"] == "uninstall-without-hooks":
            text += ("\nHelm uninstalls the release **without running its hooks**, so whatever a hook would have "
                     "cleaned up is left behind, e.g. an operator's custom resources that its pre-delete hook deletes "
                     "while the operator is still there to remove their finalizers. Once the operator is gone, those "
                     "resources keep their finalizers and stay stuck deleting, and so does their namespace. Check for "
                     f"them, e.g. `kubectl get <the chart's custom resources> -n {request['namespace']}` and "
                     f"`kubectl get namespace {request['namespace']}`, and remove what is left.\n")
        self.comment(gh, repo, number, "action", text)

    # --- reminders about suspends that have lasted

    def remind_suspended(self, reminders: Dict[str, float]) -> List[str]:
        """Posts a reminder on the issue of each Kustomization or HelmRelease the agent suspended more than
        suspend_reminder_hours ago, then every suspend_reminder_hours. reminders, {uid: when last reminded}, is kept
        by the caller. Returns what it reminded about."""
        hours = self.settings.suspend_reminder_hours
        now = self.clock()
        reminded = []
        live = set()
        for kind in (KINDS["kustomization"], KINDS["helmrelease"]):
            try:
                items = (self.kube.get(f"{kind.api}/{kind.plural}") or {}).get("items") or []
            except KubeError as e:
                log.warning("couldn't list %s to remind about suspends: %s", kind.plural, e)
                return reminded
            for item in items:
                meta = item.get("metadata") or {}
                annotations = meta.get("annotations") or {}
                m = SUSPENDER.match(annotations.get(SUSPENDED_BY, ""))
                if not m or (item.get("spec") or {}).get("suspend") is not True:
                    continue
                uid = meta.get("uid", "")
                live.add(uid)
                since = _parse(annotations.get(SUSPENDED_AT))
                last = reminders.get(uid, since)
                if not since or now - since < hours * 3600 or now - last < hours * 3600:
                    continue
                repo, number = m.group(1), int(m.group(2))
                repository = self.config.repository(repo)
                if not repository:
                    continue
                gh = self.client(repository.repo)
                try:
                    if read_runner_prefix(gh, repository.repo) != self.config.runner_prefix:
                        continue
                except Exception as e:  # noqa: BLE001
                    log.warning("%s: couldn't read its RUNNER_PREFIX, no suspend reminder: %s", repo, e)
                    continue
                obj = f"`{kind.kind} {meta.get('namespace')}/{meta.get('name')}`"
                self.comment(gh, repository.repo, number, "action-reminder",
                             f"{obj} has been suspended for {int((now - since) // 3600)} hours, since the agent "
                             f"suspended it on {annotations.get(SUSPENDED_AT)}. Flux doesn't reconcile it while it "
                             "is. Resume it once it is fixed, with the agent's `cluster-action ... resume`, or "
                             f"`flux resume {kind.kind.lower()} {meta.get('name')} -n {meta.get('namespace')}`.\n")
                reminders[uid] = now
                reminded.append(f"{kind.kind} {meta.get('namespace')}/{meta.get('name')}")
        for uid in [u for u in reminders if u not in live]:
            del reminders[uid]
        return reminded


def _parse(value: Optional[str]) -> float:
    try:
        return parse_time(value)
    except ValueError:
        return 0.0
