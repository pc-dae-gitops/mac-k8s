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
             that can't run. It changes how an object already being deleted is removed, never what is still live.
             Refused while delete-custom-resources' custom resources remain, issue #164
  delete-custom-resources
             HelmRelease: deletes the custom resources the release itself created, issue #163, under the same
             conditions as uninstall-without-hooks, so its operator removes them while it still runs, before the
             uninstall without hooks removes the operator. Only those in its status.inventory, in the release's
             namespace, of a kind whose CRD is in the inventory too, i.e. the release installed it, never another
             group's. The agent repeats it until every one has gone, then asks for uninstall-without-hooks
  delete-orphaned
             PushSecret, Job: an object a HelmRelease or Kustomization that no longer exists left behind, issue #242,
             e.g. a Helm hook, which Helm doesn't delete on uninstall. Only one with Flux's helm.toolkit.fluxcd.io or
             kustomize.toolkit.fluxcd.io name label, whose every such HelmRelease and Kustomization is gone, with no
             owner references, and that keeps its data: a PushSecret only with spec.deletionPolicy None or unset, so the
             provider, e.g. Vault, keeps the value, and an ExternalSecret, when configured, only with a
             spec.target.creationPolicy other than Owner, so its Secret isn't deleted with it

Those are the defaults. Which of these verbs are on, and for which kinds, comes from config.actions.allowed and kinds,
issue #166, within what each verb is valid for, config.valid_for: the configuration can narrow or widen them, but can't
add a verb, so Secrets, PVCs and settings stay out of reach whatever it says.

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

from .config import NAMESPACE, VERBS, Config, Kind, Repository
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
# The Flux objects whose labels name what applied an object, issue #242: label prefix and the kind it names
FLUX_OWNERS = (("helm.toolkit.fluxcd.io", "HelmRelease"), ("kustomize.toolkit.fluxcd.io", "Kustomization"))
SUSPENDER = re.compile(r"^([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#([0-9]+)$")
FIELDS = {"action", "kind", "namespace", "name", "reason"}
MAX_REASON = 1000
# A rate limit's refusal says when to try again, in this form
RETRY_AFTER = re.compile(r"try again after (\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ)")
# The most actions recent() keeps, issue #259
HISTORY = 500


# Which verbs are on, and for which kinds, is configuration, config.actions.allowed and kinds, issue #166. The verbs
# themselves, and their checks, are here: the configuration can't add one
__all__ = ["Actions", "Kind", "RateLimiter", "Refused", "VERBS"]

PAST = {"restart": "restarted", "delete": "deleted", "reconcile": "asked Flux to reconcile",
        "force": "asked Flux to force a reinstall of", "suspend": "suspended", "resume": "resumed",
        "uninstall-without-hooks": "set spec.uninstall.disableHooks and asked Flux to retry the uninstall of",
        "delete-custom-resources": "deleted the custom resources of",
        "delete-orphaned": "deleted the orphaned"}
# The Ready condition's reason helm-controller sets when an uninstall fails
UNINSTALL_FAILED = "UninstallFailed"
CRD_GROUP = "apiextensions.k8s.io"
# API groups whose objects delete-custom-resources never deletes, whatever a release's inventory says: Kubernetes' own,
# which have no dot or end .k8s.io, and Flux's. The admission policy holds the server to the same
NOT_CUSTOM_SUFFIXES = (".k8s.io", ".fluxcd.io")


@dataclass(frozen=True)
class CustomResource:
    group: str
    version: str
    kind: str
    plural: str
    namespace: str
    name: str

    @property
    def path(self) -> str:
        return f"/apis/{self.group}/{self.version}/namespaces/{self.namespace}/{self.plural}/{self.name}"

    def __str__(self) -> str:
        return f"{self.kind}.{self.group} {self.namespace}/{self.name}"


