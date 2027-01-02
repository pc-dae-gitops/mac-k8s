#!/usr/bin/env python3
"""Tests alert_issues.py against a stub GitHub API, an HTTP server holding issues, comments, labels and pull requests in
memory, and on the Grafana and New Relic payloads in testdata. Run: python3 -I .github/actions/alert-issues/test_alert_issues.py"""

import datetime
import glob
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock
from contextlib import redirect_stdout
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
sys.dont_write_bytecode = True
sys.path.insert(0, HERE)
import alert_issues as ai  # noqa: E402

REPO = "pc-dae-gitops/aws-eks-voters"


class Stub:
    def __init__(self):
        self.issues = []
        self.comments = {}  # each issue's comments' bodies, oldest first
        self.comment_objs = {}  # each issue's comments, as the API returns them
        self.uneditable = set()  # comment IDs editing fails for, as for a comment another App wrote
        self.labels = set()
        self.pulls = []
        self.calls = []
        self.created_labels = []  # each new issue's labels, as the create call gave them
        self.events = {}  # each issue's events, oldest first
        self.closed_at = "2026-12-31T21:00:00Z"  # when the issues it closes closed

    def add_status(self, number, finished=True, created_at="2026-12-31T20:50:00Z", updated_at="2026-12-31T20:58:00Z"):
        """The agent's status comment, as its run posts it, edited with handled-through when the run finishes."""
        first = "<!-- claude-agent-status run=1" + (" handled-through=2026-12-31T20:58:00Z" if finished else "") + " -->"
        comment = self.add_comment(number, first + "\nThe Claude agent has finished.", created_at=created_at)
        comment["updated_at"] = updated_at
        return comment

    def remove_label(self, number, name, login):
        """Removes the label from the issue, recording the unlabeled event, by a Bot when login ends [bot]."""
        issue = next(i for i in self.issues if i["number"] == number)
        issue["labels"] = [l for l in issue["labels"] if l["name"] != name]
        self.events.setdefault(number, []).append(
            {"event": "unlabeled", "label": {"name": name},
             "actor": {"login": login, "type": "Bot" if login.endswith("[bot]") else "User"}})

    def add_comment(self, number, body, user_type="Bot", created_at="2026-12-16T12:10:00Z", login=None):
        login = login or ("pc-dae-claude-agent[bot]" if user_type == "Bot" else "someone")
        comment = {"id": 1000 + sum(len(c) for c in self.comment_objs.values()), "body": body,
                   "user": {"login": login, "type": user_type},
                   "created_at": created_at}
        self.comment_objs.setdefault(number, []).append(comment)
        self.comments.setdefault(number, []).append(body)
        return comment


