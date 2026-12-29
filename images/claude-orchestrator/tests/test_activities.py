"""The events and status APIs and the activities store, issue #204, against a fake TokenReview and recorded GitHub
responses."""

import http.client
import json
import threading

import pytest

from claude_orchestrator.activities import IDLE, QUEUED, RUNNING, Activities, Events, Managed, parse_event
from claude_orchestrator.config import parse
from claude_orchestrator.scheduler import Scheduler
from claude_orchestrator.sessions import SessionStore, TokenReviewer, serve

from .fake import REPO, FakeGitHub

AUDIENCE = "claude-orchestrator-events"
SESSION_AUDIENCE = "claude-session-store"


def sa(namespace, name, audience=AUDIENCE):
    return {"authenticated": True, "audiences": [audience],
            "user": {"username": f"system:serviceaccount:{namespace}:{name}"}}


TOKENS = {
    "notify": sa("arc-example-repository-runners", "arc-runner-sa"),
    "other-notify": sa("arc-example-other-runners", "arc-runner-sa"),
    "claude-runner": sa("claude-example-repository", "claude-runner-sa"),
    "other-sa": sa("arc-example-repository-runners", "default"),
    "session": sa("arc-example-repository-runners", "arc-runner-sa", SESSION_AUDIENCE),
}

CONFIG = {
    "repositories": [
        {"repo": REPO, "namespace": "claude-example-repository", "eventsNamespace": "arc-example-repository-runners"},
        {"repo": "example/other", "namespace": "claude-example-other", "eventsNamespace": "arc-example-other-runners"},
        {"repo": "example/no-events", "namespace": "claude-example-no-events"},
    ],
    "dryRun": False,
    "schedulerFile": "",
}


def event(eid="issue_comment:101", name="issue_comment", action="created", sender="human", object_id=101, **extra):
    data = {"id": eid, "event": name, "action": action, "sender": sender, "objectId": object_id,
            "url": f"https://github.com/{REPO}/issues/7#issuecomment-{object_id}", "time": "2026-12-28T17:22:01Z",
            "runId": 52346437244, "runAttempt": 1}
    data.update(extra)
    return data


def prefixes(fake, repo=REPO, value="local"):
    fake.on("GET", f"/repos/{repo}/actions/variables/RUNNER_PREFIX", {"name": "RUNNER_PREFIX", "value": value})
    return fake


@pytest.fixture
def api(tmp_path):
    config = parse(CONFIG)
    fake = FakeGitHub()
    prefixes(fake)
    prefixes(fake, "example/other", "aws")
    activities = Activities(str(tmp_path / "activities.json"))
    scheduler = Scheduler(config, activities, lambda repo: fake.client())
    woken = []
    scheduler.notify = lambda: woken.append(1)

    def review(body):
        assert body["spec"]["audiences"] == [AUDIENCE]
        return {"status": TOKENS.get(body["spec"]["token"], {"authenticated": False})}

    def session_review(body):
        raise AssertionError("the events API mustn't use the session store's audience")

    events = Events(TokenReviewer(AUDIENCE, review), activities, Managed(config, lambda repo: fake.client()),
                    scheduler)
    server = serve(config, SessionStore(str(tmp_path / "sessions")), TokenReviewer(SESSION_AUDIENCE, session_review),
                   port=0, events=events)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    yield server.server_address[1], activities, fake, woken, scheduler, tmp_path
    server.shutdown()


def request(port, method, path, body=None, token="notify"):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = None if body is None else (body if isinstance(body, bytes) else json.dumps(body).encode())
    conn.request(method, path, body=data, headers=headers)
    r = conn.getresponse()
    answer = r.read()
    conn.close()
    if r.getheader("Content-Type", "").startswith("text/plain"):
        return r.status, answer.decode()
    return r.status, json.loads(answer) if answer else None


PATH = f"/v1/events/{REPO}/7"


def test_an_event_is_stored_and_answered_202(api):
    port, activities, _, woken, *_ = api
    status, answer = request(port, "POST", PATH, event())
    assert (status, answer["activity"], answer["duplicate"]) == (202, f"{REPO}#7", False)
    a = activities.activities[f"{REPO}#7"]
    assert a["state"] == QUEUED and [e["id"] for e in a["events"]] == ["issue_comment:101"]
    assert a["events"][0]["number"] == 7 and woken == [1]


def test_it_is_idempotent_on_the_events_id(api):
    port, activities, _, woken, *_ = api
    assert request(port, "POST", PATH, event())[0] == 202
    status, answer = request(port, "POST", PATH, event(runAttempt=2))
    assert (status, answer["duplicate"]) == (202, True)
    assert len(activities.activities[f"{REPO}#7"]["events"]) == 1 and woken == [1]


