"""The events API, its store, the dry-run scheduler and the acknowledgement comment, issue #192, against a fake
TokenReview and recorded GitHub responses."""

import http.client
import json
import threading

import pytest

from claude_orchestrator.config import parse
from claude_orchestrator.events import (DONE, QUEUED, EventQueue, Events, Managed, Scheduler, classify, effective,
                                        parse_event, plan)
from claude_orchestrator.sessions import SessionStore, TokenReviewer, serve

from .fake import AGENT, ORCHESTRATOR, REPO, FakeGitHub, user

AUDIENCE = "claude-orchestrator-events"
SESSION_AUDIENCE = "claude-session-store"


def sa(namespace, name, audience=AUDIENCE):
    return {"authenticated": True, "audiences": [audience],
            "user": {"username": f"system:serviceaccount:{namespace}:{name}"}}


TOKENS = {
    "intake": sa("arc-example-repository-runners", "arc-runner-sa"),
    "other-intake": sa("arc-example-other-runners", "arc-runner-sa"),
    # The Claude runner of the same repository: its events come with step 3's done, not now
    "claude-runner": sa("claude-example-repository", "claude-runner-sa"),
    "other-sa": sa("arc-example-repository-runners", "default"),
    # A session store token isn't for the events API
    "session": sa("arc-example-repository-runners", "arc-runner-sa", SESSION_AUDIENCE),
}

CONFIG = {
    "repositories": [
        {"repo": REPO, "namespace": "claude-example-repository",
         "intakeNamespace": "arc-example-repository-runners"},
        {"repo": "example/other", "namespace": "claude-example-other",
         "intakeNamespace": "arc-example-other-runners"},
        {"repo": "example/no-intake", "namespace": "claude-example-no-intake"},
    ],
    "dryRun": False,
}


def event(eid="issue_comment:101", name="issue_comment", action="created", sender="human", object_id=101,
          workflow="agent", **extra):
    data = {"id": eid, "event": name, "action": action, "sender": sender, "objectId": object_id,
            "url": f"https://github.com/{REPO}/issues/7#issuecomment-{object_id}", "time": "2026-12-28T17:22:01Z",
            "runId": 52346437244, "runAttempt": 1, "workflow": workflow}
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
    queue = EventQueue(str(tmp_path / "queue.json"))
    woken = []

    def review(body):
        assert body["spec"]["audiences"] == [AUDIENCE]
        return {"status": TOKENS.get(body["spec"]["token"], {"authenticated": False})}

    def session_review(body):
        raise AssertionError("the events API mustn't use the session store's audience")

    events = Events(TokenReviewer(AUDIENCE, review), queue, Managed(config, lambda repo: fake.client()),
                    lambda: woken.append(1))
    server = serve(config, SessionStore(str(tmp_path / "sessions")), TokenReviewer(SESSION_AUDIENCE, session_review),
                   port=0, events=events)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    yield server.server_address[1], queue, fake, woken, tmp_path
    server.shutdown()


def post(port, path, body, token="intake"):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = body if isinstance(body, bytes) else json.dumps(body).encode()
    conn.request("POST", path, body=data, headers=headers)
    r = conn.getresponse()
    answer = r.read()
    conn.close()
    return r.status, json.loads(answer) if answer else None


PATH = f"/v1/events/{REPO}/7"


def test_an_event_is_stored_and_answered_202(api):
    port, queue, _, woken, _ = api
    status, answer = post(port, PATH, event())
    assert (status, answer["item"], answer["duplicate"]) == (202, f"{REPO}#7", False)
    item = queue.items[f"{REPO}#7"]
    assert item["state"] == QUEUED and [e["id"] for e in item["events"]] == ["issue_comment:101"]
    assert item["events"][0]["runId"] == "52346437244" and woken == [1]