def handler_for(stub):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def reply(self, code, body=None, link=""):
            data = json.dumps(body).encode() if body is not None else b""
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            if link:
                self.send_header("Link", link)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def body(self):
            n = int(self.headers.get("Content-Length") or 0)
            return json.loads(self.rfile.read(n)) if n else None

        def route(self, method):
            path, _, query = self.path.partition("?")
            params = dict(p.split("=", 1) for p in query.split("&") if "=" in p)
            stub.calls.append((method, path, query))
            assert self.headers["Authorization"] == "Bearer test-token"
            prefix = f"/repos/{REPO}"
            if not path.startswith(prefix):
                return self.reply(404, {"message": "Not Found"})
            path = path[len(prefix):]
            if method == "GET" and path.startswith("/labels/"):
                name = path[len("/labels/"):]
                return self.reply(200, {"name": name}) if name in stub.labels else self.reply(404, {})
            if method == "POST" and path == "/labels":
                stub.labels.add(self.body()["name"])
                return self.reply(201, {})
            if method == "GET" and path == "/issues":
                state, label = params["state"], params["labels"]
                items = [i for i in stub.issues if i["state"] == state and label in [l["name"] for l in i["labels"]]]
                # Pages of 2, to test following the Link header
                page = int(params.get("page", "1"))
                if state == "open":
                    chunk = items[(page - 1) * 2: page * 2]
                    link = ""
                    if page * 2 < len(items):
                        link = f'<http://127.0.0.1:{self.server.server_port}/repos/{REPO}/issues?{query}&page={page + 1}>; rel="next"'
                    return self.reply(200, chunk, link)
                return self.reply(200, sorted(items, key=lambda i: -i["number"]))
            if method == "POST" and path == "/issues":
                b = self.body()
                stub.created_labels.append(list(b["labels"]))
                issue = {"number": 100 + len(stub.issues), "title": b["title"], "body": b["body"], "state": "open",
                         "labels": [{"name": n} for n in b["labels"]]}
                stub.issues.append(issue)
                return self.reply(201, issue)
            m = re.match(r"^/issues/(\d+)/labels$", path)
            if method == "POST" and m:
                issue = next(i for i in stub.issues if i["number"] == int(m.group(1)))
                for name in self.body()["labels"]:
                    if name not in [l["name"] for l in issue["labels"]]:
                        issue["labels"].append({"name": name})
                return self.reply(200, issue["labels"])
            m = re.match(r"^/issues/(\d+)/events$", path)
            if method == "GET" and m:
                # Pages of 1, to test following the Link header
                objs = stub.events.get(int(m.group(1)), [])
                page = int(params.get("page", "1"))
                link = ""
                if page < len(objs):
                    link = f'<http://127.0.0.1:{self.server.server_port}/repos/{REPO}{path}?per_page=100&page={page + 1}>; rel="next"'
                return self.reply(200, objs[page - 1: page], link)
            m = re.match(r"^/issues/comments/(\d+)$", path)
            if method == "PATCH" and m:
                cid = int(m.group(1))
                if cid in stub.uneditable:
                    return self.reply(403, {"message": "Resource not accessible by integration"})
                for n, objs in stub.comment_objs.items():
                    for i, c in enumerate(objs):
                        if c["id"] == cid:
                            c["body"] = stub.comments[n][i] = self.body()["body"]
                            return self.reply(200, c)
                return self.reply(404, {"message": "Not Found"})
            m = re.match(r"^/issues/(\d+)/comments$", path)
            if method == "GET" and m:
                # Pages of 2, with the last page's link, as GitHub sends it
                objs = stub.comment_objs.get(int(m.group(1)), [])
                page, last = int(params.get("page", "1")), max(1, (len(objs) + 1) // 2)
                base = f"http://127.0.0.1:{self.server.server_port}/repos/{REPO}{path}?per_page=100"
                link = f'<{base}&page={page + 1}>; rel="next", <{base}&page={last}>; rel="last"' if page < last else ""
                return self.reply(200, objs[(page - 1) * 2: page * 2], link)
            m = re.match(r"^/issues/(\d+)(/comments)?$", path)
            if m:
                n = int(m.group(1))
                issue = next(i for i in stub.issues if i["number"] == n)
                if m.group(2):
                    return self.reply(201, stub.add_comment(n, self.body()["body"]))
                b = self.body()
                if b.get("state") == "closed" and issue["state"] != "closed":
                    issue["closed_at"] = stub.closed_at
                elif b.get("state") == "open":
                    issue["closed_at"] = None
                issue.update(b)
                return self.reply(200, issue)
            if method == "GET" and path == "/pulls":
                return self.reply(200, stub.pulls)
            return self.reply(404, {"message": "Not Found"})

        def do_GET(self):
            self.route("GET")

        def do_POST(self):
            self.route("POST")

        def do_PATCH(self):
            self.route("PATCH")

    return Handler


def grafana(*alerts):
    return {"action": "grafana-alert", "client_payload": {
        "source": "grafana", "group": "g", "receiver": "github-aws-eks-voters", "alerts": list(alerts)}}


def galert(fp, status="firing", **labels):
    return {"status": status, "fingerprint": fp, "labels": {"alertname": "KubePodCrashLooping", **labels},
            "annotations": {"summary": "Pod is crash looping", "description": "ping @someone `rm -rf`"},
            "startsAt": "2026-12-16T12:00:00Z", "endsAt": "0001-01-01T00:00:00Z",
            "generatorURL": "https://grafana.example.com/alerting/x/view", "silenceURL": "javascript:alert(1)"}


def alertmanager(*alerts, status="firing"):
    """Alertmanager's webhook data, as its receiver sends it, see pc-dae/observability#11."""
    return {"action": "alertmanager-alert", "client_payload": {
        "source": "alertmanager", "group": '{}:{alertname="KubePodCrashLooping"}', "receiver": "github-dispatch",
        "status": status, "alerts": list(alerts)}}


def amalert(fp, status="firing", runbook="https://runbooks.prometheus-operator.dev/runbooks/kubernetes/kubepodcrashlooping"):
    return {"status": status, "fingerprint": fp,
            "labels": {"alertname": "KubePodCrashLooping", "cluster": "voters", "namespace": "voters",
                       "pod": "voters-api-0", "severity": "warning"},
            "annotations": {"summary": "Pod is crash looping.", "description": "Pod voters/voters-api-0 is restarting",
                            "runbook_url": runbook},
            "startsAt": "2026-12-16T12:00:00Z",
            "endsAt": "2026-12-16T12:05:00Z" if status == "resolved" else "0001-01-01T00:00:00Z",
            "generatorURL": "http://vmalert.example.com/vmalert/alert?group_id=1&alert_id=2"}


def flux(severity, reason, name="apps", cluster=None, message="kustomize build failed", at="2026-12-16T12:00:00Z"):
    meta = {"revision": "main@sha1:abc"}
    if cluster:
        meta["cluster"] = cluster
    return {"action": f"Kustomization/{name}.flux-system", "client_payload": {
        "involvedObject": {"kind": "Kustomization", "namespace": "flux-system", "name": name},
        "severity": severity, "reason": reason, "message": message, "metadata": meta,
        "reportingController": "kustomize-controller", "timestamp": at}}


def health_failed(at, name="namespace-arc-system"):
    """kustomize-controller v1.9.6's event for a health check that timed out, e.g. at a cluster's bootstrap."""
    return flux("error", "HealthCheckFailed", name=name, cluster="voters", at=at,
                message="health check failed after 30.13s: timeout waiting for: "
                        "[GitRepository/flux-system/mac-k8s-config status: 'InProgress']")


def health_passed(at, name="namespace-arc-system"):
    """kustomize-controller v1.9.6's recovery event: sent when a health check passes after failing, with the Ready
    condition's reason at that point, Progressing."""
    return flux("info", "Progressing", name=name, cluster="voters", at=at, message="Health check passed in 2.02s")


class AlertIssuesTest(unittest.TestCase):
    def setUp(self):
        self.stub = Stub()
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), handler_for(self.stub))
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.gh = ai.GitHub(f"http://127.0.0.1:{self.server.server_port}", "test-token", REPO)

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()

    def handle(self, event, close=True, grace=0, state=None, at=None):
        """at sets when the alerts were received, as a Flux event's timestamp does, so the times in comments are
        known."""
        parse = ai.parse

        def parse_at(e):
            alerts = parse(e)
            for a in alerts:
                a.at = ai.timestamp(at)
            return alerts
        with redirect_stdout(io.StringIO()), mock.patch.object(ai, "parse", parse_at if at else parse):
            return ai.handle(event, self.gh, "alert", "claude", close, 10, grace, state)

    def test_firing_opens_one_issue_then_comments(self):
        self.assertEqual(self.handle(grafana(galert("aaaa000000000001"))), [("opened", "aaaa000000000001", 100)])
        issue = self.stub.issues[0]
        self.assertEqual({l["name"] for l in issue["labels"]}, {"alert", "claude"})
        self.assertIn("<!-- alert-fingerprint: aaaa000000000001 -->", issue["body"])
        self.assertIn("Alert KubePodCrashLooping: Pod is crash looping", issue["title"])
        self.assertNotIn("@someone", issue["body"])  # no mentions
        self.assertNotIn("javascript:", issue["body"])  # only http(s) links
        self.assertEqual(self.stub.labels, {"alert", "claude"})
        # Opened with only the alert label, then labelled with the agent's, so the agent's workflow starts on the issue
        # being opened: it ignores an issue its App opens with its label, and its App adding the label
        create = [c for c in self.stub.calls if c[:2] == ("POST", f"/repos/{REPO}/issues")]
        label = [c for c in self.stub.calls if c[:2] == ("POST", f"/repos/{REPO}/issues/100/labels")]
        self.assertEqual((len(create), len(label)), (1, 1))
        self.assertLess(self.stub.calls.index(create[0]), self.stub.calls.index(label[0]))
        self.assertEqual(self.stub.created_labels, [["alert"]])
        self.assertEqual(self.handle(grafana(galert("aaaa000000000001"))), [("commented", "aaaa000000000001", 100)])
        self.assertEqual(len(self.stub.issues), 1)
        self.assertTrue(self.stub.comments[100][0].startswith("Still firing."))

    def test_flux_open_counts_only_open_flux_and_grafana_issues(self):
        self.assertEqual(ai.flux_open(self.gh, "alert"), (0, 0))
        self.handle(grafana(galert("aaaa000000000001")))
        self.handle(flux("error", "BuildFailed", name="apps"))
        self.handle(flux("error", "BuildFailed", name="infra"))
        self.assertEqual(ai.flux_open(self.gh, "alert"), (2, 1))
        self.handle(flux("info", "ReconciliationSucceeded", name="infra"))
        self.assertEqual(ai.flux_open(self.gh, "alert"), (1, 1))

    def test_issue_asks_the_agent_to_heal_before_handing_over(self):
        # Issue #143: humans only approve pull requests, so the issue asks the agent to recover the cluster itself and
        # to hand over only a step it can't do, raising an issue to automate it
        self.handle(grafana(galert("aaaa000000000002")))
        body = " ".join(self.stub.issues[0]["body"].split())
        self.assertIn("recover it with the orchestration server's recovery actions, and still fix the cause", body)
        self.assertIn("Hand it to a human only for a step that neither a recovery action nor a pull request can do",
                      body)
        self.assertIn("raise an issue to automate that step", body)
        self.assertNotIn("@claude", body)  # the body never mentions the trigger phrase

    def test_still_firing_updates_its_comment(self):
        fp = "aaaa000000000011"
        self.handle(grafana(galert(fp)))
        self.assertEqual(self.handle(grafana(galert(fp)), at="2026-12-16T13:00:00Z"), [("commented", fp, 100)])
        self.assertEqual(self.handle(grafana(galert(fp)), at="2026-12-16T14:00:00Z"), [("updated", fp, 100)])
        self.assertEqual(self.handle(grafana(galert(fp)), at="2026-12-16T15:00:00Z"), [("updated", fp, 100)])
        self.assertEqual(len(self.stub.comments[100]), 1)
        body = self.stub.comments[100][0]
        self.assertTrue(body.startswith("Still firing."))
        self.assertIn("**Last fired:** 2026-12-16T15:00:00+00:00", body)
        self.assertIn("**Still firing since:** 2026-12-16T13:00:00+00:00, 3 notifications", body)
        self.assertTrue(body.endswith("<!-- alert-still-firing: first=2026-12-16T13:00:00+00:00 count=3 -->"))
        patches = [c for c in self.stub.calls if c[:2] == ("PATCH", f"/repos/{REPO}/issues/comments/1000")]
        self.assertEqual(len(patches), 2)

    def test_still_firing_comments_again_after_another_comment(self):
        fp = "aaaa000000000012"
        self.handle(grafana(galert(fp)))
        self.handle(grafana(galert(fp)))
        # The agent's comment, its App's, and a human's: a new still firing comment follows each
        for user_type, body in (("Bot", "I've raised a pull request for this."), ("User", "Looking at it.")):
            self.stub.add_comment(100, body, user_type=user_type)
            self.assertEqual(self.handle(grafana(galert(fp))), [("commented", fp, 100)])
            self.assertEqual(self.handle(grafana(galert(fp))), [("updated", fp, 100)])
        bodies = self.stub.comments[100]
        self.assertEqual([b.startswith("Still firing.") for b in bodies], [True, False, True, False, True])
        self.assertEqual(bodies[1], "I've raised a pull request for this.")
        self.assertEqual(bodies[3], "Looking at it.")
        self.assertIn("2 notifications", bodies[4])

    def test_still_firing_finds_the_last_comment_on_the_last_page(self):
        fp = "aaaa000000000013"
        self.handle(grafana(galert(fp)))
        for i in range(4):
            self.stub.add_comment(100, f"Comment {i}", user_type="User")
        self.stub.add_comment(100, "Still firing.\n\nold format", created_at="2026-12-16T12:30:00Z")
        # Still firing comments from before they were edited, without the marker, are updated too
        self.assertEqual(self.handle(grafana(galert(fp)), at="2026-12-16T13:00:00Z"), [("updated", fp, 100)])
        self.assertEqual(len(self.stub.comments[100]), 5)
        self.assertIn("**Still firing since:** 2026-12-16T12:30:00+00:00, 2 notifications", self.stub.comments[100][4])
        self.assertIn(("GET", f"/repos/{REPO}/issues/100/comments", "per_page=100&page=3"), self.stub.calls)

    def test_still_firing_ignores_a_human_still_firing_comment(self):
        fp = "aaaa000000000014"
        self.handle(grafana(galert(fp)))
        self.stub.add_comment(100, "Still firing. <!-- alert-still-firing: first=2026-12-16T12:00:00Z count=9 -->",
                              user_type="User")
        self.assertEqual(self.handle(grafana(galert(fp))), [("commented", fp, 100)])
        self.assertEqual(len(self.stub.comments[100]), 2)
        self.assertIn("1 notification\n", self.stub.comments[100][1] + "\n")

    def test_still_firing_comments_when_the_update_fails(self):
        fp = "aaaa000000000015"
        self.handle(grafana(galert(fp)))
        self.handle(grafana(galert(fp)))
        self.stub.uneditable.add(1000)
        self.assertEqual(self.handle(grafana(galert(fp))), [("commented", fp, 100)])
        self.assertEqual(len(self.stub.comments[100]), 2)

    def test_resolved_closes_the_issue(self):
        self.handle(grafana(galert("aaaa000000000002")))
        self.assertEqual(self.handle(grafana(galert("aaaa000000000002", "resolved"))),
                         [("closed", "aaaa000000000002", 100)])
        self.assertEqual(self.stub.issues[0]["state"], "closed")
        self.assertEqual(self.stub.issues[0]["state_reason"], "completed")

    def test_resolved_without_an_issue_does_nothing(self):
        self.assertEqual(self.handle(grafana(galert("aaaa000000000003", "resolved"))),
                         [("ignored", "aaaa000000000003", None)])
        self.assertEqual(self.stub.issues, [])

    def test_resolved_leaves_open_with_a_pull_request(self):
        self.handle(grafana(galert("aaaa000000000004")))
        self.stub.pulls = [{"number": 7, "body": "Fixes it\n\nCloses #100"}, {"number": 8, "body": "Closes #1000"}]
        self.assertEqual(self.handle(grafana(galert("aaaa000000000004", "resolved"))),
                         [("resolved", "aaaa000000000004", 100)])
        self.assertEqual(self.stub.issues[0]["state"], "open")
        self.assertIn("#7", self.stub.comments[100][0])
        self.assertNotIn("#8", self.stub.comments[100][0])

    def test_resolved_leaves_open_when_a_human_removed_the_agent_label(self):
        self.handle(grafana(galert("aaaa000000000005")))
        # The agent removed it, then a human added it back and removed it: the last removal counts
        self.stub.remove_label(100, "claude", "pc-dae-claude-agent[bot]")
        self.stub.remove_label(100, "claude", "someone")
        self.assertEqual(self.handle(grafana(galert("aaaa000000000005", "resolved"))),
                         [("resolved", "aaaa000000000005", 100)])
        self.assertEqual(self.stub.issues[0]["state"], "open")
        self.assertIn("a human removed the `claude` label, so a human is looking at it", self.stub.comments[100][0])

    def test_resolved_leaves_open_without_the_agent_label_and_no_removal(self):
        self.handle(grafana(galert("aaaa00000000000a")))
        self.stub.issues[0]["labels"] = [{"name": "alert"}]
        self.handle(grafana(galert("aaaa00000000000a", "resolved")))
        self.assertEqual(self.stub.issues[0]["state"], "open")
        self.assertIn("a human is looking at it", self.stub.comments[100][0])

    def test_resolved_closes_when_the_agent_removed_its_label(self):
        # The agent hands the issue to a human for a fix outside the repositories, e.g. unsealing Vault, the alert
        # resolving shows it has been done
        self.handle(grafana(galert("aaaa00000000000b")))
        self.stub.events[100] = [{"event": "labeled", "label": {"name": "claude"},
                                  "actor": {"login": "pc-dae-claude-agent[bot]", "type": "Bot"}}]
        self.stub.remove_label(100, "claude", "pc-dae-claude-agent[bot]")
        self.assertEqual(self.handle(grafana(galert("aaaa00000000000b", "resolved"))),
                         [("closed", "aaaa00000000000b", 100)])
        self.assertEqual(self.stub.issues[0]["state"], "closed")
        self.assertIn("The agent removed the `claude` label for a human to act", self.stub.comments[100][0])

    def test_resolved_with_the_agent_label_checks_no_events(self):
        self.handle(grafana(galert("aaaa00000000000c")))
        self.handle(grafana(galert("aaaa00000000000c", "resolved")))
        self.assertFalse([c for c in self.stub.calls if c[1].endswith("/events")])
        self.assertEqual(self.stub.comments[100][0].split("\n")[0], "Resolved, closing.")

    def test_resolved_leaves_open_when_the_agent_removed_its_label_and_a_pull_request_refers(self):
        self.handle(grafana(galert("aaaa00000000000d")))
        self.stub.remove_label(100, "claude", "pc-dae-claude-agent[bot]")
        self.stub.pulls = [{"number": 7, "body": "Closes #100"}]
        self.handle(grafana(galert("aaaa00000000000d", "resolved")))
        self.assertEqual(self.stub.issues[0]["state"], "open")
        self.assertNotIn("a human", self.stub.comments[100][0])

    def test_close_on_resolve_off(self):
        self.handle(grafana(galert("aaaa000000000006")))
        self.handle(grafana(galert("aaaa000000000006", "resolved")), close=False)
        self.assertEqual(self.stub.issues[0]["state"], "open")

    def test_refiring_after_close_opens_a_new_issue_linking_the_old(self):
        self.handle(grafana(galert("aaaa000000000007")))
        self.handle(grafana(galert("aaaa000000000007", "resolved")))
        self.assertEqual(self.handle(grafana(galert("aaaa000000000007"))), [("opened", "aaaa000000000007", 101)])
        self.assertIn("raised before in #100", self.stub.issues[1]["body"])

    def test_finds_issues_on_later_pages(self):
        for i in range(5):
            self.handle(grafana(galert(f"bbbb00000000000{i}")))
        self.assertEqual(self.handle(grafana(galert("bbbb000000000004"))), [("commented", "bbbb000000000004", 104)])
        self.assertEqual(len(self.stub.issues), 5)

    def test_grouped_notification(self):
        actions = self.handle(grafana(galert("cccc000000000001"), galert("cccc000000000002", pod="b")))
        self.assertEqual([a[0] for a in actions], ["opened", "opened"])

    def test_open_issue_cap(self):
        with redirect_stdout(io.StringIO()):
            actions = ai.handle(grafana(galert("dddd000000000001"), galert("dddd000000000002"),
                                        galert("dddd000000000003")), self.gh, "alert", "claude", True, 2)
            self.assertEqual([a[0] for a in actions], ["opened", "opened", "capped"])
            # Still firing comments and resolves aren't capped, and a close makes room
            actions = ai.handle(grafana(galert("dddd000000000001", "resolved"), galert("dddd000000000002"),
                                        galert("dddd000000000003")), self.gh, "alert", "claude", True, 2)
            self.assertEqual([a[0] for a in actions], ["closed", "commented", "opened"])

    def test_invalid_fingerprint_is_skipped(self):
        self.assertEqual(self.handle(grafana(galert("bad fingerprint -->"))), [])

    def test_alertmanager_firing_then_resolved(self):
        self.assertEqual(self.handle(alertmanager(amalert("1a2b3c4d5e6f7a8b"))), [("opened", "1a2b3c4d5e6f7a8b", 100)])
        issue = self.stub.issues[0]
        self.assertEqual(len(self.stub.issues), 1)
        self.assertEqual({l["name"] for l in issue["labels"]}, {"alert", "claude"})
        self.assertIn("**Source:** Alertmanager, receiver `github-dispatch`", issue["body"])
        self.assertNotIn("Grafana", issue["body"])
        self.assertIn("[Runbook](https://runbooks.prometheus-operator.dev/runbooks/kubernetes/kubepodcrashlooping)",
                      issue["body"])
        self.assertNotIn("**Annotations**", issue["body"])  # the runbook is linked, not listed again
        self.assertIn("Alert KubePodCrashLooping (cluster=voters namespace=voters pod=voters-api-0)", issue["title"])
        self.assertEqual(self.handle(alertmanager(amalert("1a2b3c4d5e6f7a8b"))),
                         [("commented", "1a2b3c4d5e6f7a8b", 100)])
        self.assertEqual(self.handle(alertmanager(amalert("1a2b3c4d5e6f7a8b", "resolved"), status="resolved")),
                         [("closed", "1a2b3c4d5e6f7a8b", 100)])
        self.assertEqual(self.stub.issues[0]["state"], "closed")
        self.assertIn("**Source:** Alertmanager", self.stub.comments[100][-1])

    def test_runbook_that_isnt_a_url_is_listed_not_linked(self):
        self.handle(alertmanager(amalert("1a2b3c4d5e6f7a8c", runbook="javascript:alert(1)")))
        body = self.stub.issues[0]["body"]
        self.assertNotIn("[Runbook]", body)
        self.assertIn("| `runbook_url` |", body)

    def test_grafana_runbook_is_linked(self):
        a = galert("aaaa000000000008")
        a["annotations"]["runbook_url"] = "https://example.com/runbook"
        self.handle(grafana(a))
        self.assertIn("**Source:** Grafana, receiver", self.stub.issues[0]["body"])
        self.assertIn("[Runbook](https://example.com/runbook)", self.stub.issues[0]["body"])

    def newrelic(self, name):
        with open(os.path.join(HERE, "testdata", name), encoding="utf-8") as f:
            request = json.load(f)
        return {"action": request["event_type"], "client_payload": request["client_payload"]}

    def test_newrelic_firing_then_resolved(self):
        fp = "4c2f8e7a-1b3d-4e5f-9a8b-7c6d5e4f3a2b"
        self.assertEqual(self.handle(self.newrelic("newrelic-firing.json")), [("opened", fp, 100)])
        issue = self.stub.issues[0]
        self.assertEqual({l["name"] for l in issue["labels"]}, {"alert", "claude"})
        self.assertIn("**Source:** New Relic, receiver `github-aws-eks-voters`", issue["body"])
        self.assertIn("**Status:** firing, since 2025-12-23T23:00:00Z", issue["body"])
        self.assertIn("[New Relic issue](https://radar-api.service.eu.newrelic.com/accounts/1/issues/4c2f8e7a)",
                      issue["body"])
        self.assertNotIn("[Alert rule]", issue["body"])
        self.assertIn("[Runbook](https://runbooks.prometheus-operator.dev/runbooks/kubernetes/kubepodcrashlooping)",
                      issue["body"])
        self.assertIn("| `k8s.container.name` | api |", issue["body"])
        self.assertIn("Alert KubePodCrashLooping (cluster=voters namespace=voters pod=voters-api-0)", issue["title"])
        self.assertEqual(self.handle(self.newrelic("newrelic-firing.json")), [("commented", fp, 100)])
        self.assertEqual(self.handle(self.newrelic("newrelic-resolved.json")), [("closed", fp, 100)])
        self.assertIn("ended 2025-12-24T00:00:00Z", self.stub.comments[100][-1])

    def reopening(self, event, minutes=30, now="2026-12-31T21:05:00Z"):
        with redirect_stdout(io.StringIO()):
            return ai.handle(event, self.gh, "alert", "claude", True, 10, 0, None, minutes,
                             "pc-dae-claude-agent[bot]", ai.timestamp(now))

    def test_newrelic_flapping_reopens_the_issue(self):
        first, second = "9d4a1c2e-5b6f-4a7b-8c9d-0e1f2a3b4c5d", "4ed5593c-1e6c-426b-a3c4-ba22e85e8b95"
        self.assertEqual(self.reopening(self.newrelic("newrelic-node-firing.json")), [("opened", first, 100)])
        body = self.stub.issues[0]["body"]
        key = re.search(r"<!-- alert-key: (key-[0-9a-f]{16}) -->", body).group(1)
        self.stub.add_status(100)  # the agent diagnosed it
        self.assertEqual(self.reopening(self.newrelic("newrelic-node-resolved.json")), [("closed", first, 100)])
        # New Relic's next incident, a new issue ID, the same labels
        self.assertEqual(self.reopening(self.newrelic("newrelic-node-refiring.json")), [("reopened", second, 100)])
        issue = self.stub.issues[0]
        self.assertEqual((len(self.stub.issues), issue["state"]), (1, "open"))
        self.assertIn(f"<!-- alert-fingerprint: {second} -->", issue["body"])
        self.assertNotIn(first + " -->", issue["body"])
        self.assertIn(f"<!-- alert-key: {key} -->", issue["body"])
        self.assertEqual({l["name"] for l in issue["labels"]}, {"alert", "claude"})
        # The agent isn't started again: no label added, no issue opened
        self.assertEqual(len([c for c in self.stub.calls if c[:2] == ("POST", f"/repos/{REPO}/issues/100/labels")]), 1)
        self.assertEqual(len(self.stub.created_labels), 1)
        again = self.stub.comments[100][-1]
        self.assertTrue(again.startswith("Firing again."), again)
        self.assertIn("1 time", again)
        self.assertIn("<!-- alert-firing-again: first=", again)
        # Its resolve closes it again, and the next flap edits the firing again comment
        resolved = self.newrelic("newrelic-node-resolved.json")
        resolved["client_payload"]["alerts"][0]["fingerprint"] = second
        self.assertEqual(self.reopening(resolved), [("closed", second, 100)])
        third = self.newrelic("newrelic-node-refiring.json")
        third["client_payload"]["alerts"][0]["fingerprint"] = "0a1b2c3d-0000-4000-8000-000000000003"
        self.assertEqual(self.reopening(third), [("reopened", "0a1b2c3d-0000-4000-8000-000000000003", 100)])
        firing_again = [c for c in self.stub.comments[100] if c.startswith("Firing again.")]
        self.assertEqual(len(firing_again), 1)
        self.assertIn("2 times", firing_again[0])
        self.assertEqual(len(self.stub.issues), 1)

    def test_reopen_after_reopen_minutes_opens_a_new_issue_linking_the_old(self):
        self.reopening(self.newrelic("newrelic-node-firing.json"))
        self.stub.add_status(100)
        self.reopening(self.newrelic("newrelic-node-resolved.json"))
        # Closed at 21:00, 30 or more minutes before
        actions = self.reopening(self.newrelic("newrelic-node-refiring.json"), now="2026-12-31T21:30:00Z")
        self.assertEqual(actions, [("opened", "4ed5593c-1e6c-426b-a3c4-ba22e85e8b95", 101)])
        self.assertEqual(self.stub.issues[0]["state"], "closed")
        # Linked by its key, though the fingerprint differs
        self.assertIn("raised before in #100", self.stub.issues[1]["body"])

    def test_reopen_needs_the_agent_on_it(self):
        self.reopening(self.newrelic("newrelic-node-firing.json"))
        self.reopening(self.newrelic("newrelic-node-resolved.json"))
        # No agent run, e.g. it was queued and taken out of the queue when it closed: a new issue starts the agent
        self.assertEqual([a[0] for a in self.reopening(self.newrelic("newrelic-node-refiring.json"))], ["opened"])
        self.assertIn("raised before in #100", self.stub.issues[1]["body"])

    def test_reopen_when_the_agent_run_is_going(self):
        self.reopening(self.newrelic("newrelic-node-firing.json"))
        self.stub.add_status(100, finished=False, created_at="2026-12-31T20:55:00Z", updated_at="2026-12-31T20:55:00Z")
        self.reopening(self.newrelic("newrelic-node-resolved.json"))
        self.assertEqual([a[0] for a in self.reopening(self.newrelic("newrelic-node-refiring.json"))], ["reopened"])

    def queue_comment(self, number, created_at="2026-12-31T20:40:00Z", login="pc-dae-claude-orchestrator[bot]"):
        return self.stub.add_comment(number, "<!-- claude-orchestrator: queue -->\nThe orchestration server has "
                                     "queued this for the Claude agent", created_at=created_at, login=login)

    def test_reopen_when_the_orchestrator_has_queued_the_agent_run(self):
        # Issue #274: the orchestration server has queued the agent's run, it hasn't started, so no status comment
        self.reopening(self.newrelic("newrelic-node-firing.json"))
        self.queue_comment(100)
        self.reopening(self.newrelic("newrelic-node-resolved.json"))
        self.assertEqual(self.reopening(self.newrelic("newrelic-node-refiring.json")),
                         [("reopened", "4ed5593c-1e6c-426b-a3c4-ba22e85e8b95", 100)])
        self.assertEqual(len(self.stub.issues), 1)
        self.assertEqual(len(self.stub.created_labels), 1)

    def test_reopen_when_the_queued_run_has_started(self):
        # The queue comment, edited when the run started, then the run's status comment, still going
        self.reopening(self.newrelic("newrelic-node-firing.json"))
        self.queue_comment(100)
        self.stub.add_status(100, finished=False, created_at="2026-12-31T20:55:00Z", updated_at="2026-12-31T20:55:00Z")
        self.reopening(self.newrelic("newrelic-node-resolved.json"))
        self.assertEqual([a[0] for a in self.reopening(self.newrelic("newrelic-node-refiring.json"))], ["reopened"])

    def test_a_queued_run_that_finished_long_ago_doesnt_reopen(self):
        # The queued run started and finished more than reopen-minutes ago: its status comment decides, not the queue's
        self.reopening(self.newrelic("newrelic-node-firing.json"))
        self.queue_comment(100, created_at="2026-12-31T18:00:00Z")
        self.stub.add_status(100, created_at="2026-12-31T19:00:00Z", updated_at="2026-12-31T19:10:00Z")
        self.reopening(self.newrelic("newrelic-node-resolved.json"))
        self.assertEqual([a[0] for a in self.reopening(self.newrelic("newrelic-node-refiring.json"))], ["opened"])

    def test_a_queue_comment_only_counts_from_the_orchestrator_and_while_recent(self):
        self.reopening(self.newrelic("newrelic-node-firing.json"))
        # Not the orchestrator's App, and the orchestrator's over QUEUE_HOURS old
        self.queue_comment(100, login="someone")
        self.queue_comment(100, created_at="2026-12-30T20:00:00Z")
        self.reopening(self.newrelic("newrelic-node-resolved.json"))
        self.assertEqual([a[0] for a in self.reopening(self.newrelic("newrelic-node-refiring.json"))], ["opened"])

    def test_a_queue_comment_isnt_counted_when_orchestrator_bot_is_empty(self):
        self.reopening(self.newrelic("newrelic-node-firing.json"))
        self.queue_comment(100)
        self.reopening(self.newrelic("newrelic-node-resolved.json"))
        with redirect_stdout(io.StringIO()):
            actions = ai.handle(self.newrelic("newrelic-node-refiring.json"), self.gh, "alert", "claude", True, 10, 0,
                                None, 30, "pc-dae-claude-agent[bot]", ai.timestamp("2026-12-31T21:05:00Z"),
                                orchestrator_bot="")
        self.assertEqual([a[0] for a in actions], ["opened"])

    def test_reopen_ignores_an_old_diagnosis_and_others_status_comments(self):
        self.reopening(self.newrelic("newrelic-node-firing.json"))
        # Finished more than reopen-minutes ago, so the agent should look again
        self.stub.add_status(100, created_at="2026-12-31T19:00:00Z", updated_at="2026-12-31T19:10:00Z")
        # A status comment a human wrote isn't the agent's
        self.stub.add_comment(100, "<!-- claude-agent-status run=2 handled-through=x -->", user_type="User")
        self.reopening(self.newrelic("newrelic-node-resolved.json"))
        self.assertEqual([a[0] for a in self.reopening(self.newrelic("newrelic-node-refiring.json"))], ["opened"])

    def test_reopen_off(self):
        self.reopening(self.newrelic("newrelic-node-firing.json"), minutes=0)
        self.stub.add_status(100)
        self.reopening(self.newrelic("newrelic-node-resolved.json"), minutes=0)
        self.assertEqual([a[0] for a in self.reopening(self.newrelic("newrelic-node-refiring.json"), minutes=0)],
                         ["opened"])

    def test_alerts_on_other_nodes_or_pods_dont_share_an_issue(self):
        self.reopening(self.newrelic("newrelic-node-firing.json"))
        self.stub.add_status(100)
        self.reopening(self.newrelic("newrelic-node-resolved.json"))
        other = self.newrelic("newrelic-node-refiring.json")
        other["client_payload"]["alerts"][0]["labels"]["nodeName"] = "local-worker"
        self.assertEqual([a[0] for a in self.reopening(other)], ["opened"])
        self.assertNotIn("raised before", self.stub.issues[1]["body"])
        pod = self.newrelic("newrelic-node-refiring.json")
        pod["client_payload"]["alerts"][0]["fingerprint"] = "0a1b2c3d-0000-4000-8000-000000000004"
        pod["client_payload"]["alerts"][0]["labels"]["pod"] = "voters-api-0"
        self.assertEqual([a[0] for a in self.reopening(pod)], ["opened"])

    def test_alert_key(self):
        labels = {"alertname": "KubeNodeMemoryHigh", "cluster": "c", "nodeName": "n", "severity": "warning",
                  "priority": "HIGH", "pod": ""}
        key = ai.alert_key("newrelic", labels, "fp-1")
        self.assertRegex(key, r"^key-[0-9a-f]{16}$")
        # Labels that change between incidents, and empty ones, don't change it
        self.assertEqual(key, ai.alert_key("newrelic", {**labels, "severity": "critical", "priority": "CRITICAL",
                                                        "id": "2", "nr.alerts.incidentId": "3", "issueId": "4"},
                                           "fp-2"))
        self.assertEqual(key, ai.alert_key("newrelic", {k: v for k, v in labels.items() if k != "pod"}, "fp-3"))
        # Any other label tells alerts apart, not only a fixed list
        for change in ({"nodeName": "m"}, {"cluster": "d"}, {"alertname": "X"}, {"pod": "p"}, {"container": "c"},
                       {"k8s.container.name": "c"}, {"namespace": "x"}, {"deployment": "api"}, {"service": "web"},
                       {"persistentvolumeclaim": "data"}, {"mountpoint": "/var"}, {"device": "sda"}):
            self.assertNotEqual(key, ai.alert_key("newrelic", {**labels, **change}, "fp-1"), change)
        # Grafana's and Alertmanager's fingerprints are stable, their key is the fingerprint
        self.assertEqual(ai.alert_key("grafana", labels, "aaaa000000000001"), "aaaa000000000001")
        self.assertEqual(ai.alert_key("alertmanager", labels, "1a2b3c4d5e6f7a8b"), "1a2b3c4d5e6f7a8b")

    def test_alert_key_ignores_the_entitys_state(self):
        # New Relic copies the entity's tags into the labels, some of which change between incidents of the same alert
        # on the same pod, issue #247
        labels = {"alertname": "KubeContainerMemoryHigh", "cluster": "c", "k8s.podName": "api-5fb8cfff4-jlclc",
                  "k8s.containerName": "api", "k8s.nodeName": "n", "accountId": "1", "nr.alerts.conditionId": "7"}
        key = ai.alert_key("newrelic", labels, "fp-1")
        state = {"k8s.containerId": "7dc50e32", "k8s.containerImage": "voters-api:1.3.1", "k8s.status": "Running",
                 "container.state": "Running", "k8s.reason": "OOMKilled", "reason": "OOMKilled",
                 "newrelic.agentVersion": "1.80.4", "newrelic.integrationVersion": "4.8.0",
                 "pod-template-hash": "5fb8cfff4", "controller-revision-hash": "abc", "pod-template-generation": "2",
                 "controller-uid": "u-1", "batch.kubernetes.io/controller-uid": "u-1"}
        first = ai.alert_key("newrelic", {**labels, **state}, "fp-1")
        self.assertEqual(key, first)
        changed = {k: v + "-2" for k, v in state.items()}
        self.assertEqual(first, ai.alert_key("newrelic", {**labels, **changed}, "fp-2"))
        # Identifying labels that look alike are kept
        for change in ({"accountId": "2"}, {"nr.alerts.conditionId": "8"}, {"k8s.replicasetName": "api-1"},
                       {"k8s.statefulsetName": "db"}, {"k8s.podName": "api-69488d7975-f9ch2"},
                       {"label.app.kubernetes.io/version": "1.3.2"}, {"k8s.deployment.version": "2"},
                       {"label.config-hash": "b"}, {"k8s.deployment.generation": "3"}):
            self.assertNotEqual(key, ai.alert_key("newrelic", {**labels, **change}, "fp-1"), change)

    def test_newrelic_alert_refiring_after_a_container_restart_reopens(self):
        firing = self.newrelic("newrelic-node-firing.json")
        firing["client_payload"]["alerts"][0]["labels"].update({"k8s.containerId": "aaa", "k8s.status": "Running"})
        self.reopening(firing)
        self.stub.add_status(100)
        self.reopening(self.newrelic("newrelic-node-resolved.json"))
        refiring = self.newrelic("newrelic-node-refiring.json")
        refiring["client_payload"]["alerts"][0]["labels"].update({"k8s.containerId": "bbb", "k8s.status": "Pending"})
        self.assertEqual([a[0] for a in self.reopening(refiring)], ["reopened"])

    def test_alerts_differing_in_an_unlisted_label_dont_share_an_issue(self):
        self.reopening(self.newrelic("newrelic-node-firing.json"))
        self.stub.add_status(100)
        self.reopening(self.newrelic("newrelic-node-resolved.json"))
        other = self.newrelic("newrelic-node-refiring.json")
        other["client_payload"]["alerts"][0]["labels"]["deployment"] = "voters-api"
        self.assertEqual([a[0] for a in self.reopening(other)], ["opened"])
        self.assertNotIn("raised before", self.stub.issues[1]["body"])
        # Grafana alerts with the same name and different labels have different fingerprints, so different keys
        self.reopening(grafana(galert("aaaa00000000000d", pod="a")))
        self.stub.add_status(102)
        self.reopening(grafana(galert("aaaa00000000000d", "resolved", pod="a")))
        self.assertEqual([a[0] for a in self.reopening(grafana(galert("aaaa00000000000c", pod="b")))], ["opened"])

    def test_reopen_is_not_capped(self):
        self.reopening(self.newrelic("newrelic-node-firing.json"))
        self.stub.add_status(100)
        self.reopening(self.newrelic("newrelic-node-resolved.json"))
        with redirect_stdout(io.StringIO()):
            ai.handle(grafana(galert("dddd000000000011"), galert("dddd000000000012")), self.gh, "alert", "claude",
                      True, 2)
            # Two issues are open, the limit: the flapping alert's issue is reopened all the same
            actions = ai.handle(self.newrelic("newrelic-node-refiring.json"), self.gh, "alert", "claude", True, 2,
                                0, None, 30, "pc-dae-claude-agent[bot]", ai.timestamp("2026-12-31T21:05:00Z"))
            self.assertEqual([a[0] for a in actions], ["reopened"])
            # Three are open now, above the limit, so a new alert waits
            actions = ai.handle(grafana(galert("dddd000000000013")), self.gh, "alert", "claude", True, 2)
            self.assertEqual([a[0] for a in actions], ["capped"])

    def test_grafana_flapping_reopens_too(self):
        self.reopening(grafana(galert("aaaa00000000000f")))
        self.stub.add_status(100)
        self.reopening(grafana(galert("aaaa00000000000f", "resolved")))
        self.assertEqual(self.reopening(grafana(galert("aaaa00000000000f"))), [("reopened", "aaaa00000000000f", 100)])
        self.assertEqual(self.reopening(grafana(galert("aaaa00000000000f", "resolved"))),
                         [("closed", "aaaa00000000000f", 100)])

    def test_issue_opened_before_keys_is_found_by_fingerprint(self):
        self.reopening(grafana(galert("aaaa00000000000e")))
        self.stub.add_status(100)
        self.reopening(grafana(galert("aaaa00000000000e", "resolved")))
        issue = self.stub.issues[0]
        issue["body"] = re.sub(r"\n<!-- alert-key: \S+ -->", "", issue["body"])
        self.assertEqual([a[0] for a in self.reopening(grafana(galert("aaaa00000000000e")))], ["reopened"])
        self.assertIn("<!-- alert-key: aaaa00000000000e -->", issue["body"])

    def test_newrelic_without_tags_has_no_where(self):
        self.handle(self.newrelic("newrelic-no-tags.json"))
        self.assertEqual(self.stub.issues[0]["title"], "Alert KubernetesMetricsAbsent: Kubernetes metrics are absent")

    def test_when(self):
        self.assertEqual(ai.when(1766530800000), "2025-12-23T23:00:00Z")
        self.assertEqual(ai.when("2026-12-16T12:00:00Z"), "2026-12-16T12:00:00Z")
        self.assertEqual(ai.when(""), "")
        self.assertEqual(ai.when(True), "True")
        self.assertEqual(ai.when(10 ** 30), "1" + "0" * 30)

    def test_flux_error_then_recovery(self):
        self.assertEqual(self.handle(flux("error", "BuildFailed"))[0][0], "opened")
        self.assertIn("Flux Kustomization flux-system/apps is failing: BuildFailed", self.stub.issues[0]["title"])
        self.assertEqual(self.handle(flux("error", "BuildFailed"))[0][0], "commented")
        self.assertEqual(self.handle(flux("info", "Progressing")), [])
        self.assertEqual(self.handle(flux("info", "ReconciliationSucceeded"))[0][0], "closed")

    def test_flux_health_check_passed_closes_the_issue(self):
        self.assertEqual(self.handle(health_failed("2026-12-17T12:39:00Z"))[0][0], "opened")
        self.assertEqual(self.handle(health_passed("2026-12-17T12:40:00Z"))[0][0], "closed")
        self.assertEqual(self.stub.issues[0]["state"], "closed")
        self.assertIn("Resolved, closing.", self.stub.comments[100][-1])

    def test_flux_progressing_without_health_check_passed_is_ignored(self):
        self.handle(health_failed("2026-12-17T12:39:00Z"))
        self.assertEqual(self.handle(flux("info", "Progressing", message="Server-side apply completed")), [])
        self.assertEqual(self.stub.issues[0]["state"], "open")

    def test_flux_helmrelease_succeeded_still_resolves(self):
        event = flux("info", "UpgradeSucceeded")
        event["client_payload"]["involvedObject"]["kind"] = "HelmRelease"
        failed = flux("error", "UpgradeFailed")
        failed["client_payload"]["involvedObject"]["kind"] = "HelmRelease"
        self.assertEqual(self.handle(failed)[0][0], "opened")
        self.assertEqual(self.handle(event)[0][0], "closed")

    def test_flux_grace_period_opens_no_issue_inside_it(self):
        state = {}
        self.assertEqual(self.handle(health_failed("2026-12-17T12:39:00Z"), grace=5, state=state)[0][0], "pending")
        self.assertEqual(self.handle(health_failed("2026-12-17T12:42:30Z"), grace=5, state=state)[0][0], "pending")
        self.assertEqual(self.stub.issues, [])
        self.assertEqual(list(state.values()), [{"first": "2026-12-17T12:39:00+00:00", "last": "2026-12-17T12:42:30+00:00"}])

    def test_flux_grace_period_opens_an_issue_after_it(self):
        state = {}
        self.handle(health_failed("2026-12-17T12:39:00Z"), grace=5, state=state)
        self.assertEqual(self.handle(health_failed("2026-12-17T12:44:00Z"), grace=5, state=state)[0][0], "opened")
        self.assertEqual(len(self.stub.issues), 1)
        self.assertEqual([l["name"] for l in self.stub.issues[0]["labels"]], ["alert", "claude"])
        self.assertIn("**Failing since:** 2026-12-17T12:39:00+00:00", self.stub.issues[0]["body"])
        self.assertEqual(state, {})
        # Then it comments, as without a grace period
        self.assertEqual(self.handle(health_failed("2026-12-17T12:45:00Z"), grace=5, state=state)[0][0], "commented")
        self.assertEqual(state, {})

    def test_flux_recovery_in_the_grace_period_starts_it_again(self):
        state = {}
        self.handle(health_failed("2026-12-17T12:39:00Z"), grace=5, state=state)
        self.assertEqual(self.handle(health_passed("2026-12-17T12:40:00Z"), grace=5, state=state)[0][0], "ignored")
        self.assertEqual(state, {})
        self.assertEqual(self.handle(health_failed("2026-12-17T12:45:00Z"), grace=5, state=state)[0][0], "pending")
        self.assertEqual(self.stub.issues, [])

    def test_flux_stale_grace_period_record_starts_again(self):
        # The object recovered without a recovery event reaching the workflow, e.g. after a build failure
        state = {}
        self.handle(health_failed("2026-12-17T12:39:00Z"), grace=5, state=state)
        self.assertEqual(self.handle(health_failed("2026-12-17T14:00:00Z"), grace=5, state=state)[0][0], "pending")
        self.assertEqual(state[ai.flux_fingerprint("Kustomization", "flux-system", "namespace-arc-system")]["first"],
                         "2026-12-17T14:00:00+00:00")

    def test_flux_grace_period_is_per_object(self):
        state = {}
        self.handle(health_failed("2026-12-17T12:39:00Z", name="a"), grace=5, state=state)
        self.assertEqual(self.handle(health_failed("2026-12-17T12:45:00Z", name="b"), grace=5, state=state)[0][0],
                         "pending")
        self.assertEqual(len(state), 2)

    def test_flux_capped_after_grace_period_keeps_the_record(self):
        state = {}
        for i in range(10):
            self.handle(grafana(galert(f"cccc00000000000{i}")))
        self.handle(health_failed("2026-12-17T12:39:00Z"), grace=5, state=state)
        self.assertEqual(self.handle(health_failed("2026-12-17T12:45:00Z"), grace=5, state=state)[0][0], "capped")
        self.assertEqual(len(state), 1)

    def test_grafana_has_no_grace_period(self):
        state = {}
        self.assertEqual(self.handle(grafana(galert("dddd000000000001")), grace=5, state=state)[0][0], "opened")
        self.assertEqual(state, {})

    def test_flux_grace_period_off(self):
        state = {}
        self.assertEqual(self.handle(health_failed("2026-12-17T12:39:00Z"), grace=0, state=state)[0][0], "opened")
        self.assertEqual(state, {})

    def test_state_key(self):
        key = ai.state_key(health_failed("2026-12-17T12:39:00Z"), 5)
        self.assertEqual(key, "alert-issues-" + ai.flux_fingerprint("Kustomization", "flux-system", "namespace-arc-system"))
        self.assertRegex(key, r"^alert-issues-flux-[0-9a-f]{16}$")
        self.assertEqual(ai.state_key(health_failed("2026-12-17T12:39:00Z"), 0), "")
        self.assertEqual(ai.state_key(grafana(galert("dddd000000000001")), 5), "")

    def test_queue_due_skips_repeats_of_a_flux_error(self):
        """Issue #263: retries of a failing health check differ only in the duration in their message, so each is a new
        dispatch. Only the first, and one every interval, runs alert-queue."""
        state = {}
        now = ai.timestamp("2027-01-02T00:00:00Z")
        first = flux("error", "HealthCheckFailed", name="app-voters", at="2027-01-02T00:00:00Z",
                     message="health check failed after 80.707334ms: failed early due to stalled resources: "
                             "[Deployment/voters/voters-mcp status: 'Failed']")
        second = flux("error", "HealthCheckFailed", name="app-voters", at="2027-01-02T00:00:30Z",
                      message="health check failed after 240.166084ms: failed early due to stalled resources: "
                              "[Deployment/voters/voters-mcp status: 'Failed']")
        opened = self.handle(first, state=state)
        self.assertEqual(opened[0][0], "opened")
        with redirect_stdout(io.StringIO()):
            self.assertTrue(ai.queue_due(opened, state, 10, now))
            repeat = self.handle(second, state=state)
            self.assertEqual(repeat[0][0], "commented")
            self.assertFalse(ai.queue_due(repeat, state, 10, now + datetime.timedelta(seconds=30)))
            repeat = self.handle(second, state=state)
            self.assertEqual(repeat[0][0], "updated")
            self.assertFalse(ai.queue_due(repeat, state, 10, now + datetime.timedelta(minutes=9)))
            # Every interval it runs again, so queue-next and flux-recovery still run while it keeps failing
            self.assertTrue(ai.queue_due(repeat, state, 10, now + datetime.timedelta(minutes=10)))
            self.assertFalse(ai.queue_due(repeat, state, 10, now + datetime.timedelta(minutes=11)))
            # Its recovery closes the issue, which always runs it
            closed = self.handle(health_passed("2027-01-02T00:12:00Z", name="app-voters"), state=state)
            self.assertEqual(closed[0][0], "closed")
            self.assertTrue(ai.queue_due(closed, state, 10, now + datetime.timedelta(minutes=12)))

    def test_queue_due_runs_otherwise(self):
        now = ai.timestamp("2027-01-02T00:00:00Z")
        fp = ai.flux_fingerprint("Kustomization", "flux-system", "apps")
        recent = {ai.QUEUE_RECORD.format(fp): (now - datetime.timedelta(minutes=1)).isoformat()}
        with redirect_stdout(io.StringIO()):
            self.assertFalse(ai.queue_due([("updated", fp, 100)], dict(recent), 10, now))
            self.assertFalse(ai.queue_due([("pending", fp, None)], dict(recent), 10, now))
            self.assertFalse(ai.queue_due([("capped", fp, None)], dict(recent), 10, now))
            # Changes to an issue
            for action in ("opened", "reopened", "closed", "resolved", "ignored"):
                self.assertTrue(ai.queue_due([(action, fp, 100)], dict(recent), 10, now), action)
            # Off, no record kept, no record yet, an invalid or future record
            self.assertTrue(ai.queue_due([("updated", fp, 100)], dict(recent), 0, now))
            self.assertTrue(ai.queue_due([("updated", fp, 100)], None, 10, now))
            self.assertTrue(ai.queue_due([("updated", fp, 100)], {}, 10, now))
            self.assertTrue(ai.queue_due([("updated", fp, 100)], {ai.QUEUE_RECORD.format(fp): "soon"}, 10, now))
            self.assertTrue(ai.queue_due([("updated", fp, 100)], {ai.QUEUE_RECORD.format(fp): 5}, 10, now))
            self.assertTrue(ai.queue_due([("updated", fp, 100)], {ai.QUEUE_RECORD.format(fp): "2027-01-02T00:00:00"},
                                         10, now))
            future = {ai.QUEUE_RECORD.format(fp): (now + datetime.timedelta(hours=1)).isoformat()}
            self.assertTrue(ai.queue_due([("updated", fp, 100)], future, 10, now))
            # Grafana's and other webhook alerts, and events with no alerts, always run it
            self.assertTrue(ai.queue_due([("updated", "aaaa000000000001", 100)], dict(recent), 10, now))
            self.assertTrue(ai.queue_due([], dict(recent), 10, now))
        # The record doesn't disturb the grace period record
        state = dict(recent)
        self.handle(health_failed("2026-12-17T12:39:00Z", name="apps"), grace=5, state=state)
        self.assertEqual(state[fp]["first"], "2026-12-17T12:39:00+00:00")
        self.assertIn(ai.QUEUE_RECORD.format(fp), state)

    def test_flux_cluster_in_title(self):
        self.handle(flux("error", "BuildFailed", cluster="voters"))
        self.assertIn("flux-system/apps is failing on voters: BuildFailed", self.stub.issues[0]["title"])

    def test_issue_lets_the_agent_raise_issues_elsewhere(self):
        self.handle(grafana(galert("eeee000000000001")))
        self.assertIn("raise an issue there", self.stub.issues[0]["body"])

    def test_flux_info_without_issue(self):
        self.assertEqual(self.handle(flux("info", "ReconciliationSucceeded"))[0][0], "ignored")

    def test_unknown_event_fails(self):
        with self.assertRaises(ValueError):
            ai.parse({"action": "x", "client_payload": {"foo": 1}})