def test_the_store_survives_a_restart(api):
    port, activities, *_, tmp_path = api
    request(port, "POST", PATH, event())
    again = Activities(str(tmp_path / "activities.json"))
    assert again.activities[f"{REPO}#7"]["events"][0]["id"] == "issue_comment:101"


@pytest.mark.parametrize("token,status", [
    (None, 401),
    ("other-notify", 403),    # another repository's general runners
    ("claude-runner", 403),   # the repository's Claude runner
    ("other-sa", 403),        # another ServiceAccount in the general runners' namespace
    ("session", 403),         # a token for the session store's audience
    ("made-up", 403),
])
def test_only_the_repositorys_notify_token_is_accepted(api, token, status):
    port, activities, *_ = api
    assert request(port, "POST", PATH, event(), token=token)[0] == status
    assert activities.activities == {}


def test_a_repository_without_an_events_namespace_is_refused(api):
    port, *_ = api
    assert request(port, "POST", "/v1/events/example/no-events/7", event())[0] == 403


def test_another_clusters_repository_is_refused_so_the_agent_runs_directly(api):
    port, activities, *_ = api
    status, answer = request(port, "POST", "/v1/events/example/other/7", event(
        url="https://github.com/example/other/issues/7#issuecomment-101"), token="other-notify")
    assert status == 403 and "aws" in answer["message"]
    assert activities.activities == {}


def test_a_server_that_isnt_starting_runs_answers_503(api):
    port, activities, _, _, scheduler, _ = api
    scheduler.rules["enabled"] = False
    assert request(port, "POST", PATH, event())[0] == 503
    assert activities.activities == {}


@pytest.mark.parametrize("change,message", [
    ({"body": "hello"}, "unknown fields"),
    ({"id": "bad id"}, "id must be"),
    ({"event": "push"}, "event must be"),
    ({"sender": "not a login!"}, "sender"),
    ({"url": "https://evil.example/x"}, "url must be"),
    ({"objectId": -1}, "objectId"),
    ({"runId": "abc"}, "runId"),
])
def test_bad_events_are_refused(change, message):
    with pytest.raises(ValueError, match=message):
        parse_event(json.dumps(event(**change)).encode(), "https://github.com", REPO)


def test_the_status_api_lists_activities_without_a_token(api):
    port, activities, *_ = api
    request(port, "POST", PATH, event())
    status, view = request(port, "GET", "/v1/activities", token=None)
    assert status == 200 and [a["key"] for a in view["activities"]] == [f"{REPO}#7"]
    assert view["activities"][0]["state"] == QUEUED and "body" not in json.dumps(view)
    status, one = request(port, "GET", f"/v1/activities/{REPO}/7", token=None)
    assert status == 200 and one["key"] == f"{REPO}#7"
    assert request(port, "GET", f"/v1/activities/{REPO}/8", token=None)[0] == 404
    assert request(port, "GET", "/v1/activities/../x/1", token=None)[0] == 400
    status, text = request(port, "GET", "/v1/activities?format=text", token=None)
    assert status == 200 and f"{REPO}#7" in text and "STATE" in text


def test_a_pull_request_joins_the_issue_it_closes(tmp_path):
    activities = Activities(str(tmp_path / "a.json"))
    activities.add(REPO, 7, dict(event(), receivedAt=1))
    activities.add(REPO, 9, dict(event("issue_comment:201", object_id=201), receivedAt=2))
    assert activities.join(REPO, 7, 9) == f"{REPO}#7"
    a = activities.activities[f"{REPO}#7"]
    assert a["members"] == [7, 9] and a["addressed"] and [e["id"] for e in a["events"]] == \
        ["issue_comment:101", "issue_comment:201"]
    assert f"{REPO}#9" not in activities.activities
    # Its later events join the issue's activity
    key, _ = activities.add(REPO, 9, event("issue_comment:202", object_id=202))
    assert key == f"{REPO}#7" and activities.busy(REPO, 9)


def test_a_running_pull_request_doesnt_join_until_its_run_finishes(tmp_path):
    activities = Activities(str(tmp_path / "a.json"))
    activities.add(REPO, 9, event())
    activities.update(f"{REPO}#9", lambda a: a.update(state=RUNNING))
    assert activities.join(REPO, 7, 9) is None
    assert f"{REPO}#9" in activities.activities


def test_idle_activities_are_pruned(tmp_path):
    clock = [1_000_000.0]
    activities = Activities(str(tmp_path / "a.json"), clock=lambda: clock[0])
    activities.add(REPO, 7, event())
    activities.update(f"{REPO}#7", lambda a: a.update(state=IDLE))
    clock[0] += 15 * 86400
    assert activities.prune() == 1 and activities.activities == {}
