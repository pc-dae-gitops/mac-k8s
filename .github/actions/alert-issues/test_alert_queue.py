#!/usr/bin/env python3
"""Tests alert_queue.py, the alert issues' agent run queue, issue #173, against an in-memory GitHub holding issues,
their labels, label events and comments, and workflow runs. Run: python3 -I .github/actions/alert-issues/test_alert_queue.py"""

import io
import os
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout

HERE = os.path.dirname(os.path.abspath(__file__))
sys.dont_write_bytecode = True
sys.path.insert(0, HERE)
import alert_queue as aq  # noqa: E402

BOT = "pc-dae-claude-agent[bot]"
NOW = aq.parse_time("2026-12-28T12:00:00Z")


class FakeGitHub:
    def __init__(self, clock):
        self.clock = clock
        self.issues = {}
        self.events = {}
        self.comments = {}
        self.runs = []
        self.labels = set()
        self.calls = []

    def open(self, number, title=None, state="open", labels=("alert", "claude")):
        self.issues[number] = {"number": number, "title": title or f"Alert {number}", "state": state,
                               "labels": [{"name": n} for n in labels]}
        return self.issues[number]

    def has(self, number, label):
        return label in aq.names(self.issues[number])

    def label(self, number, label, at=None):
        issue = self.issues[number]
        if label not in aq.names(issue):
            issue["labels"].append({"name": label})
            self.events.setdefault(number, []).append(
                {"event": "labeled", "label": {"name": label}, "created_at": aq.iso(at or self.clock())})

    def paged(self, path):
        self.calls.append(("GET", path))
        base, _, query = path.partition("?")
        params = dict(p.split("=", 1) for p in query.split("&") if "=" in p)
        if base == "/issues":
            state, label = params["state"], params["labels"]
            return [dict(i) for i in self.issues.values()
                    if (state == "all" or i["state"] == state) and label in aq.names(i)]
        parts = base.strip("/").split("/")
        if parts[0] == "issues" and parts[2] == "events":
            return list(self.events.get(int(parts[1]), []))
        if parts[0] == "issues" and parts[2] == "comments":
            return list(self.comments.get(int(parts[1]), []))
        raise AssertionError(f"unexpected GET {path}")

    def request(self, method, path, body=None, ok404=False):
        self.calls.append((method, path))
        base, _, query = path.partition("?")
        parts = base.strip("/").split("/")
        if method == "GET" and base == "/actions/runs":
            return {"workflow_runs": list(self.runs)}, ""
        if method == "GET" and parts[0] == "issues" and len(parts) == 2:
            return dict(self.issues[int(parts[1])]), ""
        if method == "POST" and parts[0] == "issues" and parts[2] == "labels":
            for name in body["labels"]:
                self.label(int(parts[1]), name)
            return [], ""
        if method == "DELETE" and parts[0] == "issues" and parts[2] == "labels":
            issue = self.issues[int(parts[1])]
            before = len(issue["labels"])
            issue["labels"] = [lb for lb in issue["labels"] if lb["name"] != parts[3]]
            if before == len(issue["labels"]) and not ok404:
                raise RuntimeError("HTTP 404")
            return None, ""
        if method == "POST" and parts[0] == "issues" and parts[2] == "comments":
            self.comments.setdefault(int(parts[1]), []).append({"user": {"login": BOT}, "body": body["body"]})
            return {}, ""
        raise AssertionError(f"unexpected {method} {path}")

    def ensure_label(self, name, colour, description):
        self.labels.add(name)