def flux_object(kind="GitRepository", ready="True", since="2026-12-27T10:26:29Z", generation=1, observed=1,
                suspend=False):
    return {"kind": kind, "metadata": {"name": "mac-k8s-config", "namespace": "mimir", "generation": generation},
            "spec": {"suspend": suspend} if suspend else {},
            "status": {"observedGeneration": observed, "conditions": [
                {"type": "Ready", "status": ready, "reason": "Succeeded" if ready == "True" else "AuthenticationFailed",
                 "message": "stored artifact" if ready == "True" else "failed to get secret", "lastTransitionTime": since}]}}


class FakeKubectl:
    """A cluster's Flux objects, by (resource, namespace, name), for recover."""

    def __init__(self, objects=None, error=None):
        self.objects = objects or {}
        self.error = error
        self.calls = []

    def get(self, resource, name, namespace):
        self.calls.append((resource, namespace, name))
        if self.error:
            raise RuntimeError(self.error)
        return self.objects.get((resource, namespace, name))


GITREPO = "gitrepositories.source.toolkit.fluxcd.io"
CLUSTER = "k8s-paul-carlton-pauls-macbook-air"
NOW = ai.timestamp("2026-12-27T17:00:00Z")


class RecoverTest(unittest.TestCase):
    """recover closes the open Flux issues whose objects are Ready again, which sent no recovery event the workflow
    gets, e.g. pc-dae-gitops/aws-eks-voters#256's GitRepository, which recovered from AuthenticationFailed with only a
    NewArtifact event, and #170's, whose PatchOperationFailed never set Ready to False."""

    def setUp(self):
        self.stub = Stub()
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), handler_for(self.stub))
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.gh = ai.GitHub(f"http://127.0.0.1:{self.server.server_port}", "test-token", REPO)
        self.kubectl = FakeKubectl({(GITREPO, "mimir", "mac-k8s-config"): flux_object()})

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()

    def open_issue(self, kind="GitRepository", namespace="mimir", name="mac-k8s-config", cluster=CLUSTER,
                   created="2026-12-27T09:54:00Z", labels=("alert", "claude")):
        """An open issue as handle raises it for a Flux error event."""
        event = flux("error", "AuthenticationFailed", cluster=cluster, message="failed to get secret")
        event["client_payload"]["involvedObject"] = {"kind": kind, "namespace": namespace, "name": name}
        with redirect_stdout(io.StringIO()):
            alert = ai.parse(event)[0]
        number = 100 + len(self.stub.issues)
        self.stub.issues.append({"number": number, "title": alert.title, "body": ai.issue_body(alert, None),
                                 "state": "open", "created_at": created, "labels": [{"name": l} for l in labels]})
        return number

    def recover(self, close=True, minutes=15, readable=None):
        with redirect_stdout(io.StringIO()):
            return ai.recover(self.gh, "alert", "claude", close, minutes,
                              {CLUSTER: self.kubectl} if readable is None else readable, NOW)

    def test_ready_object_closes_its_issue(self):
        n = self.open_issue()
        self.assertEqual(self.recover(), [("closed", ai.flux_fingerprint("GitRepository", "mimir", "mac-k8s-config"), n)])
        self.assertEqual(self.stub.issues[0]["state"], "closed")
        self.assertEqual(self.stub.issues[0]["state_reason"], "completed")
        self.assertTrue(self.stub.comments[n][0].startswith("Recovered, closing."))
        self.assertIn("has been Ready since 2026-12-27T10:26:29+00:00", self.stub.comments[n][0])
        self.assertEqual(self.kubectl.calls, [(GITREPO, "mimir", "mac-k8s-config")])

    def test_object_that_isnt_ready_stays_open(self):
        self.kubectl.objects[(GITREPO, "mimir", "mac-k8s-config")] = flux_object(ready="False")
        n = self.open_issue()
        self.assertEqual(self.recover()[0][0], "failing")
        self.assertEqual(self.stub.issues[0]["state"], "open")
        self.assertNotIn(n, self.stub.comments)

    def test_recently_ready_object_stays_open(self):
        self.kubectl.objects[(GITREPO, "mimir", "mac-k8s-config")] = flux_object(since="2026-12-27T16:50:00Z")
        self.open_issue()
        self.assertEqual(self.recover()[0][0], "failing")
        self.assertEqual(self.recover(minutes=5)[0][0], "closed")

    def test_unobserved_generation_or_suspended_object_stays_open(self):
        for obj in (flux_object(generation=2, observed=1), flux_object(suspend=True)):
            self.kubectl.objects[(GITREPO, "mimir", "mac-k8s-config")] = obj
            self.open_issue()
            self.assertEqual(self.recover()[0][0], "failing")
            self.stub.issues.clear()

    def test_recent_error_event_keeps_it_open(self):
        """A PatchOperationFailed object's Ready condition can be stale: while its alert still fires it stays open."""
        n = self.open_issue()
        comment = self.stub.add_comment(n, ai.still_firing_body(
            ai.Alert("flux", "x", "firing", "t", "d"), NOW, 3, NOW), created_at="2026-12-27T12:00:00Z")
        comment["updated_at"] = "2026-12-27T16:55:00Z"
        self.assertEqual(self.recover()[0][0], "failing")
        comment["updated_at"] = "2026-12-27T16:40:00Z"
        self.assertEqual(self.recover()[0][0], "closed")

    def test_new_issue_stays_open(self):
        self.open_issue(created="2026-12-27T16:55:00Z")
        self.assertEqual(self.recover()[0][0], "failing")

    def test_human_took_it_stays_open_without_commenting(self):
        n = self.open_issue()
        self.stub.remove_label(n, "claude", "someone")
        self.assertEqual(self.recover()[0][0], "recovered")
        self.assertEqual(self.stub.issues[0]["state"], "open")
        self.assertNotIn(n, self.stub.comments)  # every scheduled run would comment again

    def test_open_pull_request_keeps_it_open(self):
        n = self.open_issue()
        self.stub.pulls.append({"number": 7, "body": f"Fixes #{n}"})
        self.assertEqual(self.recover()[0][0], "recovered")
        self.assertEqual(self.stub.issues[0]["state"], "open")

    def test_agent_handed_over_closes(self):
        n = self.open_issue()
        self.stub.remove_label(n, "claude", "pc-dae-claude-agent[bot]")
        self.assertEqual(self.recover()[0][0], "closed")
        self.assertIn("object recovering shows that has been done", self.stub.comments[n][0])

    def test_close_on_resolve_off(self):
        self.open_issue()
        self.assertEqual(self.recover(close=False)[0][0], "recovered")
        self.assertEqual(self.stub.issues[0]["state"], "open")

    def test_other_clusters_and_missing_objects_are_left(self):
        self.open_issue(cluster="eks-voters")
        self.open_issue(name="gone")
        self.open_issue(cluster=None)
        self.assertEqual([a[0] for a in self.recover()], ["skipped", "missing", "skipped"])
        self.assertEqual({i["state"] for i in self.stub.issues}, {"open"})

    def test_target_cluster_is_read_by_name(self):
        self.open_issue(cluster="eks-voters")
        self.assertEqual(self.recover(readable={"eks-voters": self.kubectl})[0][0], "closed")

    def test_unreadable_cluster_is_skipped(self):
        self.open_issue()
        self.assertEqual(self.recover(readable={CLUSTER: FakeKubectl(error="forbidden")})[0][0], "skipped")

    def test_other_alerts_and_tampered_bodies_are_ignored(self):
        self.stub.issues.append({"number": 90, "body": "<!-- alert-fingerprint: aaaa000000000001 -->",
                                 "state": "open", "created_at": "2026-12-27T09:00:00Z", "labels": [{"name": "alert"}]})
        n = self.open_issue()
        self.stub.issues[1]["body"] = self.stub.issues[1]["body"].replace("mimir/mac-k8s-config", "mimir/other")
        self.assertEqual(self.recover(), [("skipped", ai.flux_fingerprint("GitRepository", "mimir", "mac-k8s-config"), n)])
        self.assertEqual(self.kubectl.calls, [])

    def test_every_kind_the_alert_sends(self):
        for kind in ("GitRepository", "OCIRepository", "HelmRepository", "HelmChart", "Kustomization", "HelmRelease"):
            self.assertIn(kind, ai.FLUX_RESOURCES)

    def test_kubectl_reads_in_cluster_without_connection_flags(self):
        """kubectl ignores the in-cluster config when given a connection flag, e.g. --request-timeout."""
        seen = []

        def run(cmd, **kwargs):
            seen.append(cmd)
            if "configmap" in cmd:
                return subprocess.CompletedProcess(cmd, 0, json.dumps({"data": {"clusterName": CLUSTER}}), "")
            return subprocess.CompletedProcess(cmd, 1, "", 'Error from server (NotFound): x "y" not found')
        with tempfile.NamedTemporaryFile("w") as target, redirect_stdout(io.StringIO()):
            target.write("apiVersion: v1\n")
            target.flush()
            readable = ai.clusters(target.name, run)
            self.assertEqual(list(readable), [CLUSTER])  # both are the same cluster, the first is kept
            self.assertIsNone(readable[CLUSTER].get(GITREPO, "n", "ns"))
            self.assertEqual(seen[1][:3], ["kubectl", "--kubeconfig", target.name])
        self.assertEqual(seen[0], ["kubectl", "get", "configmap", "cluster-config", "-n", "flux-system", "-o", "json"])
        self.assertFalse([c for c in seen if any(a.startswith("--request-timeout") or a.startswith("--server") for a in c)])
        with redirect_stdout(io.StringIO()):
            self.assertEqual(ai.clusters("/nonexistent", run), {CLUSTER: mock.ANY})
            failing = ai.clusters(None, lambda cmd, **kw: subprocess.CompletedProcess(cmd, 1, "", "forbidden"))
        self.assertEqual(failing, {})