def test_it_is_idempotent_on_the_events_id(api):
    port, queue, _, woken, _ = api
    assert post(port, PATH, event())[0] == 202
    # A rerun of the intake job sends the same event again
    status, answer = post(port, PATH, event(runAttempt=2))
    assert (status, answer["duplicate"]) == (202, True)
    assert len(queue.items[f"{REPO}#7"]["events"]) == 1 and woken == [1]
    # Another comment is another event on the same item
    assert post(port, PATH, event("issue_comment:102", object_id=102))[1]["duplicate"] is False
    assert [e["id"] for e in queue.items[f"{REPO}#7"]["events"]] == ["issue_comment:101", "issue_comment:102"]


@pytest.mark.parametrize("token,status", [
    (None, 401),
    ("other-intake", 403),    # another repository's general runners
    ("claude-runner", 403),   # the repository's Claude runner, not its intake
    ("other-sa", 403),        # another ServiceAccount in the general runners' namespace
    ("session", 403),         # a token for the session store's audience
    ("made-up", 403),
])
def test_only_the_repositorys_intake_token_is_accepted(api, token, status):
    port, queue, *_ = api
    assert post(port, PATH, event(), token=token)[0] == status
    assert queue.items == {}


def test_a_repository_without_an_intake_namespace_is_refused(api):
    port, queue, *_ = api
    assert post(port, "/v1/events/example/no-intake/7", event())[0] == 403
    assert queue.items == {}


def test_another_clusters_repository_gets_403(api):
    port, queue, *_ = api
    status, answer = post(port, "/v1/events/example/other/7",
                          event(url="https://github.com/example/other/issues/7"), token="other-intake")
    assert status == 403 and "aws cluster's server" in answer["message"]
    assert queue.items == {}


def test_503_when_the_runner_prefix_cant_be_read(tmp_path):
    config = parse(CONFIG)
    fake = FakeGitHub().on("GET", f"/repos/{REPO}/actions/variables/RUNNER_PREFIX", {"message": "boom"}, status=500)
    queue = EventQueue(str(tmp_path / "queue.json"))
    events = Events(None, queue, Managed(config, lambda repo: fake.client()))
    assert events.handle(config, REPO, "7", json.dumps(event()).encode())[0] == 503
    # Without the App it can't check either
    assert Events(None, queue, Managed(config, None)).handle(config, REPO, "7", json.dumps(event()).encode())[0] == 503
    assert queue.items == {}


def test_the_runner_prefix_is_cached(api):
    port, _, fake, *_ = api
    for n in (101, 102, 103):
        assert post(port, PATH, event(f"issue_comment:{n}", object_id=n))[0] == 202
    reads = [u for m, u, *_ in fake.requests if "RUNNER_PREFIX" in u]
    assert len(reads) == 1


@pytest.mark.parametrize("body,why", [
    (dict(event(), body="@claude do something else"), "unknown fields"),
    (dict(event(), id="nope"), "id must be"),
    (dict(event(), event="push"), "event must be"),
    (dict(event(), sender="not a login"), "sender"),
    (dict(event(), url="https://evil.example.com/x"), "url must be"),
    (dict(event(), url=f"https://github.com/example/other/issues/7"), "url must be"),
    (dict(event(), time="yesterday"), "time"),
    (dict(event(), runId="abc"), "runId"),
    (dict(event(), runAttempt=0), "runAttempt"),
    (dict(event(), workflow="something"), "workflow"),
    (dict(event(), objectId="12"), "objectId"),
    (b"not json", "isn't JSON"),
    (b"[]", "JSON object"),
])
def test_a_bad_event_gets_400(api, body, why):
    port, queue, *_ = api
    status, answer = post(port, PATH, body)
    assert status == 400 and why in answer["message"], answer
    assert queue.items == {}


def test_a_large_body_gets_413(api):
    port, *_ = api
    assert post(port, PATH, b"{" + b" " * 5000 + b"}")[0] == 413


def test_the_store_survives_a_restart(tmp_path):
    path = str(tmp_path / "queue.json")
    queue = EventQueue(path)
    queue.add(REPO, 7, parse_event(json.dumps(event()).encode(), "https://github.com", REPO))
    again = EventQueue(path)
    assert again.items == queue.items and again.items[f"{REPO}#7"]["state"] == QUEUED
    # And still knows the event, so a rerun after the restart isn't added twice
    assert again.add(REPO, 7, parse_event(json.dumps(event()).encode(), "https://github.com", REPO))[1] is True
    # No temporary file left behind
    assert sorted(p.name for p in tmp_path.iterdir()) == ["queue.json"]


