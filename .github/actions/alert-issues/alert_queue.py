#!/usr/bin/env python3
"""Runs the Claude agent on alert issues a few at a time per repository, by default one, queueing the rest, issue #173.

Each alert issue the alert workflow opens starts an agent run, and each run's runner pod requests well over a gigabyte
of memory. A burst of alerts filled the kind cluster's node, so CI and CD runners waited Pending, and alerts about those
Pending pods started more agent runs. A workflow concurrency group can't queue them: GitHub keeps one pending run per
group and cancels the others, so a burst would lose all but the last alert. So the queue is kept in the issues' labels,
which nothing cancels:

- RUNNING_LABEL, alert-running: the issue holds a slot, its agent run is going.
- QUEUED_LABEL, alert-queued: the issue waits for a slot, oldest issue first.
- START_LABEL, alert-start: the issue has been given a slot, and its agent run is starting. Added with the agent's
  App's token, so it starts the agent's workflow, whose authorise job lets the App's alert-start label through.

take, which claude-agent.yaml's alert-slot job runs on the general runners before the agent job takes a Claude runner,
gives the issue a slot when one is free and the issue is the oldest waiting, and prints run=true, else queues it and
prints run=false, so the agent job doesn't run. An issue with START_LABEL already has its slot. Two alert issues opened
at once can both take the last slot: each checks again after SETTLE_SECONDS, and all but the oldest holders give theirs
back and wait.

release, which the alert-release job runs when the agent job has finished, however it finished, frees the issue's slot,
then runs next.

next starts the oldest queued issues while slots are free, by adding START_LABEL. It first frees the slots of issues
with no agent run going for STALE_MINUTES since they took them, e.g. a run whose release job never ran, so the queue
can't stall. The alert workflow's schedule runs it too, every 15 minutes, as a sweeper. A queued issue that has been
closed, its alert resolved, or that the agent has already answered, e.g. a human mentioned it, leaves the queue without
a run, with a comment on a closed one saying a human can still mention the agent.

Only the standard library is used, so it runs on any runner with Python 3.

Usage:
  alert_queue.py take <issue>     prints run=true or run=false, for $GITHUB_OUTPUT
  alert_queue.py release <issue>
  alert_queue.py next

Environment:
  GITHUB_API_URL     default https://api.github.com
  GH_TOKEN           the agent's App's token, which can write issues and read actions on TARGET_REPO. Its labels start
                     the agent's workflow, GITHUB_TOKEN's wouldn't
  TARGET_REPO        owner/repo, default GITHUB_REPOSITORY
  GITHUB_RUN_ID      this run, which isn't counted as an issue's run going
  ALERT_CONCURRENCY  how many alert issues' agent runs may go at once, default 1, 0 for no limit
  QUEUED_LABEL       default alert-queued
  RUNNING_LABEL      default alert-running
  START_LABEL        default alert-start
  AGENT_BOT          the agent's login, whose status comments say it has answered, default pc-dae-claude-agent[bot]
  STALE_MINUTES      default 15
  SETTLE_SECONDS     default 10
"""

import datetime
import os
import re
import sys
import time
import urllib.parse

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from alert_issues import target_repo  # noqa: E402

VERSION = "1.0"

QUEUE_MARKER = "<!-- alert-queue -->"
STATUS_MARKER = "<!-- claude-agent-status"
RUN_MARGIN_HOURS = 3


def parse_time(value):
    if not value:
        return 0.0
    return datetime.datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc).timestamp()


def iso(ts):
    return datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def names(issue):
    return {(lb.get("name") if isinstance(lb, dict) else lb) for lb in issue.get("labels") or []}