def custom_group(group: str) -> bool:
    """Whether objects of this API group may be custom resources delete-custom-resources deletes."""
    return "." in group and not any(group.endswith(s) or group == s[1:] for s in NOT_CUSTOM_SUFFIXES)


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
        # The daily review's event log, issue #250, review.EventLog, or None
        self.recorder = None
        # The actions taken, or in a dry run that would have been, for the MCP server's recent_actions, issue #259
        self.history: Deque[Dict] = deque(maxlen=HISTORY)
        self._history_lock = threading.Lock()

    @property
    def dry_run(self) -> bool:
        return self.settings.dry_run or self.config.dry_run

    def recent(self, since: float) -> List[Dict]:
        """The actions taken since, newest first, without their internal time, issue #259."""
        with self._history_lock:
            found = [a for a in self.history if a["time"] >= since]
        return [{k: v for k, v in a.items() if k != "time"} for a in reversed(found)]

    # --- the request

    def handle(self, repository: Repository, number: str, raw: bytes) -> Tuple[int, dict]:
        """Answers an authorised request for repository's issue or pull request number, and logs it."""
        request: Dict = {}
        try:
            request = self.parse(raw)
            status, answer = 200, self.act(repository, int(number), request)
        except Refused as e:
            status, answer = e.status, {"message": str(e)}
            # When to try again, for a client to read rather than parse the message, issue #259
            when = RETRY_AFTER.search(str(e)) if e.status == 429 else None
            if when:
                answer["retryAfter"] = when.group(1)
        obj = f"{request.get('kind', '?')} {request.get('namespace', '?')}/{request.get('name', '?')}"
        if status == 200:
            with self._history_lock:
                self.history.append({"at": iso(self.clock()), "time": self.clock(), "action": answer["action"],
                                     "kind": answer["kind"], "namespace": answer["namespace"],
                                     "name": answer["name"], "dryRun": answer["dryRun"],
                                     "ref": f"{repository.repo}#{number}"})
        log.info("action %s %s for %s#%s: %d %s", request.get("action", "?"), obj, repository.repo, number, status,
                 answer["message"])
        if self.recorder is not None:
            # For the daily review, issue #250: the call, never the request's reason
            kind = request["_kind"].kind if request.get("_kind") else request.get("kind", "?")
            self.recorder.record("cluster-action", action=str(request.get("action", "?"))[:40],
                                 object=f"{kind}/{request.get('namespace', '?')}/{request.get('name', '?')}"[:160],
                                 status=status, dryRun=bool(self.dry_run), ref=f"{repository.repo}#{number}")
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
        allowed = self.settings.allowed
        if action not in allowed:
            why = "isn't turned on on this server, config.actions.allowed" if action in VERBS else "isn't an action"
            raise Refused(400, f"{request['action']!r} {why}, only {', '.join(allowed) or 'none'}: anything else, "
                               "and any change to an object's settings, goes through a pull request")
        kind = self.settings.lookup(request["kind"])
        if not kind or kind.kind not in allowed[action]:
            raise Refused(400, f"{action} isn't allowed for {request['kind']}, only {', '.join(allowed[action])}")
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
        if action == "uninstall-without-hooks":
            self.check_no_custom_resources_left(obj, current)
        details: List[str] = []
        if action == "delete-orphaned":
            details = self.check_orphaned(obj, kind, current)
        if action == "delete-custom-resources":
            resources, skipped = self.release_custom_resources(obj, current)
            if not resources:
                raise Refused(404, f"{obj}'s inventory has no custom resources the release created in its namespace, "
                                   "so nothing to delete" + "".join(f"; skipped {s}" for s in skipped))
            details = [f"skipped {s}" for s in skipped]
        why = self.limits.take(repository.repo, f"{kind.kind}/{namespace}/{name}", action != "resume")
        if why:
            raise Refused(429, why)
        if action == "delete-custom-resources":
            if self.dry_run:
                result = f"Dry run: would have {PAST[action]} {obj}, nothing was changed"
                details = [f"would delete {cr}" for cr in resources] + details
            else:
                result = f"{PAST[action][0].upper()}{PAST[action][1:]} {obj}"
                details = self.delete_custom_resources(resources) + details
        elif self.dry_run:
            result = f"Dry run: would have {PAST[action]} {obj}, nothing was changed"
        else:
            try:
                if action == "delete":
                    self.kube.delete(path, current["metadata"]["uid"])
                elif action == "delete-orphaned":
                    # Background, so a Job's pods go too: the API's default for a Job orphans them
                    self.kube.delete(path, current["metadata"]["uid"], propagation="Background")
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
        if details:
            result += ":\n" + "\n".join(f"- {d}" for d in details)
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
        if action == "delete-custom-resources":
            self.check_uninstall_failed(obj, current, "delete-custom-resources")
            return {}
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
        if action == "delete-orphaned":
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
        spec = current.get("spec") or {}
        Actions.check_uninstall_failed(obj, current, "uninstall-without-hooks")
        if (spec.get("uninstall") or {}).get("disableHooks") is True:
            raise Refused(409, f"{obj} already has spec.uninstall.disableHooks, and its uninstall still fails: "
                               "find the cause in helm-controller's logs and the HelmRelease's events")
        return {"spec": {"uninstall": {"disableHooks": True}}, "metadata": {"annotations": {REQUESTED_AT: now}}}

    @staticmethod
    def check_uninstall_failed(obj: str, current: dict, action: str) -> None:
        """Refuses unless the HelmRelease is already being deleted and its uninstall failed, issues #161 and #163."""
        meta = current.get("metadata") or {}
        if not meta.get("deletionTimestamp"):
            raise Refused(409, f"{obj} isn't being deleted: {action} is only for a HelmRelease that is already being "
                               "deleted and whose uninstall failed, change a live one by pull request")
        ready = [c for c in (current.get("status") or {}).get("conditions") or [] if c.get("type") == "Ready"]
        reason = ready[0].get("reason") if ready else None
        if reason != UNINSTALL_FAILED:
            raise Refused(409, f"{obj}'s Ready condition's reason is {reason or 'not set'}, not {UNINSTALL_FAILED}: "
                               f"{action} is only for an uninstall that failed")

    def check_orphaned(self, obj: str, kind: Kind, current: dict) -> List[str]:
        """Issue #242: refuses unless the object was applied by Flux, by a HelmRelease or Kustomization its labels name,
        every one of which is gone, it has no owner references, which the garbage collector follows, and deleting it
        deletes no data. Returns what it checked, for the notice."""
        meta = current.get("metadata") or {}
        labels = meta.get("labels") or {}
        if meta.get("ownerReferences"):
            raise Refused(403, f"{obj} has owner references, so the garbage collector removes it when its owner goes: "
                               "delete-orphaned is only for an object Flux applied, whose HelmRelease or "
                               "Kustomization is gone")
        owners = []
        for prefix, owner_kind in FLUX_OWNERS:
            name = labels.get(f"{prefix}/name")
            if name is None:
                continue
            namespace = labels.get(f"{prefix}/namespace") or meta.get("namespace") or ""
            if not NAME.match(str(name)) or not NAMESPACE.match(str(namespace)):
                raise Refused(403, f"{obj}'s {prefix} labels don't name a {owner_kind}, so the server can't tell it "
                                   "is gone")
            owners.append((self.settings.kinds[owner_kind], namespace, name))
        if not owners:
            raise Refused(403, f"{obj} has no Flux helm.toolkit.fluxcd.io/name or kustomize.toolkit.fluxcd.io/name "
                               "label, so the server can't tell what created it or that it is gone: write the "
                               "commands for a human to run")
        checked = []
        for owner_kind, namespace, name in owners:
            owner = f"{owner_kind.kind} {namespace}/{name}"
            try:
                self.kube.get(owner_kind.path(namespace, name))
            except KubeError as e:
                if e.status == 404:
                    checked.append(f"{owner}, which applied it, no longer exists")
                    continue
                raise Refused(502, f"couldn't check whether {owner}, which applied {obj}, still exists: {e}")
            raise Refused(409, f"{owner}, which applied {obj}, still exists, so it isn't orphaned: change it by pull "
                               "request, or use delete if Flux recreates it")
        why = self.loses_data(kind, current)
        if why:
            raise Refused(403, f"{obj} {why}: delete-orphaned never deletes data, write the commands for a human to run "
                               "if it must go")
        return checked

    @staticmethod
    def loses_data(kind: Kind, current: dict) -> Optional[str]:
        """Why deleting the object would delete data elsewhere, None when it wouldn't, issue #242. The admission
        policy holds the server to the same."""
        spec = current.get("spec") or {}
        if kind.resource == "external-secrets.io/pushsecrets":
            policy = spec.get("deletionPolicy") or "None"
            if policy != "None":
                return (f"has spec.deletionPolicy {policy}, so deleting it would delete the value it pushed from the "
                        "provider, e.g. Vault")
        if kind.resource == "external-secrets.io/externalsecrets":
            policy = (spec.get("target") or {}).get("creationPolicy") or "Owner"
            if policy == "Owner":
                return "owns its Secret, spec.target.creationPolicy Owner, so deleting it would delete the Secret"
        return None

    def release_custom_resources(self, obj: str, current: dict) -> Tuple[List[CustomResource], List[str]]:
        """Issue #163: the custom resources in the HelmRelease's status.inventory, in the release's namespace, of a
        kind whose CRD is in the inventory too, so the release installed it. Returns them, and why any other custom
        resource in the inventory is skipped. Each kind's plural comes from the API's discovery document."""
        meta = current.get("metadata") or {}
        spec = current.get("spec") or {}
        release_ns = spec.get("targetNamespace") or meta.get("namespace")
        entries = ((current.get("status") or {}).get("inventory") or {}).get("entries") or []
        parsed = []
        crds = set()
        for entry in entries:
            parts = str(entry.get("id", "")).split("_")
            if len(parts) != 4:
                continue
            namespace, name, group, kind = parts
            if group == CRD_GROUP and kind == "CustomResourceDefinition" and not namespace:
                crds.add(name)
            elif group and namespace:
                parsed.append((namespace, name, group, kind, str(entry.get("v", ""))))
        if not entries:
            raise Refused(409, f"{obj} has no status.inventory, so the server can't tell which custom resources the "
                               "release created")
        found: List[CustomResource] = []
        skipped: List[str] = []
        discovery: Dict[str, Dict[str, Tuple[str, bool]]] = {}
        for namespace, name, group, kind, version in parsed:
            what = f"{kind}.{group} {namespace}/{name}"
            if not custom_group(group):
                continue  # a built-in or Flux kind, e.g. a Deployment, which the uninstall removes
            if namespace != release_ns:
                skipped.append(f"{what}: not in the release's namespace, {release_ns}")
                continue
            if namespace in self.denied:
                skipped.append(f"{what}: namespace {namespace} is denied")
                continue
            if not NAME.match(name) or not NAME.match(group) or not re.match(r"^[a-z0-9]+$", version):
                skipped.append(f"{what}: not a valid name, group or version")
                continue
            key = f"{group}/{version}"
            if key not in discovery:
                try:
                    resources = (self.kube.get(f"/apis/{key}") or {}).get("resources") or []
                except KubeError as e:
                    if e.status != 404:
                        raise Refused(502, f"couldn't read the API's discovery document for {key}: {e}")
                    resources = []
                discovery[key] = {r.get("kind"): (r.get("name"), bool(r.get("namespaced")))
                                  for r in resources if "/" not in str(r.get("name", ""))}
            plural, namespaced = discovery[key].get(kind, ("", False))
            if not plural:
                skipped.append(f"{what}: the API doesn't serve {kind} in {key}")
                continue
            if not namespaced:
                skipped.append(f"{what}: {kind} is cluster-scoped")
                continue
            if f"{plural}.{group}" not in crds:
                skipped.append(f"{what}: its CRD, {plural}.{group}, isn't in the release's inventory, so the release "
                               "didn't install it")
                continue
            found.append(CustomResource(group, version, kind, plural, namespace, name))
        return found, skipped

    def check_no_custom_resources_left(self, obj: str, current: dict) -> None:
        """Issue #164: refuses uninstall-without-hooks while the custom resources delete-custom-resources deletes are
        still there, as the uninstall would remove their operator and leave them stuck on its finalizers. The server
        can't read custom resources, so it asks the API server for a dry run of each one's delete, with the delete it
        has for delete-custom-resources: 404 when it has gone. Only when delete-custom-resources is on, and the
        HelmRelease has an inventory, else there is nothing it can check, as before."""
        if "HelmRelease" not in self.settings.allowed.get("delete-custom-resources", ()):
            return
        try:
            resources, _ = self.release_custom_resources(obj, current)
        except Refused:
            return  # no status.inventory, so no custom resources the server could have deleted
        left: List[str] = []
        for cr in resources:
            try:
                self.kube.delete(cr.path, dry_run=True)
            except KubeError as e:
                if e.status == 404:
                    continue
                raise Refused(502, f"couldn't check whether {cr} has gone, so won't uninstall {obj} without its "
                                   f"hooks yet: {e}")
            # A dry run's answer shows a deletionTimestamp whether or not one was set, so it can't say which are
            # already being deleted, only that they are still there
            left.append(str(cr))
        if left:
            raise Refused(409, f"{obj}'s release still has {len(left)} custom resource{'' if len(left) == 1 else 's'}: "
                               f"{'; '.join(left)}. Uninstalling without the hooks now would remove their operator "
                               "and leave them stuck on its finalizers: run delete-custom-resources, a minute apart, "
                               "until each is already gone, then this again. If one stays, find why in the "
                               "operator's logs, or ask a human")

    def delete_custom_resources(self, resources: List[CustomResource]) -> List[str]:
        """Deletes each, in the background, and says what became of it: deleted, still being deleted, held by its
        finalizers until its operator removes them, or already gone."""
        results = []
        for cr in resources:
            try:
                answer = self.kube.delete(cr.path) or {}
            except KubeError as e:
                if e.status == 404:
                    results.append(f"{cr}: already gone")
                elif e.status in (403, 422):
                    results.append(f"{cr}: the cluster refused it, its RBAC or admission policy: {e}")
                else:
                    results.append(f"{cr}: couldn't delete it: {e}")
                continue
            meta = answer.get("metadata") or {}
            if answer.get("kind") != "Status" and meta.get("deletionTimestamp"):
                finalizers = ", ".join(meta.get("finalizers") or []) or "none"
                results.append(f"{cr}: being deleted, waiting on its finalizers, {finalizers}")
            else:
                results.append(f"{cr}: deleted")
        return results

    # --- notices

    @staticmethod
    def quote(text: str) -> str:
        """The agent's reason, quoted on one line, with no HTML, so it can't add a marker or hide anything."""
        return " ".join(text.split()).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")

    @staticmethod
    def quote_result(result: str) -> str:
        """The result, with each line of a list of resources indented under it, with no HTML."""
        lines = result.split("\n")
        return "\n".join([lines[0].replace("<", "&lt;").replace(">", "&gt;")] +
                         ["  " + line.replace("<", "&lt;").replace(">", "&gt;") for line in lines[1:]])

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
                f"- **Result:** {self.quote_result(result)}\n")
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
                     f"`kubectl get namespace {request['namespace']}`, and remove what is left. "
                     "`delete-custom-resources` deletes the release's own custom resources while the operator "
                     "still runs, issue #163.\n")
        if request["action"] == "delete-custom-resources" and not self.dry_run:
            text += ("\nA custom resource held by its finalizers is removed by its operator, which then deletes what "
                     "it owns, e.g. its Deployments. The agent asks again until every one has gone, and only then "
                     "for `uninstall-without-hooks`, which removes the operator.\n")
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
        # The kinds the agent may suspend or resume, so it is reminded about what it suspended while it can resume it
        names = dict.fromkeys(self.settings.allowed.get("suspend", ()) + self.settings.allowed.get("resume", ()))
        for kind in (self.settings.kinds[name] for name in names):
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