class CliTest(unittest.TestCase):
    """alert_issues.py handle, as the action runs it, raises the issues on the repository the event was sent to."""

    def setUp(self):
        self.stub = Stub()
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), handler_for(self.stub))
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump(grafana(galert("ffff000000000001")), f)
        self.event = f.name
        self.env = dict(os.environ, GITHUB_EVENT_PATH=f.name, GH_TOKEN="test-token", GITHUB_REPOSITORY=REPO,
                        GITHUB_API_URL=f"http://127.0.0.1:{self.server.server_port}")
        self.env.pop("TARGET_REPO", None)
        # The agent's runner has these, the tests must never read its Grafana
        for name in ("GRAFANA_URL", "CLAUDE_AGENT_GRAFANA_URL", "GRAFANA_SERVICE_ACCOUNT_TOKEN", "GRAFANA_CA_FILE",
                     "CLAUDE_AGENT_GRAFANA_CA_FILE", "GRAFANA_RESOLVED_MINUTES", "DRY_RUN"):
            self.env.pop(name, None)

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        os.unlink(self.event)

    def run_cli(self, *args):
        return subprocess.run([sys.executable, "-I", os.path.join(HERE, "alert_issues.py"), *args],
                              env=self.env, capture_output=True, text=True)

    def test_handle_raises_on_the_calling_repository(self):
        out = self.run_cli("handle")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertEqual(out.stdout.strip(), "opened ffff000000000001 #100")
        self.assertTrue(all(c[1].startswith(f"/repos/{REPO}/") for c in self.stub.calls), self.stub.calls)

    def test_flux_open_prints_the_count(self):
        out = self.run_cli("flux-open")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertEqual(out.stdout, "count=0\ngrafana=0\ndue=true\n")

    def test_recovery_is_due_once_the_interval_has_passed(self):
        now = ai.timestamp("2026-12-29T13:00:00Z")
        self.assertTrue(ai.recovery_due(None, 10, now))
        self.assertTrue(ai.recovery_due(ai.timestamp("2026-12-29T12:59:00Z"), 0, now))
        self.assertFalse(ai.recovery_due(ai.timestamp("2026-12-29T12:51:00Z"), 10, now))
        self.assertTrue(ai.recovery_due(ai.timestamp("2026-12-29T12:50:00Z"), 10, now))

    def recovery_record(self, minutes_ago):
        """A recovery record, as recover writes it, from minutes_ago, and GITHUB_OUTPUT, as the action passes them."""
        directory = tempfile.mkdtemp()
        record = os.path.join(directory, "recovery", "recovery.json")
        output = os.path.join(directory, "output")
        open(output, "w").close()
        if minutes_ago is not None:
            os.makedirs(os.path.dirname(record))
            last = ai.datetime.datetime.now(ai.datetime.timezone.utc) - ai.datetime.timedelta(minutes=minutes_ago)
            with open(record, "w") as f:
                json.dump({"last": last.isoformat()}, f)
        self.env.update(RECOVERY_STATE_FILE=record, GITHUB_OUTPUT=output)
        return record, output

    def test_flux_open_says_recovery_isnt_due_after_a_recent_run(self):
        """Issue #208: a burst of alert dispatches starts the flux-recovery job's runner at most once an interval."""
        record, _ = self.recovery_record(3)
        self.env["RECOVERY_INTERVAL_MINUTES"] = "10"
        out = self.run_cli("flux-open")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertEqual(out.stdout, "count=0\ngrafana=0\ndue=false\n")
        self.assertIn("isn't due", out.stderr)
        self.env["RECOVERY_INTERVAL_MINUTES"] = "0"  # schedule and workflow_dispatch
        self.assertEqual(self.run_cli("flux-open").stdout, "count=0\ngrafana=0\ndue=true\n")
        record, _ = self.recovery_record(11)
        self.env["RECOVERY_INTERVAL_MINUTES"] = "10"
        self.assertEqual(self.run_cli("flux-open").stdout, "count=0\ngrafana=0\ndue=true\n")
        with open(record, "w") as f:
            f.write("not json")
        out = self.run_cli("flux-open")
        self.assertEqual(out.stdout, "count=0\ngrafana=0\ndue=true\n")
        self.assertIn("::warning::Ignoring the recovery record", out.stderr)
        self.env["RECOVERY_INTERVAL_MINUTES"] = "ten"
        self.assertEqual(self.run_cli("flux-open").returncode, 1)

    def test_recover_skips_when_it_ran_recently(self):
        """A dispatch's flux-recovery job that waited behind another does nothing when that one has just run."""
        self.stub.issues.append({"number": 100, "title": "t", "body": "b", "state": "open",
                                 "created_at": "2000-01-01T00:00:00Z", "labels": [{"name": "alert"}]})
        record, output = self.recovery_record(3)
        with open(record) as f:
            before = f.read()
        self.env.pop("GITHUB_EVENT_PATH")
        self.env["RECOVERY_INTERVAL_MINUTES"] = "10"
        out = self.run_cli("recover")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("isn't due", out.stdout)
        self.assertEqual(self.stub.calls, [])
        with open(output) as f:
            self.assertEqual(f.read(), "")  # so the action saves no new record
        with open(record) as f:
            self.assertEqual(f.read(), before)

    def test_recover_records_when_it_ran(self):
        record, output = self.recovery_record(None)
        self.env.pop("GITHUB_EVENT_PATH")
        self.env["RECOVERY_INTERVAL_MINUTES"] = "10"
        self.env["TARGET_KUBECONFIG"] = "/nonexistent"
        self.env["PATH"] = tempfile.mkdtemp()  # no kubectl, so no cluster to read, recover still runs
        out = subprocess.run([sys.executable, "-I", os.path.join(HERE, "alert_issues.py"), "recover"],
                             env=self.env, capture_output=True, text=True)
        self.assertEqual(out.returncode, 0, out.stderr)
        with open(output) as f:
            self.assertEqual(f.read(), "recorded=true\n")
        with open(record) as f:
            last = ai.timestamp(json.load(f)["last"])
        self.assertLess(ai.datetime.datetime.now(ai.datetime.timezone.utc) - last, ai.datetime.timedelta(minutes=1))
        # The next dispatch's flux-open finds it isn't due
        self.assertEqual(self.run_cli("flux-open").stdout, "count=0\ngrafana=0\ndue=false\n")

    def test_invalid_repository_fails(self):
        self.env["GITHUB_REPOSITORY"] = "not a repo"
        out = self.run_cli("handle")
        self.assertEqual(out.returncode, 1)
        self.assertIn("::error::", out.stderr)
        self.assertEqual(self.stub.calls, [])

    def test_recover_reads_the_cluster_with_kubectl(self):
        """As the scheduled job runs it, with a kubectl on PATH that returns the cluster's objects."""
        bindir = tempfile.mkdtemp()
        with open(os.path.join(bindir, "kubectl"), "w") as f:
            f.write("#!/bin/sh\n"
                    'case "$*" in\n'
                    f"  *configmap*) echo '{json.dumps({'data': {'clusterName': CLUSTER}})}' ;;\n"
                    f"  *gitrepositories*) echo '{json.dumps(flux_object(since='2000-01-01T00:00:00Z'))}' ;;\n"
                    '  *) echo "Error from server (NotFound)" >&2; exit 1 ;;\n'
                    "esac\n")
        os.chmod(os.path.join(bindir, "kubectl"), 0o755)
        event = flux("error", "AuthenticationFailed", cluster=CLUSTER)
        event["client_payload"]["involvedObject"] = {"kind": "GitRepository", "namespace": "mimir",
                                                     "name": "mac-k8s-config"}
        with redirect_stdout(io.StringIO()):
            alert = ai.parse(event)[0]
        self.stub.issues.append({"number": 100, "title": alert.title, "body": ai.issue_body(alert, None),
                                 "state": "open", "created_at": "2000-01-01T00:00:00Z",
                                 "labels": [{"name": "alert"}, {"name": "claude"}]})
        self.env["PATH"] = bindir + os.pathsep + self.env["PATH"]
        self.env.pop("GITHUB_EVENT_PATH")
        self.env["TARGET_KUBECONFIG"] = "/nonexistent"
        out = self.run_cli("recover")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn(f"closed {alert.fingerprint} #100", out.stdout.strip().splitlines())
        self.assertEqual(self.stub.issues[0]["state"], "closed")
        self.env["FLUX_RECOVERED_MINUTES"] = "soon"
        self.assertEqual(self.run_cli("recover").returncode, 1)

    def test_usage(self):
        self.assertEqual(self.run_cli("target").returncode, 2)

    def test_repeated_flux_error_skips_the_queue(self):
        """Issue #263, as the action runs it: two dispatches that differ only in the health check's duration. The
        second changes no issue, so it writes queue=false and the workflow starts no alert-queue runner for it."""
        directory = tempfile.mkdtemp()
        state_file = os.path.join(directory, "state", "state.json")
        output = os.path.join(directory, "output")
        self.env.update(STATE_FILE=state_file, GITHUB_OUTPUT=output, FLUX_GRACE_MINUTES="0",
                        QUEUE_INTERVAL_MINUTES="10")

        def send(duration):
            with open(self.event, "w") as f:
                json.dump(flux("error", "HealthCheckFailed", name="app-voters",
                               message=f"health check failed after {duration}: failed early due to stalled resources: "
                                       "[Deployment/voters/voters-mcp status: 'Failed']"), f)
            open(output, "w").close()
            out = self.run_cli("handle")
            self.assertEqual(out.returncode, 0, out.stderr)
            lines = [l for l in out.stdout.strip().splitlines() if not l.startswith("::")]
            with open(output) as f:
                return lines[-1].split()[0], f.read()

        self.assertEqual(send("80.707334ms"), ("opened", "queue=true\nstate-changed=true\n"))
        self.assertEqual(send("240.166084ms"), ("commented", "queue=false\n"))
        self.assertEqual(send("120.5ms"), ("updated", "queue=false\n"))
        self.env["QUEUE_INTERVAL_MINUTES"] = "ten"
        self.assertEqual(self.run_cli("handle").returncode, 1)

    def test_flux_grace_period_state_file(self):
        """As the action runs it: the record is kept in STATE_FILE between runs, and state-changed=true is written to
        GITHUB_OUTPUT when it changes, so the action saves it to the Actions cache."""
        directory = tempfile.mkdtemp()
        state_file = os.path.join(directory, "state", "state.json")
        output = os.path.join(directory, "output")
        self.env.update(STATE_FILE=state_file, GITHUB_OUTPUT=output)
        self.env.pop("FLUX_GRACE_MINUTES", None)

        def send(event):
            with open(self.event, "w") as f:
                json.dump(event, f)
            open(output, "w").close()
            out = self.run_cli("handle")
            self.assertEqual(out.returncode, 0, out.stderr)
            with open(output) as f:
                return out.stdout.strip().splitlines()[-1].split()[0], f.read()

        self.assertEqual(send(health_failed("2026-12-17T12:39:00Z")), ("pending", "queue=true\nstate-changed=true\n"))
        self.assertTrue(os.path.exists(state_file))
        self.assertEqual(send(health_failed("2026-12-17T12:44:30Z")), ("opened", "queue=true\nstate-changed=true\n"))
        self.assertEqual(send(health_failed("2026-12-17T12:45:00Z")), ("commented", "queue=true\n"))
        self.assertEqual(send(health_passed("2026-12-17T12:46:00Z")), ("closed", "queue=true\n"))
        out = self.run_cli("state-key")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertRegex(out.stdout, r"^key=alert-issues-flux-[0-9a-f]{16}\n$")
        self.env["FLUX_GRACE_MINUTES"] = "0"
        self.assertEqual(self.run_cli("state-key").stdout, "key=\n")
        self.env["FLUX_GRACE_MINUTES"] = "five"
        self.assertEqual(self.run_cli("state-key").returncode, 1)