class Queue:
    def __init__(self, gh, limit=1, queued="alert-queued", running="alert-running", start="alert-start",
                 agent_bot="pc-dae-claude-agent[bot]", run_id=None, stale_minutes=15, settle_seconds=10,
                 clock=time.time, sleep=time.sleep):
        self.gh = gh
        self.limit = limit
        self.queued = queued
        self.running = running
        self.start = start
        self.agent_bot = agent_bot
        self.run_id = int(run_id) if run_id else None
        self.stale_minutes = stale_minutes
        self.settle_seconds = settle_seconds
        self.clock = clock
        self.sleep = sleep

    # --- the issues' labels

    def labelled(self, label, state):
        q = urllib.parse.urlencode({"state": state, "labels": label, "per_page": 100})
        return [i for i in self.gh.paged(f"/issues?{q}") if "pull_request" not in i]

    def issue(self, number):
        found, _ = self.gh.request("GET", f"/issues/{number}")
        return found

    def add(self, number, *labels):
        self.gh.request("POST", f"/issues/{number}/labels", {"labels": list(labels)})

    def remove(self, number, *labels):
        for label in labels:
            self.gh.request("DELETE", f"/issues/{number}/labels/{urllib.parse.quote(label, safe='')}", ok404=True)

    def ensure_labels(self):
        self.gh.ensure_label(self.queued, "C5DEF5", "An alert issue waiting for the Claude agent, see alert_queue.py")
        self.gh.ensure_label(self.running, "0E8A16", "An alert issue the Claude agent is working on, see alert_queue.py")
        self.gh.ensure_label(self.start, "5319E7", "Starts the Claude agent on a queued alert issue, see alert_queue.py")

    def holders(self):
        """The issues holding a slot, open or closed, by number: those running and those starting."""
        found = {}
        for label in (self.running, self.start):
            for i in self.labelled(label, "all"):
                found[i["number"]] = i
        return found

    def waiting(self, state="open"):
        return sorted(self.labelled(self.queued, state), key=lambda i: i["number"])

    # --- whether an issue's agent run is going

    def slot_taken_at(self, number):
        """When the issue last got RUNNING_LABEL or START_LABEL, 0 when no such event is found."""
        at = 0.0
        for e in self.gh.paged(f"/issues/{number}/events?per_page=100"):
            if e.get("event") == "labeled" and (e.get("label") or {}).get("name") in (self.running, self.start):
                at = max(at, parse_time(e.get("created_at")))
        return at

    def run_going(self, issue, since):
        """Whether one of the repository's issues event workflow runs, other than this one, is going for the issue: the
        agent's runs on an issue are titled with the issue's title. Runs created up to RUN_MARGIN_HOURS before the issue
        took its slot, as a run takes it once its alert-slot job gets a runner."""
        q = urllib.parse.urlencode({"event": "issues", "created": f">={iso(since - RUN_MARGIN_HOURS * 3600)}",
                                    "per_page": 100})
        items, _ = self.gh.request("GET", f"/actions/runs?{q}")
        for r in (items or {}).get("workflow_runs", []):
            if (r.get("id") != self.run_id and r.get("status") != "completed"
                    and r.get("display_title") == issue.get("title")):
                return True
        return False

    def stale(self, issue):
        since = self.slot_taken_at(issue["number"])
        if self.clock() - since < self.stale_minutes * 60:
            return False
        return not self.run_going(issue, since)

    def answered(self, number):
        """Whether the agent has finished a run on the issue, its status comment has a handled-through time."""
        for c in self.gh.paged(f"/issues/{number}/comments?per_page=100"):
            body = c.get("body") or ""
            if ((c.get("user") or {}).get("login") == self.agent_bot and body.startswith(STATUS_MARKER)
                    and "handled-through=" in body.split("\n", 1)[0]):
                return True
        return False

    def comment(self, number, text):
        self.gh.request("POST", f"/issues/{number}/comments", {"body": f"{QUEUE_MARKER}\n{text}"})

    # --- the commands

    def take(self, number):
        """Whether the issue's agent run may go now. Queues it when not."""
        if self.limit <= 0:
            return True
        self.ensure_labels()
        mine = self.issue(number)
        have = names(mine)
        if self.running in have:
            print(f"#{number} already holds a slot")
            self.remove(number, self.start, self.queued)
            return True
        if self.start in have:
            # next gave it the slot, START_LABEL held it until now
            self.add(number, self.running)
            self.remove(number, self.start, self.queued)
            print(f"#{number} was given a slot from the queue")
            return True
        self.add(number, self.queued)
        held = self.live_holders(exclude=number)
        free = self.limit - len(held)
        waiting = [i["number"] for i in self.waiting()]
        if number not in waiting:
            waiting = sorted(waiting + [number])
        if free > 0 and number in waiting[:free]:
            self.add(number, self.running)
            self.remove(number, self.queued)
            # Another issue opened at the same moment may have taken the same slot: the oldest holders keep theirs
            self.sleep(self.settle_seconds)
            holders = sorted(set(self.live_holders()) | {number})
            if number in holders[:self.limit]:
                print(f"#{number} took a slot, {len(holders)} of {self.limit} held")
                return True
            print(f"#{number} gave its slot back to an older issue that took it at the same time")
            self.add(number, self.queued)
            self.remove(number, self.running)
            held = {n: None for n in holders if n != number}
        elif free > 0:
            # Older issues are waiting for the free slots, e.g. one whose run's slot was stale: start them
            self.next()
        listing = ", ".join(f"#{n}" for n in sorted(held)) or "another alert issue"
        ahead = [n for n in waiting if n < number]
        self.comment(number, f"Queued for the Claude agent: it works on {self.limit} alert issue"
                             f"{'' if self.limit == 1 else 's'} at a time, so each one's fix, its CI and CD runs, gets "
                             f"the cluster's memory first, and it is working on {listing}. "
                             f"{len(ahead)} older alert issue{'' if len(ahead) == 1 else 's'} {'is' if len(ahead) == 1 else 'are'} "
                             f"queued ahead of this one. The agent starts on it, with the {self.start} label, when its "
                             f"turn comes. Mention the agent in a comment to start it now.")
        print(f"#{number} queued, {len(held)} of {self.limit} slots held, {len(ahead)} ahead")
        return False

    def live_holders(self, exclude=None):
        """The issues holding a slot, freeing the slots of those whose run has gone, by number."""
        live = {}
        for n, issue in self.holders().items():
            if n == exclude:
                continue
            if self.stale(issue):
                print(f"::notice::#{n} held an alert slot with no agent run going for {self.stale_minutes} minutes, "
                      f"freeing it")
                self.remove(n, self.running, self.start)
                continue
            live[n] = issue
        return live

    def release(self, number):
        if self.limit <= 0:
            return []
        self.remove(number, self.running, self.start)
        print(f"#{number} freed its slot")
        return self.next()

    def next(self):
        """Starts the oldest queued issues while slots are free, returns their numbers."""
        if self.limit <= 0:
            return []
        for issue in self.waiting("closed"):
            n = issue["number"]
            self.remove(n, self.queued)
            self.comment(n, "Taken out of the Claude agent's alert queue: the issue closed, its alert resolved, before "
                            "the agent's turn came. Mention the agent in a comment if it should still look at it.")
            print(f"#{n} closed while queued, taken out of the queue")
        free = self.limit - len(self.live_holders())
        started = []
        for issue in self.waiting():
            if free <= 0:
                break
            n = issue["number"]
            if self.answered(n):
                self.remove(n, self.queued)
                print(f"#{n} has been answered already, taken out of the queue")
                continue
            self.add(n, self.start)
            started.append(n)
            free -= 1
            print(f"#{n} started from the queue")
        if not started:
            print(f"No alert issue started, {max(free, 0)} of {self.limit} slots free")
        return started


