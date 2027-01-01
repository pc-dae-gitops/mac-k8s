"""Watches the repositories' open issues and pull requests for the Claude agent, issue #118.

Each poll, for every open issue with the agent's label and every open pull request the agent opened:

- a human's comment newer than the agent's last status comment's handled-through time, older than nudge_after_minutes:
  when an agent run for it is queued or running, one notice says so, edited, not reposted. When there's none, a nudge,
  a comment mentioning the trigger phrase, starts the agent, once per comment. When that run's job has been queued
  longer than queued_rerun_minutes, and it is the item's only run going, it is cancelled and its cancelled jobs rerun,
  up to max_reruns, as GitHub sometimes holds a job back from a runner scale set until another job arrives for it
- a run whose status comment says the agent is working, but whose workflow run failed or was cancelled: rerun its
  failed jobs, up to max_reruns, then a nudge
- for a repository with merge on, a pull request from the agent's branches approved by a human with write access:
  what the merge job in claude-agent.yaml did, taking an approval only when it was submitted after the head arrived, as
  GitHub moves an old review's commit_id to a force-pushed head, issue #199, and otherwise asking the approvers once per
  head to approve again, dismissing their carried-over approvals and requesting their reviews again, issue #202,
  wait for the agent's runs on it and the issues it closes, wait for every workflow run on the approved commit,
  rerunning transient failures, not merge when the base branch has changed an image version file the pull request also changes since its merge base, issue #182, or a file or component, by the
  repository's componentsFile, it also changes, issue #189, asking the agent to rebase, merge with
  the approved commit as the head, watch the runs on the default branch, raising an issue for the agent when one fails,
  and report the merge on the issues the closed issues were raised from. After merging a pull request that touches
  the repository's selfPaths, the server's own release, the new server checks it rolled out, issue #253: its own
  version against the one recorded before the merge, its HelmRelease's Ready condition and that it resumed the merges
  recorded in the state file, posting a notice on the pull request, and raises an issue for the agent only when a
  check fails, or the version hasn't rolled out within rollout_timeout_minutes. With rollout_check agent an issue asks
  the agent to check every time, as before
- a pull request from the agent's branches that conflicts with its base branch, and has no agent run going for it: a
  nudge asking the agent to rebase and resolve the conflicts, once per head and base commit pair, issue #135, and not
  again for a new base once the agent has answered a nudge for the same head, issue #140. A merge in progress for its
  approval is stopped, as the rebase needs a new approval
- an issue labelled alert whose alert workflow's still firing comment shows the alert fired more than
  alert_renudge_minutes after the agent last answered, with no agent run going or queued and no open pull request
  referring to it: a nudge asking the agent to check whether its fix worked and carry on, once per still firing count,
  up to alert_renudge_max times per issue, then a notice asking a human to look, issue #144

Every comment it posts starts with a <!-- claude-orchestrator marker. Only nudges mention the trigger phrase, so
claude-agent.yaml's authorise ignores every other comment of the orchestrator's App. Most state is GitHub's markers,
the merges in progress are kept in the state file on the volume, so a restart carries on.
"""

import base64
import fnmatch
import json
import logging
import os
import re
import tempfile
import time
import urllib.parse
from datetime import datetime, timezone
from typing import Callable, Dict, List, Optional

from .config import Config, Repository, runner_prefix
from .github import GitHub, GitHubError
from .kube import KubeError

log = logging.getLogger(__name__)

STATUS_MARKER = "<!-- claude-agent-status"
MARKER = "<!-- claude-orchestrator"
NOTICE = "<!-- claude-orchestrator: notice -->"
FAILED = ("failure", "timed_out", "startup_failure", "cancelled", "action_required")
REVIEW_REQUEST = "/claude-review"
AGENT_EVENTS = ("issues", "issue_comment", "pull_request_review", "pull_request_review_comment")
ORIGIN = re.compile(r"<!-- claude-origin: ([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#([0-9]+) -->")
RAISED_FROM = re.compile(r"Raised from ([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#([0-9]+)")
WRITE = ("admin", "maintain", "write")
# The alert workflow's record on its still firing comment, which it edits each time the alert fires again, see
# .github/actions/alert-issues/alert_issues.py
STILL_FIRING = re.compile(r"<!-- alert-still-firing: first=(\S+) count=(\d+) -->")
STILL_FIRING_NUDGE = f"{MARKER}: nudge still-firing "
STILL_FIRING_NOTICE = f"{MARKER}: notice still-firing -->"
# An issue it raises for the agent when it gives up, issue #252, <!-- claude-give-up: <kind> <owner/repo>#<number> -->
GIVE_UP_MARKER = "<!-- claude-give-up: "

# The merge phases a restarted server carries on with, the merges it must resume, issue #253
IN_PROGRESS = ("agent", "checks", "merge", "watch")
HELM_RELEASES = "/apis/helm.toolkit.fluxcd.io/v2"
# Once the expected version runs, how long the HelmRelease and the resumed merges have to pass, issue #253
ROLLOUT_SETTLE_SECONDS = 600
VERSION_FILE = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "VERSION")


def own_version() -> str:
    """The running server's version: CLAUDE_ORCHESTRATOR_VERSION, else the VERSION file the image copies next to the
    package, "" when neither is there, e.g. running from a checkout without it."""
    value = os.environ.get("CLAUDE_ORCHESTRATOR_VERSION", "").strip()
    if value:
        return value
    try:
        with open(VERSION_FILE, encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return ""


def version_key(value: str) -> Optional[tuple]:
    """x.y.z as a tuple of numbers, for comparing, None when it isn't one."""
    m = re.match(r"^v?(\d+)\.(\d+)\.(\d+)$", (value or "").strip())
    return tuple(int(x) for x in m.groups()) if m else None


def at_least(running: str, expected: str) -> bool:
    """Whether the running version is the expected one or a later release, which includes it."""
    if running == expected:
        return True
    r, e = version_key(running), version_key(expected)
    return bool(r and e and r >= e)


CLOSING_ISSUES = """query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) { closingIssuesReferences(first: 10) { nodes { number } } }
  }
}"""


def parse_time(value: Optional[str]) -> float:
    if not value:
        return 0.0
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp()


def iso(ts: float) -> str:
    return datetime.fromtimestamp(ts, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def read_runner_prefix(gh: GitHub, repo: str) -> str:
    """The repository's RUNNER_PREFIX variable, else the organisation's its workflows see, normalised, local when
    neither is set. Raises GitHubError when it can't be read."""
    try:
        return runner_prefix((gh.get(f"/repos/{repo}/actions/variables/RUNNER_PREFIX") or {}).get("value"))
    except GitHubError as e:
        if e.status != 404:  # 404, the repository has no RUNNER_PREFIX
            raise
    # Only the organisation's variables shared with this repository, those its workflows see
    for v in gh.paginate(f"/repos/{repo}/actions/organization-variables", key="variables"):
        if v.get("name") == "RUNNER_PREFIX":
            return runner_prefix(v.get("value"))
    return "local"


class State:
    """The merges in progress, in a JSON file on the volume, written to a temporary file and renamed."""

    def __init__(self, path: Optional[str]):
        self.path = path
        self.data: Dict = {"merges": {}}
        if path and os.path.exists(path):
            try:
                with open(path, encoding="utf-8") as f:
                    self.data = json.load(f)
            except (OSError, ValueError) as e:
                log.error("couldn't read the state file %s, starting afresh: %s", path, e)
        self.data.setdefault("merges", {})

    @property
    def merges(self) -> Dict[str, Dict]:
        return self.data["merges"]

    def save(self) -> None:
        if not self.path:
            return
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(self.path) or ".", prefix=".state-")
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(self.data, f, indent=1, sort_keys=True)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, self.path)