class GrafanaStub:
    """Grafana's Alertmanager API and frontend settings, as a Viewer's token reads them."""

    def __init__(self):
        self.alerts = []
        self.app_url = "http://grafana.kubernetes.local.internal:3000/"
        self.status = 200
        self.raw = None  # a body to send instead of the alerts, e.g. one that doesn't parse
        self.calls = []

    def serve(self):
        stub = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                stub.calls.append((self.path, self.headers.get("Authorization")))
                if self.path == ai.GRAFANA_ALERTS_PATH:
                    data = stub.raw if stub.raw is not None else json.dumps(stub.alerts).encode()
                    code = stub.status
                elif self.path == "/api/frontend/settings" and stub.app_url is not None:
                    data, code = json.dumps({"appUrl": stub.app_url}).encode(), 200
                else:
                    data, code = b'{"message": "Not found"}', 404
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        return f"http://127.0.0.1:{self.server.server_port}"

    def active(self, fingerprint, rule="k8s-kubepodnotready"):
        self.alerts.append({"fingerprint": fingerprint, "status": {"state": "active", "silencedBy": [], "inhibitedBy": []},
                            "labels": {"alertname": "KubePodNotReady"},
                            "generatorURL": f"http://grafana.kubernetes.local.internal:3000/alerting/grafana/{rule}/view"})