def test_a_corrupt_store_starts_afresh(tmp_path):
    path = tmp_path / "queue.json"
    path.write_text("{not json")
    assert EventQueue(str(path)).items == {}


# --- the rules


def ctx(author="human", labels=(), agent_pull=False, report=False):
    return {"author": author, "labels": list(labels), "agentPull": agent_pull, "report": report}


@pytest.mark.parametrize("ev,context,want", [
    (event(sender=AGENT), ctx("agent-app", agent_pull=True, report=True), "finishing"),
    (event("pull_request_review:5", "pull_request_review", "submitted", AGENT, 5), ctx("claude-reviewer", agent_pull=True),
     "finishing"),
    (event(), ctx(), "human"),
    (event(), ctx(labels=["alert", "claude"]), "human"),
    (event("issues:opened:run-1", "issues", "opened", AGENT, 9), ctx("agent-app", labels=["alert", "claude"]), "alert"),
    (event(sender=AGENT), ctx("agent-app", labels=["alert"], report=True), "alert"),
    (event("issues:opened:run-1", "issues", "opened", AGENT, 9), ctx("agent-app", labels=["claude"]), "agents"),
    (event(sender=AGENT), ctx("agent-app", report=True), "agents"),
    (event(sender=AGENT), ctx("agent-app", agent_pull=True, report=False), "other"),
    (event("issues:opened:run-1", "issues", "opened", ORCHESTRATOR, 9), ctx("orchestrator-app"), "agents"),
    (event("pull_request:synchronize:run-1", "pull_request", "synchronize", "human", 3, workflow="reviewer"), ctx(),
     "agents"),
])
def test_classify(ev, context, want):
    assert classify(ev, context) == want


def test_ageing_moves_an_item_up_one_class_each_period():
    assert effective("alert", 0).name == "alert"
    assert effective("alert", 29 * 60).name == "alert"
    assert effective("alert", 30 * 60).name == "agents"
    assert effective("alert", 61 * 60).name == "human"
    assert effective("alert", 10 * 3600).name == "finishing"
    assert effective("finishing", 10 * 3600).name == "finishing"


def queued(oldest, *classes, state=QUEUED):
    return {"state": state, "oldest": oldest, "events": [{"id": f"x:{i}", "class": c} for i, c in enumerate(classes)]}


def test_the_dry_run_order_for_a_mix_of_classes():
    now = 100_000.0
    items = {
        "r#1": queued(now - 60, "alert"),
        "r#2": queued(now - 50, "alert"),
        "r#3": queued(now - 40, "human"),
        "r#4": queued(now - 30, "agents"),
        # An item takes the higher of its events' classes
        "r#5": queued(now - 20, "other", "finishing"),
        "r#6": queued(now - 10, "human", state=DONE),
    }
    order, start = plan(items, now)
    assert [q["key"] for q in order] == ["r#5", "r#3", "r#4", "r#1", "r#2"]
    assert [q["ahead"] for q in order] == [0, 1, 2, 3, 4]
    # Two slots
    assert start == ["r#5", "r#3"]
    assert order[2]["why"] == "2 of 2 slots in use"


def test_at_most_one_alert_at_a_time():
    now = 100_000.0
    items = {"r#1": queued(now - 60, "alert"), "r#2": queued(now - 50, "alert"), "r#3": queued(now - 40, "other")}
    order, start = plan(items, now)
    assert start == ["r#1", "r#3"]
    assert order[1]["key"] == "r#2" and order[1]["why"] == "the alert class's limit of 1 at a time is reached"
    # With an alert run going, no other alert starts, though a slot is free
    items["r#1"]["state"] = "running"
    order, start = plan(items, now)
    assert start == ["r#3"]