def from_env():
    return Queue(
        target_repo(),
        limit=int(os.environ.get("ALERT_CONCURRENCY") or "1"),
        queued=os.environ.get("QUEUED_LABEL") or "alert-queued",
        running=os.environ.get("RUNNING_LABEL") or "alert-running",
        start=os.environ.get("START_LABEL") or "alert-start",
        agent_bot=os.environ.get("AGENT_BOT") or "pc-dae-claude-agent[bot]",
        run_id=os.environ.get("GITHUB_RUN_ID"),
        stale_minutes=int(os.environ.get("STALE_MINUTES") or "15"),
        settle_seconds=int(os.environ.get("SETTLE_SECONDS") or "10"),
    )


def main(argv, queue_factory=from_env):
    commands = {"take": 3, "release": 3, "next": 2}
    if len(argv) < 2 or commands.get(argv[1]) != len(argv) or (len(argv) == 3 and not re.match(r"^[0-9]+$", argv[2])):
        print(__doc__, file=sys.stderr)
        return 2
    try:
        queue = queue_factory()
        if argv[1] == "take":
            run = queue.take(int(argv[2]))
            print(f"run={'true' if run else 'false'}", file=sys.stderr)
            output = os.environ.get("GITHUB_OUTPUT")
            if output:
                with open(output, "a", encoding="utf-8") as f:
                    f.write(f"run={'true' if run else 'false'}\n")
            else:
                print(f"run={'true' if run else 'false'}")
        elif argv[1] == "release":
            queue.release(int(argv[2]))
        else:
            queue.next()
    except (ValueError, RuntimeError) as e:
        print(f"::error::{e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