class ReconcileGrafanaTest(unittest.TestCase):
    """reconcile-grafana closes the open Grafana issues whose alerts Grafana no longer lists as active, whose resolved
    notification was lost when a newer one cancelled its pending run, issue #237, e.g. pc-dae-gitops/aws-eks-voters#449."""

    def setUp(self):
        self.stub = Stub()
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), handler_for(self.stub))
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.gh = ai.GitHub(f"http://127.0.0.1:{self.server.server_port}", "test-token", REPO)
        self.grafana_stub = GrafanaStub()
        self.grafana = ai.Grafana(self.grafana_stub.serve() + "/", "viewer-token")

    def tearDown(self):
        for s in (self.server, self.grafana_stub.server):
            s.shutdown()
            s.server_close()

    def open_issue(self, fingerprint, created="2026-12-31T15:42:00Z", labels=("alert", "claude"),
                   generator="http://grafana.kubernetes.local.internal:3000/alerting/grafana/k8s-kubepodnotready/view?orgId=1",
                   event=None):
        """An open issue as handle raises it for a Grafana alert."""
        if event is None:
            alert = galert(fingerprint, cluster=CLUSTER, namespace="voters", pod="sim-manager-6db976c7cc-blbsf")
            alert["generatorURL"] = generator
            event = grafana(alert)
        with redirect_stdout(io.StringIO()):
            alert = ai.parse(event)[0]
        number = 100 + len(self.stub.issues)
        self.stub.issues.append({"number": number, "title": alert.title, "body": ai.issue_body(alert, None),
                                 "state": "open", "created_at": created, "labels": [{"name": l} for l in labels]})
        return number

    def reconcile(self, close=True, minutes=10, now="2026-12-31T17:00:00Z", dry_run=False):
        out = io.StringIO()
        with redirect_stdout(out):
            actions = ai.reconcile_grafana(self.gh, self.grafana, "alert", "claude", close, minutes,
                                           ai.timestamp(now), dry_run)
        self.output = out.getvalue()
        return actions

    def test_inactive_alert_closes_its_issue(self):
        self.grafana_stub.active("da2a84794f2c7106", rule="k8s-kubenodecpuhigh")
        n = self.open_issue("c6b4def44946c491")
        self.assertEqual(self.reconcile(), [("closed", "c6b4def44946c491", n)])
        self.assertEqual(self.stub.issues[0]["state"], "closed")
        self.assertEqual(self.stub.issues[0]["state_reason"], "completed")
        self.assertTrue(self.stub.comments[n][0].startswith("Resolved, closing."))
        self.assertIn("Grafana no longer lists alert `c6b4def44946c491` as active", self.stub.comments[n][0])
        self.assertEqual({c[1] for c in self.grafana_stub.calls}, {"Bearer viewer-token"})

    def test_active_alert_stays_open(self):
        self.grafana_stub.active("c6b4def44946c491")
        n = self.open_issue("c6b4def44946c491")
        self.assertEqual(self.reconcile(), [("firing", "c6b4def44946c491", n)])
        self.assertEqual(self.stub.issues[0]["state"], "open")
        self.assertNotIn(n, self.stub.comments)

    def test_new_issue_stays_open(self):
        n = self.open_issue("c6b4def44946c491", created="2026-12-31T16:55:00Z")
        self.assertEqual(self.reconcile(), [("recent", "c6b4def44946c491", n)])
        self.assertEqual(self.reconcile(minutes=5)[0][0], "closed")

    def test_recent_still_firing_comment_keeps_it_open(self):
        n = self.open_issue("c6b4def44946c491", created="2026-12-31T12:00:00Z")
        comment = self.stub.add_comment(n, ai.still_firing_body(
            ai.Alert("grafana", "x", "firing", "t", "d"), ai.timestamp("2026-12-31T12:00:00Z"), 2,
            ai.timestamp("2026-12-31T16:55:00Z")), created_at="2026-12-31T13:00:00Z")
        comment["updated_at"] = "2026-12-31T16:55:00Z"
        self.assertEqual(self.reconcile()[0][0], "recent")

    def test_open_pull_request_keeps_it_open_without_commenting(self):
        """Every scheduled run would comment again, so it only notes it in its log, as recover does."""
        n = self.open_issue("c6b4def44946c491")
        self.stub.pulls.append({"number": 7, "body": f"Fixes #{n}"})
        self.assertEqual(self.reconcile(), [("resolved", "c6b4def44946c491", n)])
        self.assertEqual(self.stub.issues[0]["state"], "open")
        self.assertNotIn(n, self.stub.comments)

    def test_human_took_it_stays_open(self):
        n = self.open_issue("c6b4def44946c491")
        self.stub.remove_label(n, "claude", "someone")
        self.assertEqual(self.reconcile()[0][0], "resolved")
        self.assertEqual(self.stub.issues[0]["state"], "open")

    def test_agent_handed_over_closes(self):
        n = self.open_issue("c6b4def44946c491")
        self.stub.remove_label(n, "claude", "pc-dae-claude-agent[bot]")
        self.assertEqual(self.reconcile()[0][0], "closed")

    def test_close_on_resolve_off(self):
        self.open_issue("c6b4def44946c491")
        self.assertEqual(self.reconcile(close=False)[0][0], "resolved")
        self.assertEqual(self.stub.issues[0]["state"], "open")

    def test_dry_run_closes_nothing(self):
        n = self.open_issue("c6b4def44946c491")
        self.assertEqual(self.reconcile(dry_run=True), [("would-close", "c6b4def44946c491", n)])
        self.assertEqual(self.stub.issues[0]["state"], "open")
        self.assertNotIn(n, self.stub.comments)

    def test_flux_newrelic_and_alertmanager_issues_are_untouched(self):
        self.open_issue("x", event=flux("error", "BuildFailed", cluster=CLUSTER))
        with open(os.path.join(HERE, "testdata", "newrelic-firing.json")) as f:
            request = json.load(f)
        self.open_issue("x", event={"action": request["event_type"], "client_payload": request["client_payload"]})
        self.open_issue("x", event=alertmanager(amalert("aaaa000000000002")))
        self.assertEqual(self.reconcile(), [])
        self.assertEqual({i["state"] for i in self.stub.issues}, {"open"})
        self.assertFalse([c for c in self.stub.calls if c[0] != "GET"])

    def test_another_grafanas_issue_is_skipped(self):
        n = self.open_issue("c6b4def44946c491", generator="https://grafana.eks.example.com/alerting/grafana/x/view")
        self.assertEqual(self.reconcile(), [("skipped", "c6b4def44946c491", n)])
        self.assertEqual(self.stub.issues[0]["state"], "open")

    def test_issue_on_the_url_it_is_reached_at_is_read_without_app_url(self):
        self.grafana_stub.app_url = None
        n = self.open_issue("c6b4def44946c491", generator=self.grafana.url + "/alerting/grafana/x/view")
        other = self.open_issue("ffff000000000009")
        self.assertEqual(self.reconcile(), [("closed", "c6b4def44946c491", n), ("skipped", "ffff000000000009", other)])
        self.assertIn("Can't read Grafana's appUrl", self.output)
        # An active alert's generatorURL shows Grafana's own URL
        self.grafana_stub.active("aaaa000000000003")
        self.assertEqual(self.reconcile(), [("closed", "ffff000000000009", other)])

    def test_unreachable_or_malformed_grafana_closes_nothing(self):
        self.open_issue("c6b4def44946c491")
        for status, raw in ((500, b"{}"), (200, b"not json"), (200, b'{"alerts": []}'),
                            (200, b'[{"fingerprint": "bad fingerprint!"}]'), (200, b'["x"]')):
            self.grafana_stub.status, self.grafana_stub.raw = status, raw
            self.assertEqual(self.reconcile(), [], raw)
            self.assertIn("::warning::Can't read Grafana's active alerts", self.output)
        self.grafana = ai.Grafana("http://127.0.0.1:1", "viewer-token")
        self.assertEqual(self.reconcile(), [])
        self.assertIn("::warning::Can't read Grafana's active alerts", self.output)
        self.assertEqual(self.stub.issues[0]["state"], "open")
        self.assertFalse([c for c in self.stub.calls if c[0] != "GET"])

    def test_origin(self):
        self.assertEqual(ai.origin("HTTP://Grafana.Example.com:80/x"), "http://grafana.example.com")
        self.assertEqual(ai.origin("https://grafana.example.com:3000/"), "https://grafana.example.com:3000")
        self.assertIsNone(ai.origin("javascript:alert(1)"))
        self.assertIsNone(ai.origin(None))
        self.assertIsNone(ai.origin("http://host:notaport/"))

    def test_flux_open_counts_grafana_issues(self):
        self.open_issue("c6b4def44946c491")
        self.open_issue("x", event=flux("error", "BuildFailed", cluster=CLUSTER))
        self.open_issue("x", event=alertmanager(amalert("aaaa000000000002")))
        self.assertEqual(ai.flux_open(self.gh, "alert"), (1, 1))

    def run_cli(self, command, **env):
        env = dict({k: v for k, v in os.environ.items() if "GRAFANA" not in k}, GH_TOKEN="test-token",
                   GITHUB_REPOSITORY=REPO, GITHUB_API_URL=self.gh.api, PATH=tempfile.mkdtemp(), **env)
        env.pop("TARGET_REPO", None)
        env.pop("GITHUB_EVENT_PATH", None)
        return subprocess.run([sys.executable, "-I", os.path.join(HERE, "alert_issues.py"), command],
                              env=env, capture_output=True, text=True)

    def test_cli(self):
        n = self.open_issue("c6b4def44946c491", created="2000-01-01T00:00:00Z")
        url = self.grafana.url
        out = self.run_cli("reconcile-grafana", GRAFANA_URL=url, DRY_RUN="true")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertEqual(out.stdout.strip().splitlines()[-1], f"would-close c6b4def44946c491 #{n}")
        self.assertEqual(self.stub.issues[0]["state"], "open")
        self.assertEqual(self.run_cli("reconcile-grafana").returncode, 1)  # no Grafana
        self.assertEqual(self.run_cli("reconcile-grafana", GRAFANA_URL="ftp://x").returncode, 1)
        self.assertEqual(self.run_cli("reconcile-grafana", GRAFANA_URL=url, GRAFANA_RESOLVED_MINUTES="ten").returncode, 1)
        # recover, as the scheduled job runs it on the agent's runner, with no kubectl and no Flux issue, reads the
        # agent's Grafana settings and closes it
        out = self.run_cli("recover", CLAUDE_AGENT_GRAFANA_URL=url, GRAFANA_SERVICE_ACCOUNT_TOKEN="viewer-token")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertEqual(out.stdout.strip().splitlines()[-1], f"closed c6b4def44946c491 #{n}")
        self.assertNotIn("cluster-config", out.stdout + out.stderr)  # no Flux issue, so no cluster read
        self.assertEqual(self.stub.issues[0]["state"], "closed")
        # Without a Grafana it leaves the Grafana issues alone
        self.open_issue("ffff000000000009", created="2000-01-01T00:00:00Z")
        out = self.run_cli("recover")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("leaving the Grafana issues", out.stdout)
        self.assertEqual(self.stub.issues[1]["state"], "open")