def test_ageing_in_the_order():
    now = 100_000.0
    # An alert that has waited 35 minutes is in agents, ahead of a newer agents item, behind a human one
    items = {"r#1": queued(now - 60, "agents"), "r#2": queued(now - 35 * 60, "alert"), "r#3": queued(now, "human")}
    order, _ = plan(items, now, slots=0)
    assert [(q["key"], q["effective"]) for q in order] == [("r#3", "human"), ("r#2", "agents"), ("r#1", "agents")]
    # Its class's limit is still alert's
    assert order[1]["class"] == "alert"


# --- the scheduler and the acknowledgement comment


def scheduler(tmp_path, fake=None, clock=None, **config):
    cfg = parse({**CONFIG, "acknowledge": True, **config})
    queue = EventQueue(str(tmp_path / "queue.json"), clock=clock or (lambda: 1000.0))
    return Scheduler(cfg, queue, (lambda repo: fake.client()) if fake else None, clock=clock or (lambda: 1000.0)), queue


def add(queue, number=7, **kw):
    return queue.add(REPO, number, parse_event(json.dumps(event(**kw)).encode(), "https://github.com", REPO))


def issue_with(fake, number=7, labels=("claude",), pull=False, author="human"):
    data = {"number": number, "labels": [{"name": n} for n in labels], "user": user(author)}
    if pull:
        data["pull_request"] = {"url": "x"}
    fake.on("GET", f"/repos/{REPO}/issues/{number}", data)


def test_the_acknowledgement_is_posted_once_then_edited(tmp_path):
    fake = FakeGitHub()
    issue_with(fake)
    s, queue = scheduler(tmp_path, fake)
    add(queue)
    s.tick()
    assert s.actions == [f"would start {REPO}#7, class human", f"post the acknowledgement on {REPO}#7"]
    (method, path, body), = fake.writes()
    assert (method, path) == ("POST", f"/repos/{REPO}/issues/7/comments")
    assert body["body"].startswith("<!-- claude-orchestrator: item -->\nReceived [a comment by `human`](")
    assert "would have started it" in body["body"] and "dry-run mode" in body["body"]
    assert queue.items[f"{REPO}#7"]["ack"]["id"] == 999 and queue.items[f"{REPO}#7"]["state"] == DONE

    # Nothing changed, nothing is edited
    s.tick()
    assert len(fake.writes()) == 1

    # The next event edits the same comment
    add(queue, eid="issue_comment:102", object_id=102)
    s.tick()
    method, path, body = fake.writes()[-1]
    assert (method, path) == ("PATCH", f"/repos/{REPO}/issues/comments/999")
    assert len([w for w in fake.writes() if w[0] == "POST"]) == 1


def test_a_deleted_acknowledgement_is_posted_again(tmp_path):
    fake = FakeGitHub()
    issue_with(fake)
    fake.on("PATCH", f"/repos/{REPO}/issues/comments/999", {"message": "Not Found"}, status=404)
    s, queue = scheduler(tmp_path, fake)
    add(queue)
    s.tick()
    add(queue, eid="issue_comment:102", object_id=102)
    s.tick()
    assert [w[0] for w in fake.writes()] == ["POST", "PATCH", "POST"]


def test_the_acknowledgement_never_mentions_the_trigger_phrase(tmp_path):
    fake = FakeGitHub()
    issue_with(fake)
    s, queue = scheduler(tmp_path, fake)
    add(queue)
    s.tick()
    # conftest's check of every posted body does the rest
    assert all("@claude" not in b for b in fake.comments())


def test_no_acknowledgement_when_its_off_or_a_dry_run(tmp_path):
    fake = FakeGitHub()
    issue_with(fake)
    for config in ({"acknowledge": False}, {"dryRun": True}):
        s, queue = scheduler(tmp_path / str(len(config)) / list(config)[0], fake, **config)
        add(queue)
        s.tick()
        assert queue.items[f"{REPO}#7"]["state"] == DONE
    assert fake.writes() == []


