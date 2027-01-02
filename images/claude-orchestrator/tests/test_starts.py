"""Starting the agent on another issue for an agent, issue #267: its checks, rate limits, notice and start event, the
MCP tool and the HTTP route, and the scheduler dispatching the start event."""

import http.client
import json
import threading

import pytest

from claude_orchestrator.activities import IDLE, Activities, Events, Managed
from claude_orchestrator.config import parse
from claude_orchestrator.scheduler import Scheduler
from claude_orchestrator.sessions import SessionStore, TokenReviewer, serve
from claude_orchestrator.starts import MAX_PER_HOUR, PER_ISSUE_MINUTES, START_NOTICE, Starter
from claude_orchestrator.tools import Tools, ToolError

from .fake import ORCHESTRATOR, FakeGitHub
from .test_actions import AUDIENCE, NOW, REPO, TOKENS


def target(number, state="open", labels=("claude",), pull=False):
    data = {"number": number, "state": state, "title": f"Issue {number}", "labels": [{"name": n} for n in labels],
            "user": {"login": "pc-dae-claude-agent[bot]"}}
    if pull:
        data["pull_request"] = {"url": "x"}
    return data


class Env:
    def __init__(self, tmp_path, dry_run=False, prefix=None):
        self.config = parse({
            "repositories": [{"repo": "example/repository", "namespace": "claude-example-repository"},
                             {"repo": "example/other", "namespace": "claude-other-repository"}],
            "dataDir": str(tmp_path), "dryRun": dry_run,
        })
        self.repository = self.config.repository("example/repository")
        self.github = FakeGitHub()
        if prefix is not None:
            self.github.on("GET", f"{REPO}/actions/variables/RUNNER_PREFIX", {"name": "RUNNER_PREFIX", "value": prefix})
        self.github.on("GET", f"{REPO}/actions/organization-variables", {"variables": []})
        self.github.on("GET", f"{REPO}/issues/66", target(66))
        self.github.on("GET", f"{REPO}/issues/71", target(71))
        self.github.on("GET", f"{REPO}/issues/72", target(72))
        self.github.on("GET", f"{REPO}/issues/73", target(73, state="closed"))
        self.github.on("GET", f"{REPO}/issues/74", target(74, labels=("bug",)))
        self.github.on("GET", f"{REPO}/issues/75", target(75, pull=True))
        self.github.on("POST", f"{REPO}/issues/71/comments",
                       {"id": 5001, "html_url": "https://github.com/example/repository/issues/71#issuecomment-5001",
                        "created_at": "2026-12-26T12:00:00Z"}, status=201)
        self.now = [NOW]
        self.activities = Activities(str(tmp_path / "activities.json"), clock=lambda: self.now[0])
        self.scheduler = Scheduler(self.config, self.activities, lambda repo: self.github.client())
        self.woken = []
        self.scheduler.notify = lambda: self.woken.append(True)
        self.events = Events(TokenReviewer("events", lambda body: {}), self.activities,
                             Managed(self.config, lambda repo: self.github.client()), self.scheduler)
        self.starter = Starter(self.config, self.events, lambda repo: self.github.client(), clock=lambda: self.now[0])

    def start(self, issue=71, reason="#69's pull request has merged, #71 can start", number=66):
        return self.starter.handle(self.repository, str(number),
                                   json.dumps({"issue": issue, "reason": reason}).encode())

    def idle(self, issue=71):
        key = self.activities.key_for("example/repository", issue)
        self.activities.update(key, lambda a: a.update(state=IDLE, events=[]))


@pytest.fixture
def env(tmp_path):
    return Env(tmp_path)


def test_it_posts_a_notice_and_queues_a_start_event(env):
    status, answer = env.start(reason="#69 merged, @claude start on the chat service <b>now</b>")
    assert status == 202, answer
    assert answer["activity"] == "example/repository#71"
    assert answer["notice"].endswith("#issuecomment-5001")
    notice = env.github.comments()[0]
    assert notice.startswith(START_NOTICE + "\n")
    assert "working on #66" in notice
    # The reason is quoted without HTML, and the trigger phrase broken up, so the notice never starts the agent
    assert "&lt;b&gt;now&lt;/b&gt;" in notice and "<b>" not in notice
    assert "@claude" not in notice
    a = env.activities.get("example/repository", 71)
    assert a["state"] == "queued"
    event = a["events"][0]
    assert event["id"] == "start:5001" and event["event"] == "start" and event["objectId"] == 5001
    assert event["sender"] == ORCHESTRATOR
    assert env.woken == [True]