class QueueTest(unittest.TestCase):
    def setUp(self):
        self.now = NOW
        self.gh = FakeGitHub(lambda: self.now)
        self.slept = []

    def queue(self, limit=1, run_id=1, sleep=None):
        return aq.Queue(self.gh, limit=limit, run_id=run_id, clock=lambda: self.now,
                        sleep=sleep or self.slept.append)

    def quiet(self, fn, *args):
        with redirect_stdout(io.StringIO()):
            return fn(*args)

    def run_for(self, number, status="in_progress", run_id=99):
        self.gh.runs.append({"id": run_id, "status": status, "display_title": self.gh.issues[number]["title"]})

    def test_first_alert_takes_the_slot(self):
        self.gh.open(10)
        self.assertTrue(self.quiet(self.queue().take, 10))
        self.assertTrue(self.gh.has(10, "alert-running"))
        self.assertFalse(self.gh.has(10, "alert-queued"))
        self.assertEqual(self.gh.labels, {"alert-queued", "alert-running", "alert-start"})
        self.assertEqual(self.slept, [10], "didn't wait for another issue taking the slot at the same time")

    def test_three_alerts_run_one_at_a_time_in_turn_none_dropped(self):
        for n in (10, 11, 12):
            self.gh.open(n)
        self.assertTrue(self.quiet(self.queue().take, 10))
        self.run_for(10)
        self.assertFalse(self.quiet(self.queue().take, 11))
        self.assertFalse(self.quiet(self.queue().take, 12))
        for n in (11, 12):
            self.assertTrue(self.gh.has(n, "alert-queued"), n)
            self.assertFalse(self.gh.has(n, "alert-running"), n)
            self.assertIn(aq.QUEUE_MARKER, self.gh.comments[n][0]["body"])
            self.assertIn("#10", self.gh.comments[n][0]["body"])
        self.assertIn("1 older alert issue is queued ahead", self.gh.comments[12][0]["body"])
        # 10's run ends: 11 starts, not 12
        self.gh.runs.clear()
        self.assertEqual(self.quiet(self.queue().release, 10), [11])
        self.assertFalse(self.gh.has(10, "alert-running"))
        self.assertTrue(self.gh.has(11, "alert-start"))
        self.assertFalse(self.gh.has(12, "alert-start"))
        # 11's started run takes the slot it was given, without waiting
        self.slept.clear()
        self.assertTrue(self.quiet(self.queue().take, 11))
        self.assertEqual(self.slept, [])
        self.assertTrue(self.gh.has(11, "alert-running"))
        self.assertFalse(self.gh.has(11, "alert-start") or self.gh.has(11, "alert-queued"))
        self.run_for(11)
        self.assertEqual(self.quiet(self.queue().next), [], "started 12 while 11 runs")
        self.gh.runs.clear()
        self.assertEqual(self.quiet(self.queue().release, 11), [12])
        self.assertTrue(self.quiet(self.queue().take, 12))
        self.assertEqual(self.quiet(self.queue().release, 12), [])

    def test_a_starting_issue_holds_its_slot(self):
        self.gh.open(10, labels=("alert", "claude", "alert-queued"))
        self.gh.open(11)
        self.gh.label(10, "alert-start")
        self.assertFalse(self.quiet(self.queue().take, 11))

    def test_two_at_once_the_newer_gives_its_slot_back(self):
        self.gh.open(10)
        self.gh.open(11)

        # 10 takes the slot while 11 waits to settle, as if both checked before either labelled
        def other_takes(_):
            self.gh.label(10, "alert-running")
        self.assertFalse(self.quiet(self.queue(sleep=other_takes).take, 11))
        self.assertTrue(self.gh.has(11, "alert-queued"))
        self.assertFalse(self.gh.has(11, "alert-running"))

    def test_two_at_once_the_older_keeps_its_slot(self):
        self.gh.open(10)
        self.gh.open(11)

        def other_takes(_):
            self.gh.label(11, "alert-running")
        self.assertTrue(self.quiet(self.queue(sleep=other_takes).take, 10))
        self.assertTrue(self.gh.has(10, "alert-running"))

    def test_a_stale_slot_is_freed(self):
        self.gh.open(10)
        self.gh.label(10, "alert-running", at=self.now - 20 * 60)
        self.gh.open(11)
        self.assertTrue(self.quiet(self.queue().take, 11))
        self.assertFalse(self.gh.has(10, "alert-running"))

    def test_a_slot_with_its_run_going_is_kept(self):
        self.gh.open(10)
        self.gh.label(10, "alert-running", at=self.now - 90 * 60)
        self.run_for(10)
        self.gh.open(11)
        self.assertFalse(self.quiet(self.queue().take, 11))
        self.assertTrue(self.gh.has(10, "alert-running"))

    def test_a_new_slot_is_not_stale_before_its_run_appears(self):
        self.gh.open(10)
        self.gh.label(10, "alert-start", at=self.now - 60)
        self.assertEqual(self.quiet(self.queue().next), [])
        self.assertTrue(self.gh.has(10, "alert-start"))

    def test_its_own_run_doesnt_keep_a_slot(self):
        self.gh.open(10)
        self.gh.label(10, "alert-running", at=self.now - 20 * 60)
        self.run_for(10, run_id=1)
        self.gh.open(11)
        self.assertTrue(self.quiet(self.queue(run_id=1).take, 11))

    def test_next_frees_a_stale_slot_and_starts_the_oldest(self):
        self.gh.open(10)
        self.gh.label(10, "alert-running", at=self.now - 20 * 60)
        self.gh.open(12, labels=("alert", "claude", "alert-queued"))
        self.gh.open(11, labels=("alert", "claude", "alert-queued"))
        self.assertEqual(self.quiet(self.queue().next), [11])

    def test_next_takes_closed_and_answered_issues_out_of_the_queue(self):
        self.gh.open(10, state="closed", labels=("alert", "alert-queued"))
        self.gh.open(11, labels=("alert", "claude", "alert-queued"))
        self.gh.comments[11] = [{"user": {"login": BOT},
                                 "body": "<!-- claude-agent-status run=5 handled-through=2026-12-28T11:00:00Z -->\nDone"}]
        self.gh.open(12, labels=("alert", "claude", "alert-queued"))
        self.assertEqual(self.quiet(self.queue().next), [12])
        self.assertFalse(self.gh.has(10, "alert-queued"))
        self.assertIn("closed", self.gh.comments[10][0]["body"])
        self.assertFalse(self.gh.has(11, "alert-queued") or self.gh.has(11, "alert-start"))

    def test_a_status_comment_still_going_isnt_answered(self):
        self.gh.open(11, labels=("alert", "claude", "alert-queued"))
        self.gh.comments[11] = [{"user": {"login": BOT}, "body": "<!-- claude-agent-status run=5 -->\nWorking"}]
        self.assertEqual(self.quiet(self.queue().next), [11])

    def test_two_slots(self):
        for n in (10, 11, 12):
            self.gh.open(n)
        q = self.queue(limit=2)
        self.assertTrue(self.quiet(q.take, 10))
        self.run_for(10, run_id=90)
        self.assertTrue(self.quiet(q.take, 11))
        self.run_for(11, run_id=91)
        self.assertFalse(self.quiet(q.take, 12))

    def test_no_limit_changes_nothing(self):
        self.gh.open(10)
        q = self.queue(limit=0)
        self.assertTrue(q.take(10))
        self.assertEqual(q.release(10), [])
        self.assertEqual(q.next(), [])
        self.assertEqual(self.gh.calls, [])

    def test_take_starts_older_waiting_issues_when_a_slot_is_free(self):
        self.gh.open(10, labels=("alert", "claude", "alert-queued"))
        self.gh.open(11)
        self.assertFalse(self.quiet(self.queue().take, 11))
        self.assertTrue(self.gh.has(10, "alert-start"))
        self.assertTrue(self.gh.has(11, "alert-queued"))

    def test_a_rerun_of_a_holder_keeps_its_slot(self):
        self.gh.open(10, labels=("alert", "claude", "alert-running"))
        self.assertTrue(self.quiet(self.queue().take, 10))
        self.assertEqual(self.slept, [])


class MainTest(unittest.TestCase):
    def run_main(self, *argv, queue=None):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            rc = aq.main(["alert_queue.py", *argv], queue_factory=lambda: queue)
        return rc, out.getvalue(), err.getvalue()

    def test_usage(self):
        for argv in ((), ("take",), ("take", "x"), ("next", "1"), ("drop", "1")):
            self.assertEqual(self.run_main(*argv)[0], 2, argv)

    def test_take_writes_the_output(self):
        gh = FakeGitHub(lambda: NOW)
        gh.open(10)
        q = aq.Queue(gh, clock=lambda: NOW, sleep=lambda _: None)
        os.environ.pop("GITHUB_OUTPUT", None)
        rc, out, _ = self.run_main("take", "10", queue=q)
        self.assertEqual(rc, 0)
        self.assertTrue(out.rstrip().endswith("run=true"), out)

    def test_an_api_error_fails(self):
        class Broken:
            def take(self, n):
                raise RuntimeError("HTTP 502")
        rc, _, err = self.run_main("take", "10", queue=Broken())
        self.assertEqual(rc, 1)
        self.assertIn("HTTP 502", err)


if __name__ == "__main__":
    unittest.main(verbosity=2)