def test_the_reviewers_items_get_no_acknowledgement(tmp_path):
    fake = FakeGitHub()
    issue_with(fake, pull=True, author=AGENT)
    s, queue = scheduler(tmp_path, fake)
    key, _ = add(queue, eid="pull_request:synchronize:run-1", name="pull_request", action="synchronize",
                 object_id=3, workflow="reviewer")
    assert key == f"{REPO}#7:reviewer"
    s.tick()
    assert s.actions == [f"would start {REPO}#7:reviewer, class agents"]
    assert fake.writes() == []


def test_events_are_classified_from_github(tmp_path):
    fake = FakeGitHub()
    issue_with(fake, 7, pull=True, author=AGENT)
    issue_with(fake, 8, labels=("alert", "claude"), author=AGENT)
    fake.on("GET", f"/repos/{REPO}/issues/comments/201", {"body": "<!-- claude-agent-report: x/y#1 -->\nMerged"})
    fake.on("GET", f"/repos/{REPO}/pulls/7/reviews/301", {"body": "<!-- claude-reviewer -->\nChanges"})
    s, queue = scheduler(tmp_path, fake, acknowledge=False)
    add(queue, 7, eid="issue_comment:201", sender=AGENT, object_id=201)
    add(queue, 7, eid="pull_request_review:301", name="pull_request_review", action="submitted", sender=AGENT,
        object_id=301)
    add(queue, 8, eid="issues:opened:run-5", name="issues", action="opened", sender=AGENT, object_id=8)
    s.classify_new()
    assert [e["class"] for e in queue.items[f"{REPO}#7"]["events"]] == ["finishing", "finishing"]
    assert [e["class"] for e in queue.items[f"{REPO}#8"]["events"]] == ["alert"]
    # It read the bodies' markers with its own App, the request carried none
    assert any(u.endswith("/issues/comments/201") for _, u, *_ in fake.requests)


def test_without_github_the_events_are_still_classified(tmp_path):
    s, queue = scheduler(tmp_path)
    add(queue)
    s.tick()
    assert s.actions == [f"would start {REPO}#7, class human"]


def test_a_done_item_is_queued_again_by_a_new_event_and_old_ones_pruned(tmp_path):
    now = [1000.0]
    s, queue = scheduler(tmp_path, clock=lambda: now[0])
    add(queue)
    s.tick()
    assert queue.items[f"{REPO}#7"]["state"] == DONE
    add(queue, eid="issue_comment:102", object_id=102)
    assert queue.items[f"{REPO}#7"]["state"] == QUEUED
    assert [e["id"] for e in queue.items[f"{REPO}#7"]["events"]] == ["issue_comment:102"]
    s.tick()
    now[0] += 15 * 86400
    s.tick()
    assert queue.items == {}


def test_config_intake_namespaces():
    config = parse(CONFIG)
    assert config.intake_repository_for("arc-example-repository-runners", "arc-runner-sa").repo == REPO
    assert config.intake_repository_for("arc-example-repository-runners", "default") is None
    assert config.intake_repository_for("", "arc-runner-sa") is None
    assert (config.events_audience, config.acknowledge) == (AUDIENCE, False)
    with pytest.raises(ValueError, match="Claude runner's or another repository's intake"):
        parse({"repositories": [{"repo": "a/b", "namespace": "ns-a", "intakeNamespace": "ns-x"},
                                {"repo": "a/c", "namespace": "ns-c", "intakeNamespace": "ns-x"}]})
    with pytest.raises(ValueError, match="Claude runner's"):
        parse({"repositories": [{"repo": "a/b", "namespace": "ns-a"},
                                {"repo": "a/c", "namespace": "ns-c", "intakeNamespace": "ns-a",
                                 "intakeServiceAccount": "claude-runner-sa"}]})
    with pytest.raises(ValueError, match="intakeNamespace"):
        parse({"repositories": [{"repo": "a/b", "namespace": "ns-a", "intakeNamespace": "Not_A_Namespace"}]})
    with pytest.raises(ValueError, match="must differ"):
        parse({"repositories": [], "eventsAudience": "claude-session-store"})
    with pytest.raises(ValueError, match="acknowledge"):
        parse({"repositories": [], "acknowledge": "yes"})
