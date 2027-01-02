"""Starting the agent on another issue, issue #267: an agent asks the server to start the agent on an issue of the same
repository that waits on what it was following, e.g. an issue waiting for another's pull request to merge.

  POST /v1/start/<owner>/<repo>/<number>   {"issue": 71, "reason": "#69's pull request has merged, #71 can start"}

<number> is the issue or pull request the asking agent is working on, issue the one to start. The agents' App's
comments and labels don't start the agent, except its reports, so without this a human had to mention the agent on
the waiting issue. The request is authorised as the recovery actions are, a runner's projected token for the session
store's audience, a TokenReview and the one repository its namespace maps to, and MCP's start_issue calls the same
code. The server then:

- checks the issue is in the same repository, is an issue, not a pull request, is open and has the agent's label, and
  that the repository's RUNNER_PREFIX is this server's
- refuses while the issue's activity is queued, or has a run starting or going, at most one queued activity an issue
- rate-limits, in memory: MAX_PER_HOUR starts an hour a repository, and one an issue in PER_ISSUE_MINUTES, so two
  agents can't keep starting each other
- posts a notice on the issue, its marker START_NOTICE, saying which issue asked and why, with the trigger phrase broken
  up, so the notice itself never starts the agent
- queues a start event on the issue's activity, its ID start:<the notice's ID>, which the scheduler dispatches as any
  other: the workflow's dispatched-event reads the notice back from GitHub, checks it is the server's and on the issue,
  and authorise only takes a start event from the server's App

Nothing here is dispatched directly: the scheduler's priorities, holds and room in the cluster still decide when it
runs. A notify job can't send a start event, the events API only takes GitHub's own events.
"""

import json
import logging
import re
import threading
import time
from collections import deque
from typing import Callable, Deque, Dict, Optional, Tuple

from .config import Config, Repository
from .github import GitHub, GitHubError
from .orchestrator import MARKER, iso

log = logging.getLogger(__name__)

START_NOTICE = f"{MARKER}: start -->"
FIELDS = {"issue", "reason"}
MAX_REASON = 1000
MAX_PER_HOUR = 6
PER_ISSUE_MINUTES = 30
RETRY_AFTER = re.compile(r"try again after ([0-9TZ:-]+)")


class Refused(Exception):
    def __init__(self, status: int, message: str):
        self.status = status
        super().__init__(message)