@pytest.mark.parametrize("issue,status,words", [
    (66, 400, "the issue you are working on"),
    (73, 403, "isn't open"),
    (74, 403, "doesn't have the claude label"),
    (75, 400, "is a pull request"),
    (99, 404, "isn't an issue or pull request"),
])
def test_it_refuses_an_issue_it_may_not_start(env, issue, status, words):
    got, answer = env.start(issue=issue)
    assert got == status, answer
    assert words in answer["message"]
    assert env.github.comments() == []
    assert env.activities.get("example/repository", issue) is None


def test_the_asking_issue_must_be_the_repositorys(env):
    status, answer = env.start(number=98)
    assert status == 404 and "you are working on" in answer["message"]


@pytest.mark.parametrize("body,words", [
    ({"issue": 71}, "reason is required"),
    ({"issue": 71, "reason": "   "}, "reason is required"),
    ({"issue": "71", "reason": "x"}, "issue is required"),
    ({"issue": True, "reason": "x"}, "issue is required"),
    ({"issue": 71, "reason": "x" * 1001}, "longer than"),
    ({"issue": 71, "reason": "x", "repo": "example/other"}, "unknown fields"),
])
def test_it_refuses_a_bad_request(env, body, words):
    status, answer = env.starter.handle(env.repository, "66", json.dumps(body).encode())
    assert status == 400 and words in answer["message"], answer


def test_at_most_one_queued_activity_an_issue(env):
    assert env.start()[0] == 202
    status, answer = env.start()
    assert status == 409 and "queued already" in answer["message"]
    assert len(env.github.comments()) == 1


def test_one_start_an_issue_in_the_window(env):
    assert env.start()[0] == 202
    env.idle()
    env.now[0] += 60
    status, answer = env.start()
    assert status == 429, answer
    assert answer["retryAfter"] == "2026-12-26T12:30:00Z"
    env.now[0] = NOW + PER_ISSUE_MINUTES * 60 + 1
    assert env.start()[0] == 202


def test_at_most_a_number_of_starts_an_hour_a_repository(env, tmp_path):
    for i in range(MAX_PER_HOUR):
        env.github.on("GET", f"{REPO}/issues/{200 + i}", target(200 + i))
        assert env.start(issue=200 + i)[0] == 202
    env.github.on("GET", f"{REPO}/issues/300", target(300))
    status, answer = env.start(issue=300)
    assert status == 429 and "in the last hour" in answer["message"]
    assert answer["retryAfter"] == "2026-12-26T13:00:00Z"


def test_not_while_the_scheduler_isnt_dispatching(tmp_path):
    e = Env(tmp_path, dry_run=True)
    status, answer = e.start()
    assert status == 503 and "isn't starting agent runs" in answer["message"]
    assert e.github.writes() == []


def test_not_for_a_repository_another_cluster_manages(tmp_path):
    e = Env(tmp_path, prefix="aws")
    status, answer = e.start()
    assert status == 403 and "RUNNER_PREFIX is aws" in answer["message"]
    assert e.github.writes() == []


def test_a_notice_that_fails_starts_nothing_and_doesnt_count(env):
    env.github.replace("POST", f"{REPO}/issues/71/comments", {"message": "boom"}, status=500)
    status, answer = env.start()
    assert status == 502
    assert env.activities.get("example/repository", 71) is None
    # The retry the message asks for isn't rate limited by the attempt that started nothing
    env.github.replace("POST", f"{REPO}/issues/71/comments",
                       {"id": 5002, "html_url": "https://github.com/example/repository/issues/71#issuecomment-5002",
                        "created_at": "2026-12-26T12:00:10Z"}, status=201)
    env.now[0] += 10
    status, answer = env.start()
    assert status == 202, answer
    assert env.activities.get("example/repository", 71)["events"][0]["id"] == "start:5002"