class Orchestrator:
    def __init__(self, config: Config, client: Callable[[str], GitHub], state: State,
                 clock: Callable[[], float] = time.time, sleep: Callable[[float], None] = time.sleep,
                 activities=None, kube=None, namespace: str = "", version: Optional[str] = None):
        self.config = config
        # The scheduler's activities, issue #204: a comment it holds in its queue isn't nudged about
        self.activities = activities
        self.client = client
        self.state = state
        self.clock = clock
        self.sleep = sleep
        # The queued runs it cancelled, by repo#number, {run id: (attempt, rerun)}, to rerun once they finish
        # cancelling, see rerun_queued
        self._cancelled: Dict[str, Dict[int, tuple]] = {}
        self.transient = re.compile(config.transient_pattern, re.IGNORECASE)
        self.actions: List[str] = []  # what it did, or would do in dry-run mode, for the tests and the log
        self._permissions: Dict[str, str] = {}
        self._logged: set = set()
        # Each repository's RUNNER_PREFIX when last read, so a change is logged once
        self._where: Dict[str, str] = {}
        # The self rollout check, issue #253: the Kubernetes API, to read its own HelmRelease, the namespace it runs in,
        # its own version, when it started, and the merges in progress the state file had then, which it must resume
        self.kube = kube
        self.namespace = namespace
        self.version = own_version() if version is None else version
        self.started = clock()
        self._to_resume = {k for k, m in state.merges.items()
                           if m.get("phase") in IN_PROGRESS or (m.get("phase") == "failed" and m.get("timed_out"))}
        self._resumed: set = set()
        # The daily review's event log, issue #250, review.EventLog, or None
        self.recorder = None

    def record(self, kind: str, **fields) -> None:
        """Notes what it did for the daily review, never in a dry run."""
        if self.recorder is not None and not self.config.dry_run:
            self.recorder.record(kind, **fields)

    # --- acting, or in dry-run mode only logging

    def _act(self, description: str, fn: Callable, *args):
        self.actions.append(description)
        if self.config.dry_run:
            # Each poll finds the same things to do, logged once
            if description not in self._logged:
                self._logged.add(description)
                log.info("dry run, would %s", description)
            return None
        log.info("%s", description)
        result = fn(*args)
        if description.startswith("rerun "):
            self.record("rerun", what=description.split(",")[0][:120])
        elif description.startswith("cancel"):
            self.record("cancel-queued", what=description[:120])
        return result

    def safe(self, body: str) -> str:
        """A notice mustn't start the agent: breaks up any trigger phrase in it, e.g. in a login it mentions."""
        phrase = self.config.trigger_phrase
        return body.replace(phrase, phrase[0] + "​" + phrase[1:])

    def comment(self, gh: GitHub, repo: str, number: int, kind: str, text: str, description: Optional[str] = None):
        """Posts a comment starting with <!-- claude-orchestrator: <kind> -->. Only a nudge or a report, kind
        "nudge ..." or "report ...", mentions the trigger phrase, it starts the agent, anything else has it broken up.
        description is what is logged, by default which comment it posts."""
        nudge = kind.split(" ", 1)[0] in ("nudge", "report")
        body = f"{MARKER}: {kind} -->\n"
        body += f"{self.config.trigger_phrase}, {text}" if nudge else self.safe(text)
        posted = self._act(description or f"comment on {repo}#{number}: {kind}", gh.send, "POST",
                           f"/repos/{repo}/issues/{number}/comments", {"body": body})
        words = kind.split(" ")
        if words[0] in ("nudge", "approve-again"):
            # What kind of nudge, not its comment, run or commit: a number is an unanswered comment's
            what = words[1] if len(words) > 1 else ""
            what = "comment" if what.isdigit() else "failed-run" if what.startswith("run-") else what
            self.record(words[0], what=what if words[0] == "nudge" else "", ref=f"{repo}#{number}")
        return posted

    # --- an issue for the agent when it gives up, issue #252

    def raise_give_up(self, gh: GitHub, repo: str, number: int, kind: str, event: str, title: str,
                      evidence: str, item: Optional[Dict] = None) -> Optional[str]:
        """Asks the agent to look at a give-up, kind one of config.GIVE_UP_KINDS, on repo#number, with an issue,
        labelled, whose origin marker is repo#number, so the agent reports back there. Returns the issue's URL, for the
        notice to link, or None when it raised none: the kind is off, it is a dry run, the day's cap is reached, or
        repo#number is itself a give-up issue, so one never raises another. One issue per kind and repo#number, the
        fingerprint, in the state file: the same event, e.g. the same run, again does nothing, a new one nudges the
        agent on the issue while it is open, reopens it when it closed less than reopenHours ago, and otherwise raises
        a new issue."""
        settings = self.config.give_up_issues
        if not settings.on(kind):
            return None
        if item is not None and GIVE_UP_MARKER in (item.get("body") or ""):
            log.info("%s#%s is a give-up issue itself, not raising another for its %s give-up", repo, number, kind)
            return None
        fingerprint = f"{kind} {repo}#{number}".lower()
        records = self.state.data.setdefault("giveUps", {})
        record = records.get(fingerprint)
        if record and record.get("event") == event:
            self.label_give_up(gh, fingerprint)
            if fingerprint in records:
                return record.get("url")
            record = None  # the issue was gone when it labelled it, it raises a new one
        text = f"{evidence}\n\nGave up at {iso(self.clock())}."
        try:
            issue = None
            if record and record.get("issue"):
                try:
                    issue = gh.get(f"/repos/{repo}/issues/{record['issue']}")
                except GitHubError as e:
                    # Deleted or transferred, it raises a new one. Anything else may be transient, it tries again on
                    # the next give-up, as the record's event is unchanged
                    if e.status not in (404, 410):
                        raise
                    log.info("%s, the %s give-up issue for %s#%s, is gone, raising a new one", record.get("url"),
                             kind, repo, number)
            if issue is not None:
                closed = parse_time(issue.get("closed_at"))
                recent = closed and self.clock() - closed < settings.reopen_hours * 3600
                if issue.get("state") == "open" or recent:
                    if not self.give_up_allowed(repo, number, kind):
                        return None
                    if issue.get("state") != "open":
                        self._act(f"reopen {issue['html_url']}, {kind} gave up again on {repo}#{number}", gh.send,
                                  "PATCH", f"/repos/{repo}/issues/{record['issue']}", {"state": "open"})
                    # Reopening doesn't start the agent, and an open issue's agent may have finished, so a nudge
                    self.comment(gh, repo, record["issue"], f"nudge give-up {event}",
                                 f"the orchestration server gave up again on #{number}, see below. Read the "
                                 f"conversation, find out why, and carry on as this issue asks.\n\n{text}",
                                 f"nudge {issue['html_url']}, {kind} gave up again on {repo}#{number}")
                    if self.config.dry_run:
                        return None
                    self.count_give_up(fingerprint, repo, event, record["issue"], issue["html_url"],
                                       record.get("labelled", True))
                    self.label_give_up(gh, fingerprint)
                    return issue["html_url"]
            if not self.give_up_allowed(repo, number, kind):
                return None
            marker = f"{GIVE_UP_MARKER}{kind} {repo}#{number} -->"
            body = (f"The Claude orchestration server gave up on #{number}, {kind}:\n\n{text}\n\nFind out why, from "
                    f"the runs, the logs and the cluster, and resolve it: rerun what was transient, fix the cause with a "
                    f"pull request, or raise an issue on the repository it belongs to, following your policy. Comment "
                    f"on #{number} with what it means for it, and report the outcome there with `report-origin`. Only "
                    f"what neither a recovery action nor a pull request can do is left for a human, with the commands "
                    f"for them to run.\n\n---\nRaised by the Claude orchestration server.\n"
                    f"<!-- claude-origin: {repo}#{number} -->\n{marker}\n")
            created = self._act(f"raise an issue on {repo}: {title}", gh.send, "POST", f"/repos/{repo}/issues",
                                {"title": title, "body": self.safe(body)})
            if not created:
                return None
            # Recorded unlabelled, so a failed label is tried again, see label_give_up
            self.count_give_up(fingerprint, repo, event, created["number"], created["html_url"], False)
            log.info("raised %s for the %s give-up on %s#%s", created["html_url"], kind, repo, number,
                     extra={"event": "give_up_issue"})
            # After it is opened, so the agent starts once, on the issue being labelled
            self.label_give_up(gh, fingerprint)
            return created["html_url"]
        except GitHubError as e:
            log.warning("couldn't raise the %s give-up issue for %s#%s: %s", kind, repo, number, e)
            return None

    def give_up_allowed(self, repo: str, number: int, kind: str) -> bool:
        """Whether today's cap, UTC, allows another give-up issue, reopen or nudge."""
        day = iso(self.clock())[:10]
        today = self.state.data.get("giveUpsDay") or {}
        count = today.get("count", 0) if today.get("day") == day else 0
        if count < self.config.give_up_issues.max_per_day:
            return True
        log.warning("not raising an issue for the %s give-up on %s#%s, %s give-up issues were raised today, the "
                    "giveUpIssues.maxPerDay cap", kind, repo, number, count, extra={"event": "give_up_capped"})
        return False

    def label_give_up(self, gh: GitHub, fingerprint: str) -> bool:
        """Labels a give-up issue its record says isn't labelled yet, as the label starts the agent. A failure is tried
        again on the next give-up for it, or the next poll, see retry_give_up_labels, but a 404 or 410, the issue deleted
        or transferred, drops the record instead. True when it is labelled."""
        record = (self.state.data.get("giveUps") or {}).get(fingerprint)
        if not record or record.get("labelled", True) or self.config.dry_run:
            return bool(record)
        repo = record.get("repo") or fingerprint.split(" ", 1)[1].rsplit("#", 1)[0]
        try:
            gh.send("POST", f"/repos/{repo}/issues/{record['issue']}/labels", {"labels": [self.config.label]})
        except GitHubError as e:
            if e.status in (404, 410):
                # Deleted or transferred before it was labelled: the record goes, so the next give-up raises a new one
                # and no poll tries to label it again
                log.warning("%s, the give-up issue for %s, is gone, forgetting it: %s", record.get("url"), fingerprint,
                            e)
                del self.state.data["giveUps"][fingerprint]
                self.state.save()
                return False
            log.warning("couldn't label %s, trying again next poll: %s", record.get("url"), e)
            return False
        record["labelled"] = True
        self.state.save()
        return True

    def retry_give_up_labels(self, managed: Dict[str, bool]) -> None:
        """Labels the give-up issues whose label failed, in the repositories this server manages."""
        for fingerprint, record in list((self.state.data.get("giveUps") or {}).items()):
            repo = record.get("repo")
            if record.get("labelled", True) or not repo or not managed.get(repo.lower()):
                continue
            try:
                self.label_give_up(self.client(repo), fingerprint)
            except Exception:  # noqa: BLE001 - one record mustn't stop the poll
                log.exception("labelling %s failed", record.get("url"), extra={"event": "poll_exception"})

    def count_give_up(self, fingerprint: str, repo: str, event: str, issue: int, url: str, labelled: bool) -> None:
        day = iso(self.clock())[:10]
        today = self.state.data.get("giveUpsDay") or {}
        count = today.get("count", 0) if today.get("day") == day else 0
        self.state.data["giveUpsDay"] = {"day": day, "count": count + 1}
        self.state.data.setdefault("giveUps", {})[fingerprint] = {"event": event, "issue": issue, "url": url,
                                                                 "repo": repo, "labelled": labelled,
                                                                 "at": iso(self.clock())}
        self.state.save()

    @staticmethod
    def see(url: Optional[str]) -> str:
        """The sentence a give-up's notice links its issue with, or nothing."""
        return f"\n\nThe Claude agent is asked to look into it on {url}." if url else ""

    # --- reading

    def can_write(self, gh: GitHub, repo: str, login: str) -> bool:
        key = f"{repo}:{login}".lower()
        if key not in self._permissions:
            try:
                self._permissions[key] = gh.get(f"/repos/{repo}/collaborators/{login}/permission").get("permission", "")
            except GitHubError as e:
                log.warning("couldn't get %s's permission on %s: %s", login, repo, e)
                return False
        return self._permissions[key] in WRITE

    def status_comments(self, comments: List[Dict]) -> List[Dict]:
        """The agent's status comments, with their run ids and handled-through times."""
        found = []
        for c in comments:
            body = c.get("body") or ""
            if c["user"]["login"] != self.config.agent_bot or not body.startswith(STATUS_MARKER):
                continue
            first = body.split("\n", 1)[0]
            run = re.search(r"run=([0-9]+)", first)
            handled = re.search(r"handled-through=([0-9TZ:-]+)", first)
            found.append({"run": int(run.group(1)) if run else None,
                          "handled": handled.group(1) if handled else None, "comment": c})
        return found

    def run(self, gh: GitHub, repo: str, run_id: int, runs: Dict[int, Dict]) -> Optional[Dict]:
        if run_id in runs:
            return runs[run_id]
        try:
            runs[run_id] = gh.get(f"/repos/{repo}/actions/runs/{run_id}")
        except GitHubError as e:
            log.warning("couldn't read run %s on %s: %s", run_id, repo, e)
            runs[run_id] = None
        return runs[run_id]

    def agent_runs(self, gh: GitHub, repo: str) -> Dict[int, Dict]:
        try:
            runs = gh.get(f"/repos/{repo}/actions/workflows/{self.config.agent_workflow}/runs",
                          {"per_page": 50}).get("workflow_runs", [])
        except GitHubError as e:
            log.warning("couldn't list %s's agent runs: %s", repo, e)
            runs = []
        return {r["id"]: r for r in runs}

    def human_comments(self, gh: GitHub, repo: str, item: Dict, comments: List[Dict]) -> List[Dict]:
        """Comments, reviews and inline comments by people who can start the agent, as {at, by, url, id}."""
        found = []
        for c in comments:
            found.append({"at": c["created_at"], "by": c["user"], "url": c["html_url"], "id": f"comment-{c['id']}",
                          "body": c.get("body") or ""})
        if item.get("pull_request"):
            number = item["number"]
            for r in gh.paginate(f"/repos/{repo}/pulls/{number}/reviews"):
                # Approvals are for the merge, an empty COMMENTED review is only the container of inline comments
                if not (r.get("state") == "CHANGES_REQUESTED" or
                        (r.get("state") == "COMMENTED" and (r.get("body") or "").strip())):
                    continue
                found.append({"at": r.get("submitted_at"), "by": r["user"], "url": r["html_url"],
                              "id": f"review-{r['id']}", "body": r.get("body") or ""})
            for c in gh.paginate(f"/repos/{repo}/pulls/{number}/comments"):
                found.append({"at": c["created_at"], "by": c["user"], "url": c["html_url"],
                              "id": f"inline-{c['id']}", "body": c.get("body") or ""})
        bots = (self.config.agent_bot, self.config.orchestrator_bot)
        # A /claude-review comment asks the Claude reviewer for a review, not the agent, issue #235
        return [c for c in found if c["at"] and (c["by"] or {}).get("type") != "Bot" and c["by"]["login"] not in bots
                and not c["body"].lstrip().startswith(REVIEW_REQUEST)]

    # --- where each repository is managed, by its RUNNER_PREFIX Actions variable, as its runners are chosen

    def runner_prefix(self, gh: GitHub, repo: str) -> str:
        return read_runner_prefix(gh, repo)

    def manages(self, gh: GitHub, repo: str) -> bool:
        """Whether this server acts on the repository, its RUNNER_PREFIX read afresh. Fails safe: when the variable
        can't be read, no, as two servers acting is worse than none for a poll."""
        try:
            prefix = self.runner_prefix(gh, repo)
        except Exception as e:  # noqa: BLE001
            log.warning("%s: couldn't read its RUNNER_PREFIX, not acting on it until it can be read: %s", repo, e)
            return False
        mine = prefix == self.config.runner_prefix
        previous = self._where.get(repo.lower())
        if previous != prefix:
            if mine:
                log.info("%s: RUNNER_PREFIX is %s, managed by this, the %s cluster's server", repo, prefix, prefix)
            else:
                log.info("%s: RUNNER_PREFIX is %s, managed by the %s cluster's server, not acting", repo, prefix,
                         prefix)
            if mine and previous is not None:
                self.forget_merges(repo)
            self._where[repo.lower()] = prefix
        return mine

    def forget_merges(self, repo: str) -> None:
        """A repository managed elsewhere for a while is back: its merges this server hadn't finished are forgotten, as
        the other server may have merged them since. check_approval starts them again from their approvals, as after a
        restart. A merge this server made and was watching is still watched."""
        for key in [k for k, m in self.state.merges.items()
                    if m["repo"].lower() == repo.lower() and m["phase"] in ("agent", "checks", "merge")]:
            log.info("%s: managed here again, starting the merge of %s again from its approval", repo, key)
            del self.state.merges[key]
        self.state.save()

    # --- the poll

    def poll(self) -> None:
        managed: Dict[str, bool] = {}
        for repository in self.config.repositories:
            try:
                gh = self.client(repository.repo)
                managed[repository.repo.lower()] = self.manages(gh, repository.repo)
                if managed[repository.repo.lower()]:
                    self.poll_repository(repository)
            except Exception:  # noqa: BLE001 - one repository's failure mustn't stop the others
                managed.setdefault(repository.repo.lower(), False)
                log.exception("polling %s failed", repository.repo, extra={"event": "poll_exception"})
        self.retry_give_up_labels(managed)
        self.advance_merges(managed)

    def poll_repository(self, repository: Repository) -> None:
        repo = repository.repo
        gh = self.client(repo)
        self._permissions = {}
        issues = gh.paginate(f"/repos/{repo}/issues", {"state": "open", "labels": self.config.label})
        open_pulls = gh.paginate(f"/repos/{repo}/pulls", {"state": "open"})
        pulls = [p for p in open_pulls if p["user"]["login"] == self.config.agent_bot]
        items = {i["number"]: i for i in issues}
        for p in pulls:
            if p["number"] not in items:
                items[p["number"]] = {"number": p["number"], "title": p["title"], "pull_request": {},
                                      "html_url": p["html_url"], "user": p["user"]}
        runs = self.agent_runs(gh, repo) if repository.watch else {}
        for number in sorted(items):
            try:
                if repository.watch:
                    self.check_item(gh, repo, items[number], runs, open_pulls)
            except Exception:  # noqa: BLE001
                log.exception("checking %s#%s failed", repo, number, extra={"event": "poll_exception"})
        if repository.merge:
            for p in pulls:
                try:
                    self.check_approval(gh, repo, p)
                except Exception:  # noqa: BLE001
                    log.exception("checking %s#%s's approval failed", repo, p["number"],
                                  extra={"event": "poll_exception"})
        if repository.watch:
            # After the approvals, so a merge in progress for a conflicting pull request is stopped
            for p in pulls:
                try:
                    self.check_conflict(gh, repo, p, runs)
                except Exception:  # noqa: BLE001
                    log.exception("checking %s#%s for conflicts failed", repo, p["number"],
                                  extra={"event": "poll_exception"})

    def check_item(self, gh: GitHub, repo: str, item: Dict, runs: Dict[int, Dict],
                   open_pulls: Optional[List[Dict]] = None) -> None:
        number = item["number"]
        comments = gh.paginate(f"/repos/{repo}/issues/{number}/comments")
        statuses = self.status_comments(comments)
        mine = [c for c in comments if c["user"]["login"] == self.config.orchestrator_bot
                and (c.get("body") or "").startswith(MARKER)]
        now = self.clock()
        self.check_failed_runs(gh, repo, number, statuses, runs, mine, item)
        if self.rerun_cancelled(gh, repo, number):
            # A queued run it cancelled is still cancelling, or was just rerun, which the runs listed before don't show.
            # It is rerun, not nudged
            return

        handled = max((s["handled"] for s in statuses if s["handled"]), default="")
        since = max(handled, iso(now - self.config.lookback_hours * 3600))
        due = iso(now - self.config.nudge_after_minutes * 60)
        unanswered = sorted((c for c in self.human_comments(gh, repo, item, comments) if since < c["at"] <= due),
                            key=lambda c: c["at"])
        unanswered = [c for c in unanswered if self.can_write(gh, repo, c["by"]["login"])]
        notice = next((c for c in mine if c["body"].startswith(NOTICE)), None)
        if not unanswered:
            if notice and "has answered" not in notice["body"]:
                self.edit_notice(gh, repo, number, notice,
                                 f"The Claude agent has answered the comments up to {handled or 'now'}.")
            # A human's comment with no answer is nudged above, the alert only when there is none
            self.check_still_firing(gh, repo, item, comments, statuses, mine, handled, runs, open_pulls or [])
            return

        first = unanswered[0]
        # A run the agent's status comment says is going needs no notice, the status comment says so
        if any(self.going(gh, repo, s, runs) for s in statuses):
            return
        # The scheduler has it queued, or has started a run for it, issue #204: its queue notice says so
        if self.activities is not None and self.activities.busy(repo, number):
            log.debug("%s#%s: the scheduler has it, not nudging", repo, number)
            return
        active = self.active_runs(gh, repo, item, runs, first["at"])
        if active:
            stuck = self.queued_too_long(gh, repo, item, active, runs)
            if stuck and self.rerun_queued(gh, repo, number, stuck):
                return
            links = ", ".join(self.run_link(r) for r in active)
            text = (f"The Claude agent has a run for the comments since {handled or 'the start'}: {links}. "
                    f"It answers them when that run gets to them.")
            if stuck:
                attempt = int(stuck["run"].get("run_attempt") or 1)
                why = (f"in attempt {attempt}, after the orchestration server cancelled and reran it, so it won't "
                       f"again" if attempt > self.config.max_reruns else "and the orchestration server couldn't "
                       f"cancel it")
                queued = (f"Its job {stuck['job'].get('name', '')} has been queued since "
                          f"{stuck['job'].get('created_at')}, {why}.")
                text += (f" {queued} A human may need to check the runner scale set, or cancel the run and mention "
                         f"the agent again.")
                log.warning("%s#%s: gave up on queued run %s, attempt %s: %s", repo, number, stuck["run"]["id"],
                            attempt, queued, extra={"event": "rerun_give_up"})
                url = self.raise_give_up(
                    gh, repo, number, "queuedRerun", f"run-{stuck['run']['id']}-{attempt}",
                    f"An agent run on #{number} is stuck queued",
                    f"The Claude agent's [run]({stuck['run']['html_url']}) on #{number}, for the comments since "
                    f"{handled or 'the start'}, is still queued. {queued} Check the agent's runner scale set for "
                    f"#{number}'s repository, its listener and its runners' pods, with `kubectl` and `flux`, and "
                    f"GitHub's view of the run, `gh run view {stuck['run']['id']}`.", item)
                text += self.see(url)
            self.edit_notice(gh, repo, number, notice, text)
            return
        key = f"nudge {first['id']}"
        if any(c["body"].startswith(f"{MARKER}: {key} -->") for c in mine):
            return  # nudged once already, a human takes it from here
        others = len(unanswered) - 1
        more = f", and {others} more after it," if others else ""
        self.comment(gh, repo, number, key,
                     f"[this comment by `{first['by']['login']}`]({first['url']}){more} has had no reply since "
                     f"{first['at']}, and no agent run is queued for it. Read the conversation, and answer the comments "
                     f"from humans since your last reply. Posted by the orchestration server, which watches for "
                     f"comments the agent hasn't answered.")

    # --- an alert still firing after the agent answered, issue #144

    def check_still_firing(self, gh: GitHub, repo: str, item: Dict, comments: List[Dict], statuses: List[Dict],
                           mine: List[Dict], handled: str, runs: Dict[int, Dict], open_pulls: List[Dict]) -> None:
        """Nudges the agent when an alert issue's still firing comment shows the alert fired more than
        alert_renudge_minutes after the agent's latest handled-through time, e.g. after a recovery action was refused
        by its rate limit, or a fix didn't clear it. Once per still firing comment and count, up to alert_renudge_max
        nudges per issue, then one notice for a human. Not while an agent run is going or queued, or an open pull
        request refers to the issue, as waiting for a merge isn't stuck."""
        number = item["number"]
        labels = {(lb.get("name") if isinstance(lb, dict) else lb) for lb in item.get("labels") or []}
        if (item.get("pull_request") is not None or self.config.alert_label not in labels
                or self.config.alert_renudge_max <= 0 or not handled):
            return
        firing = None
        for c in comments:
            body = c.get("body") or ""
            m = STILL_FIRING.search(body)
            if m and (c.get("user") or {}).get("type") == "Bot" and (firing is None or c["id"] > firing[0]["id"]):
                firing = (c, int(m.group(2)))
        if firing is None:
            return
        comment, count = firing
        last = comment.get("updated_at") or comment.get("created_at")
        if parse_time(last) - parse_time(handled) <= self.config.alert_renudge_minutes * 60:
            return
        key = f"nudge still-firing {comment['id']}-{count}"
        if any(c["body"].startswith(f"{MARKER}: {key} -->") for c in mine):
            return
        if any(self.going(gh, repo, s, runs) for s in statuses) or self.active_runs(gh, repo, item, runs, ""):
            return
        if self.activities is not None and self.activities.busy(repo, number):
            return  # the scheduler has it queued or running, issue #204
        pull = self.referring_pull(open_pulls, repo, number)
        if pull:
            log.debug("%s#%s: still firing, but pull request #%s refers to it, waiting for it", repo, number,
                      pull["number"])
            return
        nudged = sum(1 for c in mine if c["body"].startswith(STILL_FIRING_NUDGE))
        if nudged >= self.config.alert_renudge_max:
            if not any(c["body"].startswith(STILL_FIRING_NOTICE) for c in mine):
                log.warning("%s#%s: its alert is still firing after %s nudges, giving up", repo, number, nudged,
                            extra={"event": "still_firing_give_up"})
                url = self.raise_give_up(
                    gh, repo, number, "stillFiring", f"{comment['id']}-{count}",
                    f"The alert on #{number} is still firing after the agent's fixes",
                    f"The alert on #{number} is [still firing]({comment.get('html_url', '')}), last at {last}, after "
                    f"the orchestration server nudged the Claude agent about it {nudged} times since it answered, "
                    f"alertRenudgeMax. Read #{number}'s conversation for what was tried, find out why it didn't clear "
                    f"the alert, from the metrics, logs and the cluster, and fix the cause another way.", item)
                self.comment(gh, repo, number, "notice still-firing",
                             f"The alert on #{number} is [still firing]({comment.get('html_url', '')}), last at "
                             f"{last}, after the orchestration server nudged the Claude agent about it {nudged} "
                             f"times since it answered. A human should look at it: the agent's fixes haven't cleared "
                             f"it, and it won't be nudged about this alert again.{self.see(url)}",
                             f"post a notice on {repo}#{number}: still firing after {nudged} nudges, for a human")
            return
        self.comment(gh, repo, number, key,
                     f"the alert on #{number} is [still firing]({comment.get('html_url', '')}), last at {last}, "
                     f"{count} notification{'' if count == 1 else 's'} in that comment, since you last answered at "
                     f"{handled}, and no agent run or pull request is going for it. Check whether your fix worked, "
                     f"e.g. a recovery action that was refused or rate limited, or a merged change that didn't clear "
                     f"it, and carry on: act again, or open a pull request with the fix. Nudge {nudged + 1} of "
                     f"{self.config.alert_renudge_max}. Posted by the orchestration server, which watches alert issues "
                     f"that keep firing after the agent answered.",
                     f"nudge {repo}#{number}, its alert still firing at {last} since the agent answered at {handled}")

    @staticmethod
    def referring_pull(open_pulls: List[Dict], repo: str, number: int) -> Optional[Dict]:
        """An open pull request whose description refers to the issue, by #number, owner/repo#number or its URL."""
        ref = re.compile(rf"(?:(?<![\w/.-])|{re.escape(repo)})#{number}(?!\d)|/{re.escape(repo)}/issues/{number}(?!\d)",
                         re.IGNORECASE)
        return next((p for p in open_pulls if ref.search(p.get("body") or "")), None)

    def edit_notice(self, gh, repo, number, notice, text):
        """Posts the item's one notice, or edits it when what it says has changed."""
        body = f"{NOTICE}\n{self.safe(text)}"
        if notice is None:
            if "has answered" in text:
                return
            self._act(f"post the notice on {repo}#{number}", gh.send, "POST",
                      f"/repos/{repo}/issues/{number}/comments", {"body": body})
        elif notice["body"] != body:
            self._act(f"edit the notice on {repo}#{number}", gh.send, "PATCH",
                      f"/repos/{repo}/issues/comments/{notice['id']}", {"body": body})

    def going(self, gh, repo, s: Dict, runs) -> bool:
        """Whether a status comment's run is still going."""
        if not s["run"] or s["handled"]:
            return False
        r = self.run(gh, repo, s["run"], runs)
        return bool(r) and r.get("status") != "completed"

    def active_runs(self, gh, repo, item, runs, since: str) -> List[Dict]:
        """The agent's workflow's runs queued or going for an issue or pull request, by its title, created since the
        comment, e.g. waiting for a runner, before the agent posts its status comment."""
        active: Dict[int, Dict] = {}
        since_ts = parse_time(since) - 60
        for r in runs.values():
            if (r.get("status") != "completed" and r.get("display_title") == item.get("title")
                    and parse_time(r.get("created_at")) >= since_ts):
                active[r["id"]] = r
        return [active[k] for k in sorted(active)]

    @staticmethod
    def run_link(r: Dict) -> str:
        attempt = int(r.get("run_attempt") or 1)
        label = r.get("status", "running").replace("_", " ") + (f", attempt {attempt}" if attempt > 1 else "")
        return f"[{label}]({r['html_url']})"

    # --- a run whose job GitHub leaves queued, issue #128

    def queued_too_long(self, gh, repo, item, active: List[Dict], runs) -> Optional[Dict]:
        """The item's one run going, when a job of it has been queued longer than queued_rerun_minutes and none is in
        progress, as {run, job}. None when there is another run going for the item, as rerunning the one in its
        concurrency group could cancel the newer one, or a job is in progress, waiting or pending, e.g. for its
        concurrency group or an environment, or when the run's jobs can't be read."""
        if self.config.queued_rerun_minutes <= 0 or len(active) != 1:
            return None
        r = active[0]
        if r.get("status") != "queued":
            return None
        # Any of the agent's runs going for the item, not only those since the comment
        if any(o["id"] != r["id"] and o.get("status") != "completed" and o.get("display_title") == item.get("title")
               for o in runs.values()):
            return None
        try:
            jobs = gh.paginate(f"/repos/{repo}/actions/runs/{r['id']}/jobs", {"filter": "latest"}, key="jobs")
        except GitHubError as e:
            log.warning("couldn't read run %s's jobs on %s: %s", r["id"], repo, e)
            return None
        if any(j.get("status") not in ("queued", "completed") for j in jobs):
            return None
        limit = self.clock() - self.config.queued_rerun_minutes * 60
        queued = [j for j in jobs if j.get("status") == "queued" and 0 < parse_time(j.get("created_at")) <= limit]
        if not queued:
            return None
        return {"run": r, "job": min(queued, key=lambda j: j.get("created_at") or ""), "jobs": jobs}

    def rerun_queued(self, gh, repo, number, stuck: Dict) -> bool:
        """Cancels a run GitHub has left queued and reruns its cancelled jobs. The jobs that passed, authorise, keep
        their outputs, so the rerun is the same run, for the same comment, authorised as before. When no job has passed,
        e.g. authorise is the one queued, a rerun would authorise the orchestrator's App, not the comment's author, so
        it is only cancelled, and the next poll nudges the agent, which starts a new run. False when it has been rerun
        max_reruns times already, or can't be cancelled."""
        r, job = stuck["run"], stuck["job"]
        attempt = int(r.get("run_attempt") or 1)
        if attempt > self.config.max_reruns:
            return False
        rerun = any(j.get("conclusion") == "success" for j in stuck["jobs"])
        what = "cancel and rerun" if rerun else "cancel, for a nudge to replace,"
        try:
            self._act(f"{what} queued run {r['id']} on {repo}#{number}, attempt {attempt}, its job "
                      f"{job.get('name', '')} queued since {job.get('created_at')}",
                      gh.send, "POST", f"/repos/{repo}/actions/runs/{r['id']}/cancel")
        except GitHubError as e:
            log.warning("couldn't cancel %s's queued run %s: %s", repo, r["id"], e)
            return False
        if self.config.dry_run:
            return True
        self._cancelled.setdefault(f"{repo}#{number}".lower(), {})[r["id"]] = (attempt, rerun)
        # Cancelling a run with no runner takes seconds, rerun it now if it has, else on a later poll
        for _ in range(6):
            self.sleep(5)
            if self.rerun_cancelled(gh, repo, number) != "cancelling":
                break
        return True

    def rerun_cancelled(self, gh, repo, number) -> str:
        """Reruns the item's runs it cancelled, once they have finished cancelling: "cancelling" while one still is,
        "reran" when it reran one, else "". A restart forgets them, the comment is nudged instead, which starts a new
        run."""
        key = f"{repo}#{number}".lower()
        cancelling = False
        reran = False
        for run_id, (attempt, rerun) in list(self._cancelled.get(key, {}).items()):
            try:
                r = gh.get(f"/repos/{repo}/actions/runs/{run_id}")
            except GitHubError as e:
                log.warning("couldn't read %s's cancelled run %s: %s", repo, run_id, e)
                cancelling = True
                continue
            if int(r.get("run_attempt") or 1) != attempt:
                del self._cancelled[key][run_id]  # rerun already, e.g. by a human
                continue
            if r.get("status") != "completed":
                cancelling = True
                continue
            del self._cancelled[key][run_id]
            if not rerun:
                continue
            try:
                self._act(f"rerun {repo}'s cancelled queued run {run_id}, after attempt {attempt}",
                          gh.send, "POST", f"/repos/{repo}/actions/runs/{run_id}/rerun-failed-jobs")
                reran = True
            except GitHubError as e:
                log.warning("couldn't rerun %s's cancelled run %s, the comment is nudged instead: %s", repo, run_id, e)
        if not self._cancelled.get(key):
            self._cancelled.pop(key, None)
        return "cancelling" if cancelling else "reran" if reran else ""

    def check_failed_runs(self, gh, repo, number, statuses, runs, mine, item: Optional[Dict] = None) -> None:
        """A status comment with no handled-through time, whose run failed: its finish step never ran."""
        cutoff = self.clock() - self.config.lookback_hours * 3600
        finished = {s["run"] for s in statuses if s["handled"]}
        for s in statuses:
            if not s["run"] or s["handled"] or s["run"] in finished:
                continue
            if parse_time(s["comment"]["created_at"]) < cutoff:
                continue
            r = self.run(gh, repo, s["run"], runs)
            if not r or r.get("status") != "completed" or r.get("conclusion") not in FAILED:
                continue
            attempt = int(r.get("run_attempt") or 1)
            if attempt <= self.config.max_reruns:
                try:
                    self._act(f"rerun {repo}'s run {r['id']}, attempt {attempt} {r['conclusion']}",
                              gh.send, "POST", f"/repos/{repo}/actions/runs/{r['id']}/rerun-failed-jobs")
                    continue
                except GitHubError as e:
                    log.warning("couldn't rerun %s's run %s: %s", repo, r["id"], e)
            key = f"nudge run-{r['id']}"
            if any(c["body"].startswith(f"{MARKER}: {key} -->") for c in mine):
                continue
            log.warning("%s#%s: run %s ended %s after %s attempts, nudging the agent", repo, number, r["id"],
                        r["conclusion"], attempt, extra={"event": "rerun_give_up"})
            url = self.raise_give_up(
                gh, repo, number, "failedRerun", f"run-{r['id']}-{attempt}",
                f"The agent's runs on #{number} keep failing",
                f"The Claude agent's [run]({r['html_url']}) on #{number} ended, {r['conclusion']}, after {attempt} "
                f"attempts, before it finished its work, and the orchestration server reran it as many times as "
                f"maxReruns allows, {self.config.max_reruns}. Read its failed jobs' logs, `gh run view {r['id']} "
                f"--log-failed`, and find out why the agent's runs fail, e.g. the runner, the workflow or the agent's "
                f"own tools.", item)
            self.comment(gh, repo, number, key,
                         f"your [run]({r['html_url']}) on #{number} ended, {r['conclusion']}, after {attempt} attempts, "
                         f"before it finished its work. Read the conversation, carry on with what it was doing, and "
                         f"answer the comments from humans since your last reply.{self.see(url)}")

    # --- a pull request that conflicts with its base branch, issue #135

    def check_conflict(self, gh: GitHub, repo: str, pull: Dict, runs: Dict[int, Dict]) -> None:
        """Nudges the agent to rebase a pull request from its branches that conflicts with its base branch, once per
        head and base commit pair, when no agent run is going for it, and not again for a new base once the agent has
        answered a nudge for the same head, issue #140. GitHub reports mergeable null while it works it
        out, the next poll looks again. Stops a merge in progress for it, as the rebase changes its head, so the
        approval no longer matches it."""
        number = pull["number"]
        head = pull["head"]
        if (pull["user"]["login"] != self.config.agent_bot or not head["ref"].startswith(self.config.branch_prefix)
                or (head.get("repo") or {}).get("full_name", "").lower() != repo.lower()):
            return
        full = gh.get(f"/repos/{repo}/pulls/{number}")
        if full.get("state") != "open":
            return
        if full.get("mergeable") is None:
            log.debug("%s#%s: GitHub is still working out whether it conflicts, looking again next poll", repo, number)
            return
        if full.get("mergeable") is not False and full.get("mergeable_state") != "dirty":
            return
        head_sha = full["head"]["sha"]
        base_ref = (full.get("base") or {}).get("ref", "")
        base_sha = (full.get("base") or {}).get("sha", "")
        try:
            # The base branch's head now, as the pull request's base sha can lag behind it
            base_sha = gh.get(f"/repos/{repo}/branches/{base_ref}")["commit"]["sha"]
        except (GitHubError, KeyError, TypeError) as e:
            log.warning("couldn't read %s's branch %s, using the pull request's base %s: %s", repo, base_ref, base_sha, e)
        comments = gh.paginate(f"/repos/{repo}/issues/{number}/comments")
        mine = [c for c in comments if c["user"]["login"] == self.config.orchestrator_bot
                and (c.get("body") or "").startswith(MARKER)]
        merge = self.state.merges.get(f"{repo}#{number}")
        stopping = bool(merge and merge["phase"] in ("agent", "checks", "merge")
                        and merge.get("dry", False) == self.config.dry_run)
        key = f"nudge conflict {head_sha[:12]}-{base_sha[:12]}"
        nudged = any(c["body"].startswith(f"{MARKER}: {key} -->") for c in mine)
        if not nudged and not stopping and self.conflict_answered(comments, mine, head_sha):
            # The agent answered a nudge for this head without rebasing it, e.g. as a human must decide what happens
            # to it, issue #140. A new base commit doesn't change that answer, a new head nudges again. A merge in
            # progress is still stopped, with a nudge, as a human has approved it since
            log.debug("%s#%s: the agent answered the conflict nudge for head %s, not nudging again for %s",
                      repo, number, head_sha[:12], base_sha[:12])
            return
        if not nudged and not self.agent_busy(gh, repo, pull, comments, runs):
            text = (f"#{number} conflicts with `{base_ref}`, its head {head_sha[:12]} with `{base_ref}` at "
                    f"{base_sha[:12]}, and no agent run is queued for it. Fetch, rebase the branch on "
                    f"`origin/{base_ref}`, resolve the conflicts keeping both sides' intent, build and test again, "
                    f"push it with `push-branch --rebased`, and say which conflicts you resolved and how.")
            if stopping or self.approved(gh, repo, number):
                text += (" It was approved, but the rebase changes its head, so the approval no longer matches it: "
                         "say that a human must review and approve it again after the rebase.")
            text += " Posted by the orchestration server, which watches the agent's pull requests for conflicts."
            self.comment(gh, repo, number, key, text,
                         f"nudge {repo}#{number} to resolve conflicts with {base_ref} at {base_sha[:12]}")
            nudged = True
        if stopping and nudged:
            self.comment(gh, repo, number, "merge",
                         f"@{merge['approver']} approved {merge['sha']}, but it wasn't merged, as it conflicts with "
                         f"`{base_ref}`. The Claude agent has been asked to rebase it. Review and approve it again "
                         f"once it has.")
            merge["phase"] = "failed"
            self.state.save()

    def conflict_answered(self, comments: List[Dict], mine: List[Dict], head_sha: str) -> bool:
        """Whether the agent has commented since the latest conflict nudge for the head, whatever its base, issue #140.
        Its status comments and reports between agents aren't answers."""
        prefix = f"{MARKER}: nudge conflict {head_sha[:12]}-"
        nudges = [c for c in mine if c["body"].startswith(prefix)]
        if not nudges:
            return False
        last = max(nudges, key=lambda c: c["id"])
        return any(c["id"] > last["id"] and c["user"]["login"] == self.config.agent_bot
                   and not (c.get("body") or "").startswith((STATUS_MARKER, "<!-- claude-agent-report"))
                   for c in comments)

    def agent_busy(self, gh: GitHub, repo: str, pull: Dict, comments: List[Dict], runs: Dict[int, Dict]) -> bool:
        """Whether an agent run is going or queued for the pull request, by its status comments or its title."""
        if any(self.going(gh, repo, s, runs) for s in self.status_comments(comments)):
            return True
        return bool(self.active_runs(gh, repo, pull, runs, ""))

    def approved(self, gh: GitHub, repo: str, number: int) -> bool:
        """Whether a human's latest review of the pull request approves it."""
        latest: Dict[str, Dict] = {}
        for r in gh.paginate(f"/repos/{repo}/pulls/{number}/reviews"):
            if (r.get("user") or {}).get("type") == "Bot" or r.get("state") in ("COMMENTED", "PENDING"):
                continue
            login = r["user"]["login"]
            if login not in latest or r["id"] > latest[login]["id"]:
                latest[login] = r
        return any(r["state"] == "APPROVED" for r in latest.values())

    # --- merging

    def check_approval(self, gh: GitHub, repo: str, pull: Dict) -> None:
        number = pull["number"]
        head = pull["head"]
        if (pull["user"]["login"] != self.config.agent_bot or not head["ref"].startswith(self.config.branch_prefix)
                or (head.get("repo") or {}).get("full_name", "").lower() != repo.lower()):
            return
        latest: Dict[str, Dict] = {}
        for r in gh.paginate(f"/repos/{repo}/pulls/{number}/reviews"):
            if (r.get("user") or {}).get("type") == "Bot" or r.get("state") in ("COMMENTED", "PENDING"):
                continue
            login = r["user"]["login"]
            if login not in latest or r["id"] > latest[login]["id"]:
                latest[login] = r
        key = f"{repo}#{number}"
        existing = self.state.merges.get(key)
        approvals = sorted((r for r in latest.values()
                            if r["state"] == "APPROVED" and self.can_write(gh, repo, r["user"]["login"])),
                           key=lambda r: r["id"], reverse=True)
        if not approvals:
            return
        arrived = None
        if any(r.get("commit_id") == head["sha"] for r in approvals):
            arrived = self.head_arrived(gh, repo, number)
        approval = next((r for r in approvals if self.approves_head(r, head["sha"], arrived)), None)
        if not approval:
            self.ask_approve_again(gh, repo, number, head["sha"], approvals, existing)
            return
        # A dry run's record doesn't stop the real merge once actions are turned on
        if existing and existing["review"] == approval["id"] and existing.get("dry", False) == self.config.dry_run:
            return
        log.info("%s approved %s at %s, merging when its runs pass", approval["user"]["login"], key, head["sha"])
        self.state.merges[key] = {
            "repo": repo, "number": number, "review": approval["id"], "sha": head["sha"], "ref": head["ref"],
            "approver": approval["user"]["login"], "phase": "agent", "started": self.clock(),
            "deadline": self.clock() + self.config.merge_wait_minutes * 60,
            "give_up": self.clock() + self.config.merge_give_up_minutes * 60, "waiting_noted": False,
            "timed_out": False,
            "issues": self.closing_issues(gh, repo, number), "reran": {}, "notes": [], "settled": False, "empty": 0,
            "dry": self.config.dry_run,
        }
        self.state.save()

    def head_arrived(self, gh: GitHub, repo: str, number: int) -> float:
        """When the pull request's head arrived, issue #199: its latest force-push, or its latest commit's committer
        date, a push being no earlier than that, by its timeline. After a force-push GitHub reports a review of the old
        head against the new one, its commit_id follows the head, so only a review submitted since then approves the
        head. A GitHubError is left to the caller, so an approval isn't taken without it."""
        arrived = 0.0
        for e in gh.paginate(f"/repos/{repo}/issues/{number}/timeline", limit=10000):
            if e.get("event") == "head_ref_force_pushed":
                arrived = max(arrived, parse_time(e.get("created_at")))
            elif e.get("event") == "committed":
                arrived = max(arrived, parse_time((e.get("committer") or {}).get("date")))
        return arrived

    @staticmethod
    def approves_head(review: Dict, head_sha: str, arrived: Optional[float]) -> bool:
        """Whether an approving review approves the head: it is reported against the head and was submitted after the
        head arrived, issue #199. A review without a submitted time doesn't."""
        return (review.get("commit_id") == head_sha and arrived is not None
                and parse_time(review.get("submitted_at")) > arrived)

    def ask_approve_again(self, gh: GitHub, repo: str, number: int, head_sha: str, approvals: List[Dict],
                          existing: Optional[Dict]) -> None:
        """Tells the approvers of an earlier head that their approval doesn't count for this one, once per head, issue
        #199, as GitHub may still show the pull request as approved."""
        kind = f"approve-again {head_sha}"
        comments = gh.paginate(f"/repos/{repo}/issues/{number}/comments")
        if any(c["user"]["login"] == self.config.orchestrator_bot
               and (c.get("body") or "").startswith(f"{MARKER}: {kind} -->") for c in comments):
            return
        def what(r: Dict) -> str:
            if existing and existing.get("review") == r["id"] and existing.get("sha") != head_sha:
                return f"of {existing['sha'][:12]}"
            if r.get("commit_id") and r["commit_id"] != head_sha:
                return f"of {r['commit_id'][:12]}"
            return f"at {r.get('submitted_at') or 'an earlier time'}"
        approvers = ", ".join(f"@{r['user']['login']}" for r in approvals)
        approved = "; ".join(f"{r['user']['login']}'s {what(r)}" for r in approvals)
        posted = self.comment(gh, repo, number, kind,
                              f"{approvers}, #{number}'s head has changed to {head_sha[:12]} since your approval "
                              f"({approved}), so the orchestration server won't merge it on that approval, even if "
                              f"GitHub still shows it as approved. Its approval is dismissed and your review requested "
                              f"again. Review the changes and approve again to merge it.",
                              f"ask {approvers} to approve {repo}#{number} again at {head_sha[:12]}")
        self.dismiss_and_rerequest(gh, repo, number, head_sha, approvals, existing, posted)

    def dismiss_and_rerequest(self, gh: GitHub, repo: str, number: int, head_sha: str, approvals: List[Dict],
                              existing: Optional[Dict], posted: Optional[Dict]) -> None:
        """Issue #202: GitHub doesn't dismiss an approval a clean rebase carries over, so the pull request still shows
        Approved and the approver isn't asked to review. Dismisses each carried-over approval, linking the approve-again
        comment, and requests the approvers' reviews again, so it shows Review required and is in their queue. Called
        once per head, with the approve-again comment, and in a dry run only logged. A failure is logged, not raised,
        the comment has already asked them."""
        link = (posted or {}).get("html_url") or f"the approve-again comment on #{number}"
        for r in approvals:
            old = (existing.get("sha") if existing and existing.get("review") == r["id"] else None) or r.get("commit_id")
            since = f"from {old[:12]} " if old and old != head_sha else ""
            message = (f"Head changed {since}to {head_sha[:12]} since this approval, approve the new head, see {link}")
            try:
                self._act(f"dismiss {r['user']['login']}'s approval {r['id']} of {repo}#{number} at {head_sha[:12]}",
                          gh.send, "PUT", f"/repos/{repo}/pulls/{number}/reviews/{r['id']}/dismissals",
                          {"message": message, "event": "DISMISS"})
            except GitHubError as e:
                log.warning("couldn't dismiss %s's approval of %s#%s: %s", r["user"]["login"], repo, number, e)
        logins = [r["user"]["login"] for r in approvals]
        try:
            self._act(f"request {', '.join(logins)}'s review of {repo}#{number} again at {head_sha[:12]}",
                      gh.send, "POST", f"/repos/{repo}/pulls/{number}/requested_reviewers", {"reviewers": logins})
        except GitHubError as e:
            log.warning("couldn't request %s's review of %s#%s again: %s", ", ".join(logins), repo, number, e)

    def closing_issues(self, gh: GitHub, repo: str, number: int) -> List[int]:
        owner, name = repo.split("/", 1)
        try:
            data = gh.graphql(CLOSING_ISSUES, {"owner": owner, "name": name, "number": number})
            return [n["number"] for n in data["repository"]["pullRequest"]["closingIssuesReferences"]["nodes"]]
        except (GitHubError, RuntimeError, KeyError, TypeError) as e:
            log.warning("couldn't read the issues %s#%s closes: %s", repo, number, e)
            return []

    def advance_merges(self, managed: Optional[Dict[str, bool]] = None) -> None:
        """Advances the merges in progress of the repositories this server manages, managed being what this poll
        found, else read afresh, once per repository. A merge of a repository managed elsewhere is left as it is."""
        managed = dict(managed or {})
        for key in list(self.state.merges):
            if key not in self.state.merges:  # forgotten by manages, below
                continue
            m = self.state.merges[key]
            if m["phase"] in ("done", "failed"):
                # Kept so the same approval isn't merged again, forgotten after a week
                if self.clock() - m.get("started", 0) > 7 * 86400:
                    del self.state.merges[key]
                    self.state.save()
                    continue
                # A merge that gave up only on time is looked at again, it merges once its runs pass, issue #165
                if not (m["phase"] == "failed" and m.get("timed_out")):
                    continue
            repository = self.config.repository(m["repo"])
            if not repository or not repository.merge:
                continue
            try:
                gh = self.client(m["repo"])
                if m["repo"].lower() not in managed:
                    managed[m["repo"].lower()] = self.manages(gh, m["repo"])
                if not managed[m["repo"].lower()] or key not in self.state.merges:
                    continue
                self.advance(gh, m)
                self._resumed.add(key)
            except Exception:  # noqa: BLE001
                log.exception("advancing the merge of %s failed", key, extra={"event": "poll_exception"})
            self.state.save()
        self.check_rollouts(managed)

    def advance(self, gh: GitHub, m: Dict) -> None:
        if m["phase"] == "failed":
            self.resume(gh, m)
        if m["phase"] == "agent":
            self.wait_agent(gh, m)
        if m["phase"] == "checks":
            self.wait_checks(gh, m)
        if m["phase"] == "merge":
            self.merge(gh, m)
        if m["phase"] == "watch":
            self.watch(gh, m)

    def agent_going(self, gh: GitHub, m: Dict) -> List[tuple]:
        """The agent's runs still going on the pull request and the issues it closes, (number, run) pairs."""
        repo = m["repo"]
        going = []
        runs: Dict[int, Dict] = {}
        for number in [m["number"]] + m["issues"]:
            for s in self.status_comments(gh.paginate(f"/repos/{repo}/issues/{number}/comments")):
                if s["run"] and not s["handled"]:
                    r = self.run(gh, repo, s["run"], runs)
                    if r and r.get("status") != "completed":
                        going.append((number, r))
        return going

    def give_up_at(self, m: Dict) -> float:
        # A merge recorded before issue #165 has no give_up
        return m.get("give_up") or m.get("started", 0) + self.config.merge_give_up_minutes * 60

    def note_waiting(self, gh: GitHub, m: Dict, what: str) -> None:
        """Past merge_wait_minutes, one notice that the merge is still waiting, not a failure, issue #165."""
        if m.get("waiting_noted"):
            return
        self.comment(gh, m["repo"], m["number"], "merge waiting",
                     f"@{m['approver']} approved {m['sha']}. It isn't merged yet, as {what}\n\nThe orchestration "
                     f"server keeps waiting, and merges it once they have passed, with no new approval, for up to "
                     f"{self.config.merge_give_up_minutes} minutes after the approval. Waiting isn't a failure, the "
                     f"runs may only be queued for a runner.")
        m["waiting_noted"] = True

    def wait_agent(self, gh: GitHub, m: Dict) -> None:
        repo = m["repo"]
        going = self.agent_going(gh, m)
        if not going:
            m["phase"] = "checks"
            return
        if self.clock() < m["deadline"]:
            return
        listing = "\n".join(f"- #{n}: {r['html_url']}" for n, r in going)
        if self.clock() < self.give_up_at(m):
            self.note_waiting(gh, m, f"the Claude agent is still working on it, or on the issue it closes:\n\n{listing}")
            return
        url = self.give_up_merge(gh, m, f"the Claude agent was still working on it, or on the issue it closes, "
                                        f"{self.config.merge_give_up_minutes} minutes after the approval", listing)
        self.comment(gh, repo, m["number"], "merge",
                     f"@{m['approver']} approved #{m['number']}, but it wasn't merged, as the Claude agent was still "
                     f"working on it, or on the issue it closes, {self.config.merge_give_up_minutes} minutes after the "
                     f"approval:\n\n{listing}\n\nThe orchestration server still merges it once they have finished "
                     f"and every workflow run on it has passed, while the approval stands on its head commit. Or "
                     f"approve again, or merge it yourself.{self.see(url)}")
        m.update(phase="failed", timed_out=True, resume_settled=False)

    def give_up_merge(self, gh: GitHub, m: Dict, why: str, evidence: str) -> Optional[str]:
        """A merge that gave up at mergeGiveUpMinutes, issue #252: logs it, and raises an issue for the agent."""
        repo, number, sha = m["repo"], m["number"], m["sha"]
        log.warning("%s#%s: gave up merging %s, as %s", repo, number, sha, why, extra={"event": "merge_give_up"})
        return self.raise_give_up(
            gh, repo, number, "merge", f"{sha}-{m.get('review', '')}",
            f"The merge of #{number} gave up after {self.config.merge_give_up_minutes} minutes",
            f"`{m['approver']}` approved #{number} at {sha}, at {iso(m.get('started') or 0)}, but it wasn't merged, "
            f"as {why}:\n\n{evidence}\n\nThe orchestration server still merges it once every run on it has "
            f"passed, while the approval stands. Find out what holds it up, e.g. runs queued with no runner, a stuck "
            f"agent run or a check that never reports, and fix it, so the merge carries on.")

    def commit_runs(self, gh: GitHub, repo: str, sha: str) -> List[Dict]:
        return gh.get(f"/repos/{repo}/actions/runs", {"head_sha": sha, "per_page": 100}).get("workflow_runs", [])

    def is_transient(self, gh: GitHub, repo: str, r: Dict) -> bool:
        if r.get("conclusion") == "cancelled":
            return True
        texts = []
        try:
            for job in gh.get(f"/repos/{repo}/actions/runs/{r['id']}/jobs").get("jobs", []):
                if job.get("conclusion") not in ("failure", "cancelled", "timed_out"):
                    continue
                try:
                    texts.append(gh.text(f"/repos/{repo}/actions/jobs/{job['id']}/logs"))
                except GitHubError as e:
                    log.info("no log for job %s: %s", job["id"], e)
                for a in gh.get(f"/repos/{repo}/check-runs/{job['id']}/annotations") or []:
                    texts.append(a.get("message") or "")
        except GitHubError as e:
            log.warning("couldn't read run %s's jobs: %s", r["id"], e)
        return any(self.transient.search(t) for t in texts)

    @staticmethod
    def listing(runs: List[Dict]) -> str:
        return "\n".join(f"- [{r['name']}]({r['html_url']}), {r['event']}, attempt {r.get('run_attempt', 1)}: "
                         f"{r['conclusion'] if r['status'] == 'completed' else r['status']}" for r in runs)

    def approved_runs(self, gh: GitHub, repo: str, sha: str) -> List[Dict]:
        """The latest workflow run on the commit of each workflow and event, but the agent's own and the reviewer's."""
        skip = {f".github/workflows/{self.config.agent_workflow}"}
        if self.config.reviewer_workflow:
            skip.add(f".github/workflows/{self.config.reviewer_workflow}")
        latest: Dict[tuple, Dict] = {}
        for r in self.commit_runs(gh, repo, sha):
            if r.get("path", "").split("@")[0] in skip or r.get("event") in AGENT_EVENTS:
                continue
            k = (r.get("workflow_id"), r.get("event"))
            if k not in latest or r["id"] > latest[k]["id"]:
                latest[k] = r
        return sorted(latest.values(), key=lambda r: r["id"])

    def wait_checks(self, gh: GitHub, m: Dict) -> None:
        repo, number, sha = m["repo"], m["number"], m["sha"]
        pull = gh.get(f"/repos/{repo}/pulls/{number}")
        if pull["state"] != "open" or pull["head"]["sha"] != sha:
            state = "merged" if pull.get("merged") else pull["state"]
            self.comment(gh, repo, number, "merge",
                         f"@{m['approver']} approved {sha}, but the pull request is now {state} at "
                         f"{pull['head']['sha']}, so it wasn't merged. Review and approve its head commit.")
            m["phase"] = "failed"
            return
        runs = self.approved_runs(gh, repo, sha)
        pending = sum(1 for r in runs if r["status"] != "completed")
        stuck = 0
        for r in runs:
            if r["status"] != "completed" or r.get("conclusion") not in FAILED:
                continue
            attempt = int(r.get("run_attempt") or 1)
            if m["reran"].get(str(r["id"])) == attempt:
                pending += 1  # rerun requested, the run hasn't restarted yet
            elif attempt <= self.config.max_reruns and self.is_transient(gh, repo, r):
                try:
                    self._act(f"rerun {r['name']} on {repo}, attempt {attempt} {r['conclusion']}", gh.send, "POST",
                              f"/repos/{repo}/actions/runs/{r['id']}/rerun-failed-jobs")
                    m["notes"].append(f"- Reran {r['name']}'s failed jobs after attempt {attempt}, "
                                      f"{r['conclusion']}, the failure looked transient")
                    m["reran"][str(r["id"])] = attempt
                    pending += 1
                except GitHubError as e:
                    log.warning("couldn't rerun %s: %s", r["name"], e)
                    m["notes"].append(f"- Couldn't rerun {r['name']}, the App may need Actions write, "
                                      f"a human can rerun it")
                    stuck += 1
            else:
                stuck += 1
        listing = self.listing(runs)
        if m["notes"]:
            listing += "\n\n" + "\n".join(m["notes"])
        if stuck:
            self.report_checks(gh, m, listing)
            m["phase"] = "failed"
            return
        if not runs:
            m["empty"] += 1
            if m["empty"] > self.config.settle_polls:
                log.info("no workflow runs for %s, nothing to wait for", sha)
                m["phase"] = "merge"
            return
        if pending == 0:
            if m["settled"]:
                m["phase"] = "merge"
                return
            m["settled"] = True
        else:
            m["settled"] = False
        if self.clock() < m["deadline"]:
            return
        # Runs only queued or in progress aren't a failure, e.g. when the runners are busy, issue #165
        if self.clock() < self.give_up_at(m):
            self.note_waiting(gh, m, f"workflow runs on it are still going:\n\n{listing}")
            return
        url = self.give_up_merge(gh, m, f"workflow runs on it were still going {self.config.merge_give_up_minutes} "
                                        f"minutes after the approval", listing)
        text = (f"@{m['approver']} approved {sha}, but it wasn't merged, as workflow runs on it were still going "
                f"{self.config.merge_give_up_minutes} minutes after the approval:\n\n{listing}\n\nThe orchestration "
                f"server still merges it once they have passed, while the approval stands on its head commit. Or "
                f"approve again, or merge it yourself.{self.see(url)}")
        self.comment(gh, repo, number, "merge", text)
        self.note_issues(gh, m, text)
        self.record("merge-give-up", ref=f"{repo}#{number}")
        m.update(phase="failed", timed_out=True, resume_settled=False)

    def resume(self, gh: GitHub, m: Dict) -> None:
        """A merge that gave up only on time, issue #165: merges it once the agent has finished and every workflow run
        on the approved commit has passed, on two polls in a row, while the pull request is open at that commit and the
        approval still stands. Stops looking when one of those no longer holds, or a run failed."""
        repo, number, sha = m["repo"], m["number"], m["sha"]
        pull = gh.get(f"/repos/{repo}/pulls/{number}")
        if pull["state"] != "open" or pull["head"]["sha"] != sha or not self.still_approved(gh, m):
            log.info("%s#%s: no longer open at %s with its approval, not resuming its merge", repo, number, sha)
            m["timed_out"] = False
            return
        runs = self.approved_runs(gh, repo, sha)
        failed = [r for r in runs if r["status"] == "completed" and r.get("conclusion") in FAILED]
        if failed:
            self.report_checks(gh, m, self.listing(runs))
            m["timed_out"] = False
            return
        if self.agent_going(gh, m) or any(r["status"] != "completed" for r in runs):
            m["resume_settled"] = False
            return
        if not m.get("resume_settled"):
            m["resume_settled"] = True
            return
        log.info("%s#%s: every run on %s has passed since its merge gave up waiting, merging", repo, number, sha)
        m.update(phase="merge", timed_out=False)

    def still_approved(self, gh: GitHub, m: Dict) -> bool:
        """Whether the approver's latest review is still the approval the merge is for, not dismissed or replaced."""
        latest = None
        for r in gh.paginate(f"/repos/{m['repo']}/pulls/{m['number']}/reviews"):
            if (r.get("user") or {}).get("login") != m["approver"] or r.get("state") in ("COMMENTED", "PENDING"):
                continue
            if latest is None or r["id"] > latest["id"]:
                latest = r
        if not (latest and latest["id"] == m["review"] and latest["state"] == "APPROVED"
                and latest.get("commit_id") == m["sha"]):
            return False
        # Submitted after the head arrived, as a review's commit_id follows a force-pushed head, issue #199
        return self.approves_head(latest, m["sha"], self.head_arrived(gh, m["repo"], m["number"]))

    def note_issues(self, gh: GitHub, m: Dict, text: str) -> None:
        for issue in m["issues"]:
            try:
                self.comment(gh, m["repo"], issue, "merge",
                             f"Pull request #{m['number']} was approved but not merged:\n\n{text}")
            except GitHubError as e:
                log.warning("couldn't comment on %s#%s: %s", m["repo"], issue, e)

    def report_checks(self, gh: GitHub, m: Dict, listing: str) -> None:
        text = (f"@{m['approver']} approved {m['sha']}, but it wasn't merged, as workflow runs on it failed:\n\n"
                f"{listing}\n")
        self.comment(gh, m["repo"], m["number"], f"nudge merge-checks {m['sha']}",
                     f"{text}\nRead the failed jobs' logs with `gh run view <run id> --log-failed`, fix the cause on "
                     f"this pull request's branch, or rerun a transient failure, and say what you did. A human then "
                     f"approves again, or merges it themselves.")
        self.note_issues(gh, m, text)

    def merge(self, gh: GitHub, m: Dict) -> None:
        repo, number, sha = m["repo"], m["number"], m["sha"]
        # Read again, so a switch made since the merge began stops this server merging, the other picks it up
        if not self.manages(gh, repo):
            log.info("%s: not merging #%s, it is managed by another cluster's server now", repo, number)
            return
        try:
            stale = self.stale_base(gh, m)
        except (GitHubError, KeyError, TypeError, ValueError) as e:
            # Not merged on checks that may be stale, looked at again next merge poll, issues #182 and #189
            if self.clock() < self.give_up_at(m):
                log.warning("%s#%s: couldn't compare %s with its base branch, looking again next poll: %s",
                            repo, number, sha, e)
                return
            url = self.give_up_merge(gh, m, f"the orchestration server still couldn't compare {sha} with its base "
                                            f"branch {self.config.merge_give_up_minutes} minutes after the approval",
                                     f"```\n{e}\n```")
            self.comment(gh, repo, number, "merge",
                         f"Approved by @{m['approver']}, but it wasn't merged, as the orchestration server couldn't "
                         f"compare {sha} with its base branch, to check the base hasn't released its image versions, "
                         f"or changed the files or components it changes, since its checks ran:\n\n```\n{e}\n```\n\n"
                         f"Approve it again, or merge it yourself.{self.see(url)}")
            m.update(phase="failed", timed_out=False)
            return
        if stale and stale["versions"]:
            self.report_stale_versions(gh, m, stale["base_ref"], stale["base_sha"], stale["versions"])
            m.update(phase="failed", timed_out=False)
            return
        if stale and (stale["files"] or stale["components"]):
            self.report_stale_base(gh, m, stale)
            m.update(phase="failed", timed_out=False)
            return
        # Before merging, as the merge may replace this server, issue #253
        self.expect_rollout(gh, m)
        try:
            # sha: only the approved commit is merged, as gh pr merge --match-head-commit
            result = self._act(f"merge {repo}#{number} at {sha}", gh.send, "PUT",
                               f"/repos/{repo}/pulls/{number}/merge", {"merge_method": "squash", "sha": sha})
        except GitHubError as e:
            refused = str(e)
            result = self.already_merged(gh, m, e)
        if result is False:
            m.pop("rollout", None)
            self.comment(gh, repo, number, "merge",
                         f"Approved by @{m['approver']}, but it can't be merged yet:\n\n```\n{refused}\n```\n\n"
                         f"Approve it again once that's fixed, or merge it yourself.")
            m.update(phase="failed", timed_out=False)
            return
        try:
            self._act(f"delete {repo}'s branch {m['ref']}", gh.send, "DELETE", f"/repos/{repo}/git/refs/heads/{m['ref']}")
        except GitHubError as e:
            log.warning("couldn't delete %s's branch %s: %s", repo, m["ref"], e)
        self.comment(gh, repo, number, "merge",
                     f"Merged after @{m['approver']}'s approval, once every workflow run on {sha} had passed.")
        m["merge_sha"] = (result or {}).get("sha", "")
        m.update(phase="watch", deadline=self.clock() + self.config.merge_watch_minutes * 60, settled=False, empty=0,
                 merged_at=(result or {}).get("merged_at") or self.clock())
        self.merged_rollout(gh, m)
        if self.config.dry_run:
            m["phase"] = "done"

    def already_merged(self, gh: GitHub, m: Dict, error: GitHubError):
        """When the merge was refused as the pull request is merged already, at the approved commit, e.g. by this
        server before a restart that lost the state it saved after, issue #253: the merge's result, so it carries on
        as merged. Otherwise False, the merge failed."""
        try:
            pull = gh.get(f"/repos/{m['repo']}/pulls/{m['number']}")
        except GitHubError as e:
            log.warning("couldn't read %s#%s after its merge was refused: %s", m["repo"], m["number"], e)
            return False
        if pull.get("merged") and (pull.get("head") or {}).get("sha") == m["sha"]:
            log.info("%s#%s was merged already at %s, carrying on: %s", m["repo"], m["number"], m["sha"], error)
            # When it really merged, before the restart, not now, for the rollout check's HelmRelease release time
            return {"sha": pull.get("merge_commit_sha") or "", "merged_at": parse_time(pull.get("merged_at"))}
        return False

    def components(self, gh: GitHub, repo: str, path: str, ref: str) -> Dict[str, List["re.Pattern"]]:
        """The repository's components, issue #189, from its componentsFile at ref: {"components": {name: regex or
        [regex, ...]}}, Python regular expressions searched for in each changed file's path, as bin/ci-changes.sh's
        grep -E. {} when the file isn't there. Raises ValueError when it isn't valid, so a broken file doesn't quietly
        turn the check off."""
        if not path:
            return {}
        try:
            content = gh.get(f"/repos/{repo}/contents/{urllib.parse.quote(path)}", {"ref": ref})
        except GitHubError as e:
            if e.status == 404:
                return {}
            raise
        try:
            data = json.loads(base64.b64decode((content or {}).get("content") or "").decode())
        except (ValueError, UnicodeDecodeError) as e:
            raise ValueError(f"{path} at {ref} isn't JSON: {e}") from e
        groups = data.get("components") if isinstance(data, dict) else None
        if not isinstance(groups, dict):
            raise ValueError(f"{path} at {ref} has no components object")
        result: Dict[str, List[re.Pattern]] = {}
        for name, patterns in groups.items():
            patterns = [patterns] if isinstance(patterns, str) else patterns
            if not isinstance(patterns, list) or not patterns or not all(isinstance(x, str) and x for x in patterns):
                raise ValueError(f"{path}'s component {name} must be a regular expression or a list of them")
            try:
                result[name] = [re.compile(x) for x in patterns]
            except re.error as e:
                raise ValueError(f"{path}'s component {name} has an invalid regular expression: {e}") from e
        return result

    def stale_base(self, gh: GitHub, m: Dict) -> Optional[Dict]:
        """What both the pull request and its base branch have changed since the pull request's merge base, or None
        when the base hasn't moved on: {base_ref, base_sha, versions, files, components}. versions, issue #182, are
        the repository's versionFiles both changed: its version checks ran against a base without the base's release,
        and GitHub reports it mergeable when both sides changed the file to the same text. files and components, issue
        #189, are the files both changed, and the components, from its componentsFile, whose files both changed: its
        checks ran on code without the base's change to them, so each side can pass alone and the combination fail.
        Raises GitHubError when it can't tell, ValueError when the componentsFile isn't valid."""
        repository = self.config.repository(m["repo"])
        patterns = repository.version_files if repository else []
        components_file = repository.components_file if repository else ""
        if not patterns and not components_file:
            return None
        repo, number, sha = m["repo"], m["number"], m["sha"]
        pull = gh.get(f"/repos/{repo}/pulls/{number}")
        base_ref = (pull.get("base") or {}).get("ref") or gh.get(f"/repos/{repo}")["default_branch"]
        # What the base branch changed since the merge base of the approved commit and the branch's head now
        compare = gh.get(f"/repos/{repo}/compare/{sha}...{urllib.parse.quote(base_ref, safe='/')}")
        if not compare.get("ahead_by"):
            return None
        base_files = {f.get("filename", "") for f in compare.get("files") or []} - {""}
        if not base_files:
            return None
        pull_files = {f.get("filename", "") for f in gh.paginate(f"/repos/{repo}/pulls/{number}/files")} - {""}

        def versions(files: set) -> set:
            return {f for f in files if any(fnmatch.fnmatchcase(f, p) for p in patterns)}

        both_files: List[str] = []
        both_components: Dict[str, tuple] = {}
        if components_file:
            both_files = sorted(base_files & pull_files)
            for name, regexes in self.components(gh, repo, components_file, base_ref).items():
                def matching(files: set) -> List[str]:
                    return sorted(f for f in files if any(r.search(f) for r in regexes))
                on_base, on_pull = matching(base_files), matching(pull_files)
                if on_base and on_pull:
                    both_components[name] = (on_base, on_pull)
        both_versions = sorted(versions(base_files) & versions(pull_files)) if patterns else []
        if not (both_versions or both_files or both_components):
            return None
        base_sha = ((compare.get("commits") or [{}])[-1] or {}).get("sha", "")
        return {"base_ref": base_ref, "base_sha": base_sha, "versions": both_versions, "files": both_files,
                "components": both_components}

    def report_stale_base(self, gh: GitHub, m: Dict, stale: Dict) -> None:
        """Asks the agent to rebase, so its checks run again on the combined code, once per approved commit, issue
        #189."""
        base_ref, base_sha = stale["base_ref"], stale["base_sha"]

        def files(names: List[str], limit: int = 10) -> str:
            shown = ", ".join(f"`{f}`" for f in names[:limit])
            return shown + (f" and {len(names) - limit} more" if len(names) > limit else "")

        lines = []
        if stale["files"]:
            lines.append(f"- files both changed: {files(stale['files'])}")
        for name, (on_base, on_pull) in sorted(stale["components"].items()):
            lines.append(f"- component `{name}`: `{base_ref}` changed {files(on_base)}, this pull request "
                         f"changes {files(on_pull)}")
        at = f" at {base_sha[:12]}" if base_sha else ""
        text = (f"@{m['approver']} approved {m['sha']}, but it wasn't merged, as `{base_ref}`{at} has changed "
                f"what this pull request changes since its merge base:\n\n" + "\n".join(lines) + "\n\n"
                f"Its checks ran on code without `{base_ref}`'s changes, so each can pass alone and the combination "
                f"fail on `{base_ref}`.\n")
        what = sorted(stale["components"]) or stale["files"][:3]
        self.comment(gh, m["repo"], m["number"], f"nudge merge-base {m['sha']}",
                     f"{text}\nFetch, rebase the branch on `origin/{base_ref}`, resolve anything that no longer fits "
                     f"together, raise any image version again from `{base_ref}`'s, build and test again, push it "
                     f"with `push-branch --rebased`, and wait for its checks. A human then approves again.",
                     f"nudge {m['repo']}#{m['number']} to rebase, {base_ref} changed {', '.join(what)}")
        self.note_issues(gh, m, text)

    def report_stale_versions(self, gh: GitHub, m: Dict, base_ref: str, base_sha: str, files: List[str]) -> None:
        """Asks the agent to rebase and raise the versions again, once per approved commit, issue #182."""
        listing = "\n".join(f"- `{f}`" for f in files)
        at = f" at {base_sha[:12]}" if base_sha else ""
        text = (f"@{m['approver']} approved {m['sha']}, but it wasn't merged, as `{base_ref}`{at} has changed "
                f"these image version files since this pull request's merge base, and it changes them too:\n\n"
                f"{listing}\n\nIts version checks ran against a base without `{base_ref}`'s release, so the "
                f"version it sets may already be released, and merging it would overwrite or fail to publish that "
                f"image.\n")
        self.comment(gh, m["repo"], m["number"], f"nudge merge-version {m['sha']}",
                     f"{text}\nFetch, rebase the branch on `origin/{base_ref}`, raise each version again by one step "
                     f"from `{base_ref}`'s, and everything that refers to it, build and test again, push it with "
                     f"`push-branch --rebased`, and say which versions you chose. A human then approves again.",
                     f"nudge {m['repo']}#{m['number']} to rebase, {base_ref} changed {', '.join(files)}")
        self.note_issues(gh, m, text)

    def watch(self, gh: GitHub, m: Dict) -> None:
        repo, number = m["repo"], m["number"]
        sha = m.get("merge_sha") or (gh.get(f"/repos/{repo}/pulls/{number}").get("merge_commit_sha") or "")
        m["merge_sha"] = sha
        runs = [r for r in self.commit_runs(gh, repo, sha) if r.get("event") in ("push", "workflow_run")] if sha else []
        pending = sum(1 for r in runs if r["status"] != "completed")
        failed = [r for r in runs if r["status"] == "completed"
                  and r.get("conclusion") in ("failure", "timed_out", "startup_failure")]
        if not runs:
            m["empty"] += 1
            if m["empty"] <= self.config.settle_polls:
                return
            self.report_merge(gh, m, "There were no workflow runs on the default branch to watch.")
            m["phase"] = "done"
            return
        # Complete on two polls in a row, a completed run can start another, e.g. by workflow_run
        if pending and self.clock() < m["deadline"]:
            m["settled"] = False
            return
        if not pending and not m["settled"]:
            m["settled"] = True
            return
        listing = self.listing(sorted(runs, key=lambda r: r["id"]))
        if failed:
            names = ", ".join(sorted({r["name"] for r in failed}))
            url = self.raise_failure(gh, m, f"{names} failed after merging #{number}", listing)
            self.comment(gh, repo, number, "merge",
                         f"Workflow runs failed after this merge, {url} is for the Claude agent to fix them:\n\n{listing}")
            outcome = ("A workflow run the merge started on the default branch failed, see the pull request, the "
                       "agent here has an issue to fix it.")
        elif pending:
            self.comment(gh, repo, number, "merge",
                         f"Workflow runs were still running {self.config.merge_watch_minutes} minutes after this "
                         f"merge, a human needs to check them:\n\n{listing}")
            outcome = "The merge's workflow runs on the default branch weren't watched to the end, see the pull request."
        else:
            outcome = "Every workflow run the merge started on the default branch passed."
        self.report_merge(gh, m, outcome)
        if self.config.rollout_check == "agent":
            self.verify_rollout(gh, m)
        m["phase"] = "done"

    # --- the server's own rollout after a self-merge, issues #165 and #253

    def touched_self_paths(self, gh: GitHub, m: Dict) -> List[str]:
        """The pull request's files under the repository's selfPaths, the server's own release. Raises GitHubError."""
        repository = self.config.repository(m["repo"])
        if not repository or not repository.self_paths:
            return []
        files = [f.get("filename", "") for f in gh.paginate(f"/repos/{m['repo']}/pulls/{m['number']}/files")]
        return sorted({f for f in files for p in repository.self_paths
                       if f == p.rstrip("/") or f.startswith(p.rstrip("/") + "/")})

    def read_version(self, gh: GitHub, repo: str, ref: str) -> str:
        """The repository's selfVersionFile at ref, "" when it hasn't got one. Raises GitHubError otherwise."""
        repository = self.config.repository(repo)
        path = repository.self_version_file if repository else ""
        if not path or not ref:
            return ""
        try:
            content = gh.get(f"/repos/{repo}/contents/{urllib.parse.quote(path)}", {"ref": ref})
        except GitHubError as e:
            if e.status == 404:
                return ""
            raise
        try:
            return base64.b64decode((content or {}).get("content") or "").decode().strip()
        except (ValueError, UnicodeDecodeError):
            return ""

    def expect_rollout(self, gh: GitHub, m: Dict) -> None:
        """Before merging a pull request that touches the server's own release, records in the state file what the new
        server should find, issue #253: the files, the version the approved commit sets, and by when. The merge may
        replace this server, the new one reads it from the state file and checks itself, see check_rollout. Nothing
        with rollout_check agent, or in a dry run."""
        m.pop("rollout", None)
        if self.config.rollout_check != "self" or self.config.dry_run:
            return
        try:
            touched = self.touched_self_paths(gh, m)
            if not touched:
                return
            version = self.read_version(gh, m["repo"], m["sha"])
        except GitHubError as e:
            # Still checked, by an agent, as it was before issue #253
            log.warning("couldn't work out %s#%s's rollout, an agent will check it: %s", m["repo"], m["number"], e)
            m["rollout"] = {"status": "agent"}
            self.state.save()
            return
        now = self.clock()
        m["rollout"] = {"status": "pending", "files": touched, "version": version, "since": now,
                        "deadline": now + self.config.rollout_timeout_minutes * 60}
        log.info("%s#%s changes the server's own release, expecting version %s to roll out", m["repo"], m["number"],
                 version or "(none, no version file)")
        self.state.save()

    def merged_rollout(self, gh: GitHub, m: Dict) -> None:
        """After the merge, the expected version from the merge commit, as the squash merge may differ from the
        approved commit, and the merge commit. When the rollout couldn't be worked out, an agent checks it."""
        r = m.get("rollout")
        if not r:
            return
        if r.get("status") == "agent":
            self.verify_rollout(gh, m)
            r["status"] = "raised"
            return
        r["merge_sha"] = m.get("merge_sha", "")
        # A merge made before a restart: its rollout counts from when it merged, not from this server's retry
        if m.get("merged_at") and m["merged_at"] < r.get("since", m["merged_at"]):
            r.update(since=m["merged_at"], deadline=m["merged_at"] + self.config.rollout_timeout_minutes * 60)
        try:
            version = self.read_version(gh, m["repo"], r["merge_sha"])
            if version:
                r["version"] = version
        except GitHubError as e:
            log.warning("couldn't read %s's version at %s, expecting %s: %s", m["repo"], r["merge_sha"],
                        r.get("version"), e)
        self.state.save()

    def check_rollouts(self, managed: Dict[str, bool]) -> None:
        """Checks each self-merge's rollout that is still pending, in the repositories this server manages."""
        for key, m in list(self.state.merges.items()):
            r = m.get("rollout") or {}
            # Recorded before the merge, checked only once it merged
            if r.get("status") != "pending" or not m.get("merged_at"):
                continue
            try:
                gh = self.client(m["repo"])
                # A finished merge's repository isn't looked at by advance_merges
                if m["repo"].lower() not in managed:
                    managed[m["repo"].lower()] = self.manages(gh, m["repo"])
                if not managed[m["repo"].lower()]:
                    continue
                self.check_rollout(gh, m, managed)
            except Exception:  # noqa: BLE001
                log.exception("checking the rollout of %s failed", key, extra={"event": "poll_exception"})
            self.state.save()

    def helm_release_check(self, m: Dict) -> tuple:
        """(passed, what it found) for the server's own HelmRelease: Ready at its latest generation, and released
        since the merge, or this server started since it. Passed, not checked, with no Kubernetes API or
        rolloutHelmRelease."""
        name = self.config.rollout_helm_release
        if not name or self.kube is None or not self.namespace:
            return True, "not checked, no Kubernetes API or rolloutHelmRelease"
        where = f"HelmRelease {self.namespace}/{name}"
        try:
            hr = self.kube.get(f"{HELM_RELEASES}/namespaces/{self.namespace}/helmreleases/{name}") or {}
        except KubeError as e:
            return False, f"{where} couldn't be read: {e}"
        generation = (hr.get("metadata") or {}).get("generation")
        status = hr.get("status") or {}
        ready = next((c for c in status.get("conditions") or [] if c.get("type") == "Ready"), None)
        if not ready:
            return False, f"{where} has no Ready condition yet"
        message = (ready.get("message") or "").strip()
        if ready.get("status") != "True":
            return False, f"{where} isn't Ready, {ready.get('reason', '')}: {message}"
        if generation is not None and ready.get("observedGeneration") not in (None, generation):
            return False, f"{where} hasn't reconciled its latest generation, {generation}, yet"
        history = status.get("history") or []
        deployed = parse_time((history[0] or {}).get("lastDeployed")) if history else 0.0
        # merged_at is saved after the merge, the rollout's since just before it, issue #253
        merged = m.get("merged_at") or (m.get("rollout") or {}).get("since") or 0.0
        if history and deployed < merged and self.started <= merged:
            return False, (f"{where} was last released at {history[0].get('lastDeployed')}, before the merge, and "
                           f"this server started before it, so the merge hasn't been applied yet")
        return True, f"{where} is Ready: {message}"

    def waiting_to_resume(self, managed: Dict[str, bool]) -> List[str]:
        """The merges in progress the state file had when this server started that it hasn't advanced since, of the
        repositories it manages and merges for, as the others aren't its to resume."""
        waiting = []
        for key in sorted(self._to_resume):
            m = self.state.merges.get(key)
            repository = self.config.repository(m["repo"]) if m else None
            if (m and key not in self._resumed and repository and repository.merge
                    and managed.get(m["repo"].lower(), False)):
                waiting.append(key)
        return waiting

    def check_rollout(self, gh: GitHub, m: Dict, managed: Optional[Dict[str, bool]] = None) -> None:
        """The self check of a self-merge's rollout, issue #253, each merge poll until it passes or fails: this
        server's version is the one recorded before the merge, or later, its HelmRelease is Ready, and it has resumed
        the merges the state file had when it started. Passed, a notice on the pull request, with no agent run.
        Failed, an issue for the agent, with what failed: when the version runs but the rest hasn't passed within
        ROLLOUT_SETTLE_SECONDS, or the version hasn't rolled out by the deadline, rollout_timeout_minutes after the
        merge. A server restarting mid-check carries on from the state file."""
        r = m["rollout"]
        now = self.clock()
        expected = r.get("version") or ""
        checks = []
        if expected:
            ok = bool(self.version) and at_least(self.version, expected)
            checks.append((ok, f"it runs {self.version or 'an unknown version'}, the merge releases {expected}"))
        version_ok = all(ok for ok, _ in checks)
        checks.append(self.helm_release_check(m))
        waiting = self.waiting_to_resume(managed if managed is not None else {m["repo"].lower(): True})
        resumed = len(self._to_resume) - len(waiting)
        checks.append((not waiting, f"it resumed {resumed} of the {len(self._to_resume)} merges in progress the "
                                    f"state file had when it started" + (f", not yet {', '.join(waiting)}"
                                                                          if waiting else "")))
        if all(ok for ok, _ in checks):
            self.report_rollout(gh, m, expected, resumed, [what for _, what in checks])
            r.update(status="ok", checked=now)
            self.record("rollout-ok", ref=f"{m['repo']}#{m['number']}", what=expected)
            return
        if version_ok:
            r.setdefault("seen", now)
            if now - r["seen"] < ROLLOUT_SETTLE_SECONDS and now < r["deadline"]:
                return
        elif now < r["deadline"]:
            return
        failed = [what for ok, what in checks if not ok]
        passed = [what for ok, what in checks if ok]
        log.warning("%s#%s's rollout check failed: %s", m["repo"], m["number"], "; ".join(failed),
                    extra={"event": "rollout_check_failed"})
        self.raise_rollout_issue(gh, m, r.get("files") or [], failed, passed)
        r.update(status="failed", checked=now)
        self.record("rollout-failed", ref=f"{m['repo']}#{m['number']}", what=expected)

    def report_rollout(self, gh: GitHub, m: Dict, version: str, resumed: int, found: List[str]) -> None:
        """The notice on the merged pull request that the self check passed, once, by its marker, so a restart
        between posting it and saving the state doesn't post it again."""
        repo, number = m["repo"], m["number"]
        kind = f"merge rollout-ok {(m.get('merge_sha') or m['sha'])[:12]}"
        comments = gh.paginate(f"/repos/{repo}/issues/{number}/comments")
        if any(c["user"]["login"] == self.config.orchestrator_bot
               and (c.get("body") or "").startswith(f"{MARKER}: {kind} -->") for c in comments):
            return
        what = f"rolled out {version}" if version else "rolled out"
        listing = "\n".join(f"- {f}" for f in found)
        self.comment(gh, repo, number, kind,
                     f"The orchestration server {what}, {resumed} merge{'' if resumed == 1 else 's'} resumed. This "
                     f"changed its own release, and the new server checked itself:\n\n{listing}\n\nNo agent run "
                     f"was needed.", f"post the rollout notice on {repo}#{number}: {what}, {resumed} merges resumed")

    def verify_rollout(self, gh: GitHub, m: Dict) -> None:
        """With rollout_check agent, when the merged pull request touched the orchestrator's own release, the
        repository's selfPaths, raises an issue for the agent to check the new orchestrator rolled out and works,
        issue #165."""
        try:
            touched = self.touched_self_paths(gh, m)
        except GitHubError as e:
            log.warning("couldn't read %s#%s's files for the rollout check: %s", m["repo"], m["number"], e)
            return
        if touched:
            self.raise_rollout_issue(gh, m, touched)

    def raise_rollout_issue(self, gh: GitHub, m: Dict, touched: List[str], failed: Optional[List[str]] = None,
                            passed: Optional[List[str]] = None) -> None:
        """An issue for the agent to check the server's rollout, once per merge: every time with rollout_check agent,
        or, failed given, when the self check failed, with what it found."""
        repo, number = m["repo"], m["number"]
        if m.get("rollout_issue"):
            return
        try:
            marker = f"<!-- claude-rollout-check: {repo}#{number} -->"
            title = f"Verify the Claude orchestrator's rollout after merging #{number}"
            # Raised already, by a server that restarted before saving the state. The issues updated since the merge,
            # not the search API, which indexes new issues with a delay, nor by label, which is added after
            since = (m.get("rollout") or {}).get("since") or m.get("merged_at") or m.get("started") or 0
            recent = gh.get(f"/repos/{repo}/issues", {"state": "all", "since": iso(since), "sort": "created",
                                                      "direction": "desc", "per_page": 100}) or []
            for found in recent:
                if (not found.get("pull_request") and found.get("title") == title
                        and marker in (found.get("body") or "")):
                    m["rollout_issue"] = found["html_url"]
                    return
            listing = "\n".join(f"- `{f}`" for f in touched[:20])
            if len(touched) > 20:
                listing += f"\n- and {len(touched) - 20} more"
            body = (f"#{number}, merged as {m.get('merge_sha') or 'its merge commit'}, changed the Claude "
                    f"orchestration server's own release:\n\n{listing or '- its selfPaths'}\n\n")
            if failed is not None:
                body += ("The server checked its own rollout, and it failed:\n\n" +
                         "\n".join(f"- {f}" for f in failed) + "\n\n")
                if passed:
                    body += "These passed:\n\n" + "\n".join(f"- {p}" for p in passed) + "\n\n"
                body += ("Find out why, read only, and check the new server rolled out and works:\n\n")
            else:
                body += ("The server that merged it may since have been replaced, so check the new one rolled out "
                         "and works, read only:\n\n")
            body += (f"- its HelmRelease is `Ready`, `flux get hr -A | grep claude-orchestrator`, once Flux has "
                     f"applied the merge\n"
                     f"- its pod runs the image tag the change set, and has restarted since the merge, `kubectl get "
                     f"pods -A -l app.kubernetes.io/name=claude-orchestrator -o wide` and the pod's image\n"
                     f"- its log has the startup lines, `watching ...` and, with the recovery actions on, `recovery "
                     f"actions on ...`, and no tracebacks since\n"
                     f"- the merges in progress recorded in `/data` before the restart carry on: the pull requests "
                     f"approved before it are merged or still being watched, see their orchestrator comments\n\n"
                     f"Comment with what you found. When something is wrong, fix it with a pull request, or a "
                     f"recovery action, or raise an issue on the repository it belongs to, following your policy.\n\n"
                     f"---\nRaised by the Claude orchestration server.\n{marker}\n")
            issue = self._act(f"raise an issue on {repo}: {title}", gh.send, "POST", f"/repos/{repo}/issues",
                              {"title": title, "body": self.safe(body)})
            if not issue:
                return
            m["rollout_issue"] = issue["html_url"]
            self.state.save()
            # After it is opened, so the agent starts once, on the issue being opened
            gh.send("POST", f"/repos/{repo}/issues/{issue['number']}/labels", {"labels": [self.config.label]})
            why = ("its check of the new server failed, " if failed is not None else "")
            self.comment(gh, repo, number, "merge rollout",
                         f"This changed the orchestration server's own release, {why}{issue['html_url']} asks the "
                         f"Claude agent to check the new server rolled out and works.")
        except GitHubError as e:
            log.warning("couldn't raise the rollout check for %s#%s: %s", repo, number, e)

    def raise_failure(self, gh: GitHub, m: Dict, title: str, listing: str) -> str:
        repo, sha = m["repo"], m["merge_sha"]
        marker = f"<!-- claude-merge-watch: {sha} -->"
        found = gh.get("/search/issues", {"q": f"repo:{repo} is:issue is:open {sha} in:body"}).get("items", [])
        if found:
            return found[0]["html_url"]
        # The orchestrator's App opening it starts the agent, see authorise, so it doesn't mention the trigger phrase
        body = (f"Workflow runs failed on the default branch after the merge of "
                f"#{m['number']}, commit {sha}:\n\n{listing}\n\nRead the failed jobs' logs with `gh run view <run id> "
                f"--log-failed`, and the change with `gh pr diff {m['number']}`. If the failure is in the change, or "
                f"something it needs, fix it with a pull request, adding the CI check that would have caught it on the "
                f"pull request. If it is transient, e.g. a lost runner or a network or registry timeout, rerun the "
                f"failed jobs with `gh run rerun <run id> --failed`, at most twice, watch them, and say what happened "
                f"in a comment. For a fix needed in the cluster or another repository, follow your policy.\n\n"
                f"---\nRaised by the Claude orchestration server.\n{marker}\n")
        body = self.safe(body)
        issue = self._act(f"raise an issue on {repo}: {title}", gh.send, "POST", f"/repos/{repo}/issues",
                          {"title": title, "body": body})
        if not issue:
            return "(dry run, no issue)"
        try:
            # After it is opened, so the agent starts once, on the issue being opened
            gh.send("POST", f"/repos/{repo}/issues/{issue['number']}/labels", {"labels": [self.config.label]})
        except GitHubError as e:
            log.warning("couldn't label %s: %s", issue["html_url"], e)
        return issue["html_url"]

    def report_merge(self, gh: GitHub, m: Dict, outcome: str) -> None:
        """Tells the issue each closed issue was raised from, which starts its agent, so it carries on with what
        waited for this change."""
        repo = m["repo"]
        url = f"{self.config.github_server}/{repo}/pull/{m['number']}"
        for issue in m["issues"]:
            try:
                body = gh.get(f"/repos/{repo}/issues/{issue}").get("body") or ""
                found = ORIGIN.findall(body)
                origin = found[-1] if found else (RAISED_FROM.findall(body) or [None])[0]
                if not origin or (origin[0].lower() == repo.lower() and int(origin[1]) == issue):
                    continue
                target_repo, target = origin[0], int(origin[1])
                target_gh = gh if target_repo.lower() == repo.lower() else self.client(target_repo)
                self.comment(target_gh, target_repo, target, f"report {repo}#{issue}",
                             f"a report from {repo}#{issue}, which the Claude agent raised from this issue: pull request "
                             f"{url}, which closes #{issue}, has been approved and merged. {outcome}\n\nCarry on with "
                             f"the work that waited on it, or tell the humans on this issue what it means for it.")
            except Exception as e:  # noqa: BLE001 - e.g. the App isn't installed on the origin's repository
                log.warning("couldn't report %s#%s's merge upstream: %s", repo, issue, e)

    # --- the session store's clean-up

    def clean_sessions(self, store) -> None:
        cutoff = self.clock() - self.config.session_retention_days * 86400
        for owner, name, number, saved in list(store.sessions()):
            repo = self.config.repository(f"{owner}/{name}")
            if not repo:
                continue
            try:
                issue = self.client(repo.repo).get(f"/repos/{repo.repo}/issues/{number}")
            except GitHubError as e:
                if e.status not in (404, 410):
                    log.warning("couldn't read %s#%s: %s", repo.repo, number, e)
                    continue
                issue = {"state": "closed", "closed_at": iso(saved)}
            if issue.get("state") == "closed" and parse_time(issue.get("closed_at")) < cutoff:
                log.info("removing the session for %s#%s, closed at %s", repo.repo, number, issue.get("closed_at"))
                store.delete(owner, name, number)