class RenderedPayloadTest(unittest.TestCase):
    """Dispatch requests that Grafana's alerting library rendered from the contact point's custom payload, as GitHub
    turns them into events. testdata/grafana-*.json is the contract with the contact point in pc-dae/observability's
    grafana chart: firing, a grouped resolve, and an alert without a cluster label. testdata/newrelic-*.json is the
    contract with pc-dae/observability's newrelic/terraform/templates/github-payload.hbs, rendered with Handlebars and
    New Relic's helpers for the samples in its tests/payload/payload.test.mjs. Update them together."""

    def test_rendered_payloads(self):
        directory = os.path.join(HERE, "testdata")
        files = sorted(glob.glob(os.path.join(directory, "grafana-*.json")))
        self.assertEqual(len(files), 3, files)
        newrelic = sorted(glob.glob(os.path.join(directory, "newrelic-*.json")))
        self.assertEqual(len(newrelic), 6, newrelic)
        files += newrelic
        self.assertTrue(files, f"no payloads in {directory}")
        for path in files:
            with open(path, encoding="utf-8") as f:
                request = json.load(f)
            event = {"action": request["event_type"], "client_payload": request["client_payload"]}
            alerts = ai.parse(event)
            self.assertTrue(alerts, path)
            for a in alerts:
                # Grafana's fingerprints are 16 hex digits, New Relic's its issue's UUID
                self.assertRegex(a.fingerprint, r"^([0-9a-f]{16}|[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12})$")
                self.assertIn(a.status, ("firing", "resolved"))
                self.assertTrue(a.title.startswith("Alert "), a.title)


if __name__ == "__main__":
    unittest.main(verbosity=2)