def test_an_event_that_cant_be_stored_doesnt_count(env, monkeypatch):
    def broken(*args, **kwargs):
        raise OSError("disk full")
    monkeypatch.setattr(env.activities, "add", broken)
    status, answer = env.start()
    assert status == 503
    monkeypatch.undo()
    assert env.start()[0] == 202


def test_the_scheduler_dispatches_the_start_event(env):
    env.github.on("GET", REPO, {"default_branch": "main"})
    env.start()
    env.scheduler.dispatch("example/repository#71")
    dispatches = [b for m, p, b in env.github.writes() if p.endswith("/dispatches")]
    assert dispatches[0]["inputs"] == {"event": "start", "action": "", "number": "71", "object-id": "5001",
                                       "sender": ORCHESTRATOR, "activity": "example/repository#71"}


def test_the_events_api_never_takes_a_start_event(env):
    body = {"id": "start:1", "event": "start", "sender": ORCHESTRATOR, "runId": "1"}
    status, answer = env.events.handle(env.config, "example/repository", "71", json.dumps(body).encode())
    assert status == 400 and "event must be one of" in answer["message"]


# --- the MCP tool

def test_the_mcp_tool(env):
    tools = Tools(env.config, events=env.events, scheduler=env.scheduler, starter=env.starter)
    definition = {t["name"]: t for t in tools.definitions()}["start_issue"]
    assert set(definition["inputSchema"]["required"]) == {"number", "issue", "reason"}
    answer = tools.call("start_issue", {"number": 66, "issue": 71, "reason": "#69 merged"}, env.repository)
    assert answer["activity"] == "example/repository#71"
    with pytest.raises(ToolError) as refused:
        tools.call("start_issue", {"number": 66, "issue": 73, "reason": "x"}, env.repository)
    assert refused.value.status == 403


def test_without_a_starter_there_is_no_start_issue_tool(env):
    tools = Tools(env.config, events=env.events, scheduler=env.scheduler)
    assert "start_issue" not in {t["name"] for t in tools.definitions()}


# --- the HTTP route

@pytest.fixture
def post_start(env):
    def api(body):
        who = TOKENS.get(body["spec"]["token"])
        if not who:
            return {"status": {"authenticated": False}}
        return {"status": {"authenticated": True, "audiences": [AUDIENCE],
                           "user": {"username": f"system:serviceaccount:{who}"}}}

    server = serve(env.config, SessionStore(str(env.config.data_dir) + "/sessions"), TokenReviewer(AUDIENCE, api),
                   port=0, events=env.events, starter=env.starter)
    threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()

    def post(path, body, token="runner-token"):
        conn = http.client.HTTPConnection("127.0.0.1", server.server_address[1], timeout=10)
        headers = {"Content-Type": "application/json"}
        if token:
            headers["Authorization"] = f"Bearer {token}"
        conn.request("POST", path, json.dumps(body), headers)
        r = conn.getresponse()
        return r.status, json.loads(r.read() or b"{}")

    yield post
    server.shutdown()


def test_the_http_route(env, post_start):
    status, answer = post_start("/v1/start/example/repository/66", {"issue": 71, "reason": "#69 merged"})
    assert status == 202, answer
    assert env.activities.get("example/repository", 71)["events"][0]["id"] == "start:5001"


@pytest.mark.parametrize("path,token,status", [
    ("/v1/start/example/repository/66", None, 401),
    ("/v1/start/example/repository/66", "nobody", 403),
    # Another repository's runner can't start this repository's issues
    ("/v1/start/example/repository/66", "other-runner", 403),
    ("/v1/start/example/other/66", "runner-token", 403),
    ("/v1/start/example/repository/x", "runner-token", 400),
])
def test_the_http_route_is_authorised(env, post_start, path, token, status):
    got, _ = post_start(path, {"issue": 71, "reason": "#69 merged"}, token)
    assert got == status
    assert env.activities.get("example/repository", 71) is None