class Starter:
    """Starts the agent on an issue for another agent: events is the events API's Events, with the activities and the
    scheduler, client a GitHub client for a repository."""

    def __init__(self, config: Config, events, client: Callable[[str], GitHub], clock: Callable[[], float] = time.time):
        self.config = config
        self.events = events
        self.client = client
        self.clock = clock
        self._times: Dict[str, Deque[float]] = {}
        self._lock = threading.Lock()
        # The daily review's event log, issue #250, review.EventLog, or None
        self.recorder = None

    def handle(self, repository: Repository, number: str, raw: bytes) -> Tuple[int, dict]:
        """Answers an authorised request from the agent working on repository's number, and logs it."""
        request: Dict = {}
        try:
            request = self.parse(raw)
            status, answer = 202, self.start(repository, int(number), request["issue"], request["reason"])
        except Refused as e:
            status, answer = e.status, {"message": str(e)}
            when = RETRY_AFTER.search(str(e)) if e.status == 429 else None
            if when:
                answer["retryAfter"] = when.group(1)
        log.info("start %s#%s for #%s: %d %s", repository.repo, request.get("issue", "?"), number, status,
                 answer["message"])
        if self.recorder is not None:
            # For the daily review: the call, never the reason
            self.recorder.record("start-issue", issue=f"{repository.repo}#{request.get('issue', '?')}",
                                 status=status, ref=f"{repository.repo}#{number}")
        return status, answer

    @staticmethod
    def parse(raw: bytes) -> Dict:
        try:
            request = json.loads(raw or b"")
        except ValueError:
            raise Refused(400, "the body must be a JSON object")
        if not isinstance(request, dict):
            raise Refused(400, "the body must be a JSON object")
        unknown = sorted(set(request) - FIELDS)
        if unknown:
            raise Refused(400, f"unknown fields {unknown}, only issue and reason")
        issue = request.get("issue")
        if isinstance(issue, bool) or not isinstance(issue, int) or not 0 < issue < 10 ** 10:
            raise Refused(400, "issue is required, the number of the issue to start the agent on")
        reason = request.get("reason")
        reason = " ".join(reason.split()) if isinstance(reason, str) else ""
        if not reason:
            raise Refused(400, "reason is required: say why the issue can start now, the notice on it quotes it")
        if len(reason) > MAX_REASON:
            raise Refused(400, f"reason is longer than {MAX_REASON} characters")
        return {"issue": issue, "reason": reason}

    # --- the checks

    def start(self, repository: Repository, number: int, issue: int, reason: str) -> dict:
        repo = repository.repo
        if issue == number:
            raise Refused(400, f"#{issue} is the issue you are working on, start_issue starts the agent on another")
        scheduler = self.events.scheduler
        if scheduler is None or not scheduler.dispatching():
            raise Refused(503, "this server isn't starting agent runs, the scheduler is off, a dry run or has no "
                               "GitHub App, so ask a human to mention the agent on the issue")
        prefix = self.events.managed.prefix(repo)
        if prefix is None:
            raise Refused(503, f"couldn't read {repo}'s RUNNER_PREFIX, try again")
        if prefix != self.config.runner_prefix:
            raise Refused(403, f"{repo}'s RUNNER_PREFIX is {prefix}, the {prefix} cluster's server starts its agents, "
                               f"not this, the {self.config.runner_prefix} cluster's")
        gh = self.client(repo)
        self.read(gh, repo, number, "the issue or pull request you are working on")
        target = self.read(gh, repo, issue, "the issue to start")
        if target.get("pull_request") is not None:
            raise Refused(400, f"{repo}#{issue} is a pull request, start_issue only starts issues: comment on the "
                               "pull request, the agent answers comments on its own pull requests")
        if target.get("state") != "open":
            raise Refused(403, f"{repo}#{issue} isn't open")
        labels = {(lb.get("name") if isinstance(lb, dict) else lb) for lb in target.get("labels") or []}
        if self.config.label not in labels:
            raise Refused(403, f"{repo}#{issue} doesn't have the {self.config.label} label, so it isn't the agent's "
                               "to work on")
        activity = self.events.activities.get(repo, issue)
        if activity and activity.get("state") != "idle":
            raise Refused(409, f"{repo}#{issue}'s activity {activity['key']} is {activity['state']} already, the "
                               "agent starts on it, or is working on it, without this; comment on it, without the "
                               "trigger phrase, for the run to read with new-comments")
        why, taken = self.take(repo, issue)
        if why:
            raise Refused(429, why)
        try:
            comment = self.notice(gh, repo, number, issue, reason)
            event = {"id": f"start:{comment['id']}", "event": "start", "action": "",
                     "sender": self.config.orchestrator_bot, "objectId": int(comment["id"]),
                     "url": comment.get("html_url") or "", "time": comment.get("created_at") or iso(self.clock()),
                     "runId": "", "runAttempt": 1}
            try:
                key, _ = self.events.activities.add(repo, issue, event)
            except OSError as e:
                log.error("couldn't store the start event for %s#%s: %s", repo, issue, e)
                raise Refused(503, "couldn't store the start event, try again")
        except Refused:
            # Nothing was started, so the retry the message asks for isn't rate limited by this attempt
            self.release(repo, issue, taken)
            raise
        scheduler.notify()
        return {"message": f"queued {repo}#{issue} for the agent, the scheduler starts it when there is room",
                "activity": key, "notice": comment.get("html_url") or ""}

    @staticmethod
    def read(gh: GitHub, repo: str, number: int, what: str) -> dict:
        try:
            return gh.get(f"/repos/{repo}/issues/{number}") or {}
        except GitHubError as e:
            if e.status in (404, 410):
                raise Refused(404, f"{repo}#{number}, {what}, isn't an issue or pull request in {repo}")
            raise Refused(502, f"couldn't read {repo}#{number}: {e}")

    def take(self, repo: str, issue: int) -> Tuple[Optional[str], float]:
        """Counts a start, or returns why it can't, with the time it counted it at, for release()."""
        now = self.clock()
        with self._lock:
            by_repo = self._recent(f"repo:{repo.lower()}", now, 3600)
            by_issue = self._recent(f"issue:{repo.lower()}#{issue}", now, PER_ISSUE_MINUTES * 60)
            if len(by_repo) >= MAX_PER_HOUR:
                return (f"{repo} has had {MAX_PER_HOUR} issues started in the last hour, the most allowed, try again "
                        f"after {iso(by_repo[0] + 3600)}"), now
            if by_issue:
                return (f"{repo}#{issue} was started less than {PER_ISSUE_MINUTES} minutes ago, try again after "
                        f"{iso(by_issue[0] + PER_ISSUE_MINUTES * 60)}. If its run didn't do what it waited for, say "
                        "so on the issue"), now
            by_repo.append(now)
            by_issue.append(now)
            return None, now

    def release(self, repo: str, issue: int, at: float) -> None:
        """Uncounts a start take() counted at that time, when it started nothing."""
        with self._lock:
            for key in (f"repo:{repo.lower()}", f"issue:{repo.lower()}#{issue}"):
                times = self._times.get(key)
                if times is not None and at in times:
                    times.remove(at)

    def _recent(self, key: str, now: float, window: float) -> Deque[float]:
        times = self._times.setdefault(key, deque())
        while times and times[0] <= now - window:
            times.popleft()
        return times

    # --- the notice

    def notice(self, gh: GitHub, repo: str, number: int, issue: int, reason: str) -> dict:
        """Posts the notice the start event refers to, and returns the comment."""
        quoted = " ".join(reason.split()).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
        text = (f"The Claude agent working on #{number} asked the orchestration server to start the agent on this "
                f"issue, as what it waited for has happened.\n\n"
                f"- **Reason:** {quoted}\n"
                f"- **Result:** queued, the agent starts on it when it is next and there is room\n")
        phrase = self.config.trigger_phrase
        body = f"{START_NOTICE}\n" + text.replace(phrase, phrase[0] + "​" + phrase[1:])
        try:
            comment = gh.send("POST", f"/repos/{repo}/issues/{issue}/comments", {"body": body}) or {}
        except GitHubError as e:
            raise Refused(502, f"couldn't post the notice on {repo}#{issue}, so didn't start it: {e}")
        if not comment.get("id"):
            raise Refused(502, f"GitHub didn't return the notice it posted on {repo}#{issue}, so didn't start it")
        return comment
