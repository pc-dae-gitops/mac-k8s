"""The daily review, issue #250: the digest from recorded sample transcripts, the comparison with the previous digest,
the daily issue created or reused, the instructions' issue cap, the observability sweep, the server's event log and
the scheduler's daily-review class."""

import gzip
import json
import os

import pytest

from claude_orchestrator.activities import Activities
from claude_orchestrator.config import parse
from claude_orchestrator.orchestrator import Orchestrator, State
from claude_orchestrator.review import (DailyReview, EventLog, NewRelic, agent_activity, command_shapes, compare,
                                        instructions, markdown, observability, read_key)
from claude_orchestrator.scheduler import Scheduler, classify, priority

from .fake import ORCHESTRATOR, REPO, FakeGitHub, issue, user

OWNER, NAME = REPO.split("/")
# 2026-12-22T06:00:00Z, the review's default time
NOW = 1_797_919_200.0
SECRET = "hunter2-do-not-copy"


class Clock:
    def __init__(self, now):
        self.now = now

    def __call__(self):
        return self.now


def stamp(ts):
    from datetime import datetime, timezone
    return datetime.fromtimestamp(ts, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.123Z")


def assistant(ts, mid, tools=(), usage=None):
    content = [{"type": "tool_use", "id": tid, "name": name, "input": inp} for tid, name, inp in tools] or \
        [{"type": "text", "text": f"thinking about {SECRET}"}]
    return {"type": "assistant", "timestamp": stamp(ts), "message": {
        "id": mid, "role": "assistant", "content": content,
        "usage": usage or {"input_tokens": 10, "output_tokens": 100, "cache_read_input_tokens": 1000,
                           "cache_creation_input_tokens": 50}}}


def result(ts, tid, text):
    return {"type": "user", "timestamp": stamp(ts), "message": {"role": "user", "content": [
        {"type": "tool_result", "tool_use_id": tid, "content": text}]}}


def bash(tid, command):
    return (tid, "Bash", {"command": command, "description": "x"})


def write_session(root, number, entries, repo=REPO, mtime=NOW - 60):
    owner, name = repo.lower().split("/")
    directory = os.path.join(root, owner, name)
    os.makedirs(directory, exist_ok=True)
    path = os.path.join(directory, f"{number}.0123abcd-0000-4000-8000-00000000000{number % 10}.gz")
    with gzip.open(path, "wt", encoding="utf-8") as f:
        for e in entries:
            f.write(json.dumps(e) + "\n")
        f.write("not json\n")
    os.utime(path, (mtime, mtime))
    with open(os.path.join(directory, f"{number}.json"), "w", encoding="utf-8") as f:
        json.dump({"sessionId": "x", "runId": "1", "savedAt": int(mtime)}, f)
    return path


def sample_sessions(root):
    """Two issues' sessions: #1 with two runs in the window and one entry the day before, #2 a pull request's."""
    t = NOW - 3 * 3600
    write_session(root, 1, [
        # The day before: not counted
        assistant(NOW - 90000, "old", [bash("t0", "kubectl get pods -A")]),
        assistant(t, "m1", [bash("t1", "cd /work && kubectl get hr -n flux-system | grep voters")]),
        # The same message's second content block, with the same usage: counted once
        assistant(t + 1, "m1", [("t2", "Read", {"file_path": "/x"})]),
        result(t + 2, "t1", "x" * 5000 + SECRET),
        result(t + 3, "t2", [{"type": "text", "text": "y" * 300}]),
        assistant(t + 10, "m2", [bash("t3", "gh issue view 250 --comments")]),
        result(t + 11, "t3", "z" * 100),
        # Two hours later: a second run
        assistant(t + 7200, "m3", [bash("t4", "kubectl get hr -n apps")]),
        assistant(t + 7201, "m4", [("t5", "Read", {"file_path": "/y"})]),
        assistant(t + 7202, "m5", [bash("t6", "gh issue view 7 --comments")]),
    ])
    write_session(root, 2, [
        assistant(t + 60, "p1", [bash("u1", "kubectl get hr -n vault")]),
        assistant(t + 61, "p2", [("u2", "Read", {"file_path": "/z"})]),
        assistant(t + 62, "p3", [bash("u3", "gh issue view 9 --comments")]),
        result(t + 63, "u3", "w" * 20000),
    ])
    # Saved before the window: not read
    write_session(root, 3, [assistant(NOW - 100000, "q1")], mtime=NOW - 100000)


def classes(repo, number):
    return {1: "issue", 2: "pull-request"}.get(number, "unknown")


# --- command shapes


@pytest.mark.parametrize("command,shapes", [
    ("cd /work && kubectl get hr -n flux-system -o yaml | yq '.spec'", ["kubectl get hr -n <ns> -o <v>", "yq <path>"]),
    ("gh issue view 250 --comments", ["gh issue view <n> --comments"]),
    ("FOO=1 sudo apt-get install -y jq", ["apt-get install -y <v>"]),
    ("kubectl --namespace=claude logs deploy/x --tail 50", ["kubectl --namespace=<ns> logs <path> --tail <n>"]),
    ("curl -sS https://example.com/a", ["curl -sS <url>"]),
    ("echo 'unbalanced", ["echo <v>"]),
    ("cd /tmp", []),
    # Not a namespace outside kubectl, helm and flux, a number flag, a redirection, and a here-document's body
    ("sed -n 1,20p values.yaml 2>/dev/null | head -40", ["sed -n <v> <path>", "head -<n>"]),
    ("echo a>b && grep -rn x . >> out.txt", ["echo <v>", "grep -rn <v> <path>"]),
    # Only known programs keep their subcommand words, any other's arguments are placeholders, as the digest is posted
    ("echo somesecretword", ["echo <v>"]),
    ("curl -u user pass https://x", ["curl -u <v> <url>"]),
    ("git log --oneline main", ["git log --oneline <v>"]),
    ("python3 - <<'EOF'\nimport os\nopen('x')\nEOF\ngit status", ["python3 <v>", "git status"]),
    ("cat > f.md <<EOF\nkubectl delete everything\nEOF", ["cat"]),
])
def test_command_shapes(command, shapes):
    assert command_shapes(command) == shapes


# --- the agent's activity


def test_agent_activity_from_sample_transcripts(tmp_path):
    sample_sessions(str(tmp_path))
    agent = agent_activity(str(tmp_path), NOW - 86400, NOW, classes)
    # #1: m1 to m5, five messages, m1 counted once; #2: p1 to p3
    assert agent["totals"] == {"input": 80, "output": 800, "cacheRead": 8000, "cacheWrite": 400, "total": 9280,
                               "runs": 3, "sessions": 2}
    assert agent["byClass"]["issue"]["runs"] == 2 and agent["byClass"]["issue"]["total"] == 5800
    assert agent["byClass"]["pull-request"]["total"] == 3480
    assert list(agent["byRepo"]) == [REPO.lower()]
    assert agent["sessions"][0] == {"ref": f"{REPO.lower()}#1", "class": "issue", "runs": 2, "turns": 5,
                                    "toolCalls": 6, "total": 5800, "input": 50, "output": 500, "cacheRead": 5000,
                                    "cacheWrite": 250}
    commands = {c["shape"]: (c["count"], c["sessions"]) for c in agent["commands"]}
    assert commands["kubectl get hr -n <ns>"] == (3, 2)
    assert commands["gh issue view <n> --comments"] == (3, 2)
    assert commands["grep <v>"] == (1, 1)
    assert "kubectl get pods -A" not in commands  # the day before
    sequence = {tuple(s["tools"]): s["sessions"] for s in agent["sequences"]}
    assert sequence[("Bash(kubectl get)", "Read", "Bash(gh issue)")] == 2
    assert agent["largestOutputs"][0] == {"bytes": 20000, "tool": "Bash(gh issue)", "ref": f"{REPO.lower()}#2"}
    assert agent["largestOutputs"][1]["tool"] == "Bash(kubectl get)"
    # Counts, sizes and shapes only, never what a tool or the agent wrote
    assert SECRET not in json.dumps(agent)


def test_agent_activity_without_sessions(tmp_path):
    agent = agent_activity(str(tmp_path / "none"), NOW - 86400, NOW)
    assert agent["totals"]["total"] == 0 and agent["sessions"] == [] and agent["commands"] == []


# --- the comparison


def digest_with(commands, obs, total=100, counts=None, date="2026-12-21"):
    return {"date": date, "agent": {"totals": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0,
                                               "total": total, "runs": 1, "sessions": 1},
                                    "commands": [{"shape": s, "count": n, "sessions": 1} for s, n in commands],
                                    "sequences": []},
            "orchestrator": {"counts": counts or {}}, "observability": obs}


def test_compare_with_the_previous_digest():
    previous = digest_with([("a", 5), ("b", 2)], {"pvcUsage": {"rows": [["ns / data", 70.0], ["ns / old", 10.0]]}},
                           total=100, counts={"nudge": 3})
    today = digest_with([("a", 5), ("b", 7), ("c", 1)], {"pvcUsage": {"rows": [["ns / data", 85.5], ["ns / new", 5.0]]}},
                        total=250, counts={"nudge": 1, "rerun": 2}, date="2026-12-22")
    changes = compare(today, previous)
    assert changes["previous"] == "2026-12-21"
    assert changes["tokens"]["total"] == 150
    assert changes["newCommands"] == ["c"]
    assert changes["changedCommands"] == {"b": 5}
    assert changes["observability"]["pvcUsage"] == {"new": ["ns / new"], "changed": {"ns / data": 15.5},
                                                    "gone": ["ns / old"]}
    assert changes["orchestrator"] == {"nudge": -2, "rerun": 2}
    today["changes"] = changes
    text = markdown(today)
    assert "🆕 `c`" in text and "| `b` | 7 (+5) | 1 |" in text
    assert "`ns / data` 85.5 (+15.5)" in text and "gone since: `ns / old`" in text
    assert compare(today, None) == {"previous": None}


# --- the review, its issue and its schedule


def make_review(tmp_path, fake, dry=False, review=None, clock=None, newrelic=None):
    settings = {"enabled": True, **(review or {})}
    config = parse({"repositories": [{"repo": REPO, "namespace": "claude-example-repository"}], "dryRun": dry,
                    "dataDir": str(tmp_path / "data"), "dailyReview": settings})
    sessions = tmp_path / "data" / "sessions"
    sample_sessions(str(sessions))
    return DailyReview(config, lambda repo: fake.client(), str(sessions), classes, newrelic, clock or Clock(NOW))


def open_issues(fake, issues):
    fake.replace("GET", f"/repos/{REPO}/issues", issues)


def test_opens_the_daily_issue_with_the_digest_and_instructions(tmp_path):
    fake = FakeGitHub()
    open_issues(fake, [])
    review = make_review(tmp_path, fake, review={"maxIssues": 2})
    digest = review.run_if_due()
    assert digest["date"] == "2026-12-22"
    created = [(m, p, b) for m, p, b in fake.writes() if p == f"/repos/{REPO}/issues"]
    assert len(created) == 1
    body = created[0][2]
    assert created[0][2]["labels"] == ["daily-review", "model:sonnet"]
    assert body["title"] == "Orchestrator daily review, 2026-12-22"
    assert "at most 2 issues" in body["body"] and "raise-issue" in body["body"]
    assert "`kubectl get hr -n <ns>`" in body["body"]
    assert "<!-- claude-daily-review: 2026-12-22 -->" in body["body"]
    assert SECRET not in body["body"]
    # Then the agent's label, so the agent starts once, on the issue being opened
    assert ("POST", f"/repos/{REPO}/issues/999/labels", {"labels": ["claude"]}) in fake.writes()
    # Stored, and not run again today
    assert os.path.exists(tmp_path / "data" / "daily-review" / "2026-12-22.json")
    assert review.run_if_due() is None
    assert review.actions == ["open example/repository#999 2026-12-22"]


def test_reuses_the_open_daily_issue_and_nudges_it(tmp_path):
    fake = FakeGitHub()
    mine = dict(issue(41, "Orchestrator daily review, 2026-12-21"), user=user(ORCHESTRATOR, "Bot"))
    # A human's issue with the label isn't the review's
    open_issues(fake, [issue(40, "Something else"), mine])
    review = make_review(tmp_path, fake, review={"model": ""})
    review.run_if_due()
    writes = fake.writes()
    assert not any(p == f"/repos/{REPO}/issues" for _, p, _ in writes)
    patch = [b for m, p, b in writes if m == "PATCH" and p == f"/repos/{REPO}/issues/41"]
    assert patch and patch[0]["title"] == "Orchestrator daily review, 2026-12-22"
    nudge = [b["body"] for m, p, b in writes if p == f"/repos/{REPO}/issues/41/comments"]
    assert nudge and nudge[0].startswith("<!-- claude-orchestrator: nudge daily-review 2026-12-22 -->\n@claude, ")


def test_dry_run_logs_the_digest_and_opens_no_issue(tmp_path):
    fake = FakeGitHub()
    open_issues(fake, [])
    review = make_review(tmp_path, fake, review={"dryRun": True})
    review.run_if_due()
    assert fake.writes() == []
    assert review.actions == ["dry run 2026-12-22"]
    assert os.path.exists(tmp_path / "data" / "daily-review" / "2026-12-22.json")
    # The server's dryRun makes it one too
    fake2 = FakeGitHub()
    other = make_review(tmp_path / "2", fake2, dry=True)
    other.run_if_due()
    assert fake2.writes() == []


def test_retries_a_failed_issue_step_later_the_same_day(tmp_path):
    fake = FakeGitHub()
    clock = Clock(NOW)
    open_issues(fake, [])
    fake.on("POST", f"/repos/{REPO}/issues", {"message": "Server Error"}, status=502)
    review = make_review(tmp_path, fake, clock=clock)
    review.run_if_due()
    created = lambda: [b for m, p, b in fake.writes() if p == f"/repos/{REPO}/issues"]  # noqa: E731
    assert len(created()) == 1 and review.actions == []
    # Not again at once, but after RETRY_MINUTES, with the stored digest, not a new one
    clock.now = NOW + 60
    assert review.due() is None
    fake.replace("POST", f"/repos/{REPO}/issues", {"number": 77, "html_url": "x"}, status=201)
    clock.now = NOW + 31 * 60
    assert review.due() == "2026-12-22"
    digest = review.run_if_due()
    assert digest["until"] == "2026-12-22T06:00:00Z"
    assert len(created()) == 2 and review.actions == ["open example/repository#77 2026-12-22"]
    assert review.due() is None


def test_gives_up_on_the_issue_step_after_max_tries(tmp_path):
    fake = FakeGitHub()
    clock = Clock(NOW)
    open_issues(fake, [])
    fake.on("POST", f"/repos/{REPO}/issues", {"message": "Server Error"}, status=502)
    review = make_review(tmp_path, fake, clock=clock)
    for i in range(6):
        clock.now = NOW + i * 31 * 60
        review.run_if_due()
    assert len([p for m, p, b in fake.writes() if p == f"/repos/{REPO}/issues"]) == 4
    assert review.due() is None
    clock.now = NOW + 86400
    assert review.due() == "2026-12-23"


def test_without_a_github_app_it_stores_the_digest_and_doesnt_retry(tmp_path):
    fake = FakeGitHub()
    review = make_review(tmp_path, fake)
    review.client = None
    assert review.run_if_due()["date"] == "2026-12-22"
    assert os.path.exists(tmp_path / "data" / "daily-review" / "2026-12-22.json")
    assert review.due() is None


def test_due_at_the_configured_time_once_a_day(tmp_path):
    clock = Clock(NOW - 3600)  # 05:00
    fake = FakeGitHub()
    open_issues(fake, [])
    review = make_review(tmp_path, fake, review={"dryRun": True}, clock=clock)
    assert review.due() is None
    clock.now = NOW + 60
    assert review.due() == "2026-12-22"
    review.run_if_due()
    assert review.due() is None
    clock.now = NOW + 86400
    assert review.due() == "2026-12-23"


def test_compares_with_the_previous_stored_digest(tmp_path):
    fake = FakeGitHub()
    open_issues(fake, [])
    clock = Clock(NOW)
    review = make_review(tmp_path, fake, review={"dryRun": True}, clock=clock)
    first = review.run_if_due()
    assert first["changes"] == {"previous": None}
    clock.now = NOW + 86400
    second = review.run_if_due()
    assert second["changes"]["previous"] == "2026-12-22"
    # The sessions are a day older, so none is in the window
    assert second["changes"]["tokens"]["total"] == -first["agent"]["totals"]["total"]


def test_instructions_cap_the_issues():
    assert "Raise **at most 3 issues** from this review" in instructions("2026-12-22", 3, "daily-review")
    assert "Raise **at most 1 issue** from this review" in instructions("2026-12-22", 1, "daily-review")
    none = instructions("2026-12-22", 0, "daily-review")
    assert "Raise no issues today" in none and "at most" not in none
    text = instructions("2026-12-22", 3, "daily-review")
    for where in ("images/claude-orchestrator", "images/arc-runner", "CI check", "agent-policy.md",
                  "Search the open issues first", "gh issue close"):
        assert where in text


# --- the observability sweep


class FakeNerdGraph:
    def __init__(self, fail=()):
        self.queries = []
        self.fail = fail

    def __call__(self, url, headers, body):
        assert headers["API-Key"] == "nr-key"
        nrql = json.loads(body)["variables"]["nrql"]
        self.queries.append(nrql)
        if any(f in nrql for f in self.fail):
            return 200, json.dumps({"errors": [{"message": "bad query, key nr-key"}]}).encode()
        if "K8sVolumeSample" in nrql:
            rows = [{"facet": ["apps", "data-db-0"], "namespaceName": "apps", "pvcName": "data-db-0",
                     "max.fsUsedPercent": 91.234}]
        elif "uniqueCount" in nrql:
            rows = [{"facet": "ci", "uniqueCount.podName": 3}]
        else:
            rows = [{"facet": ["claude", "runner"], "count": 12}, {"facet": ["x", "y"], "count": 0}]
        return 200, json.dumps({"data": {"actor": {"account": {"nrql": {"results": rows}}}}}).encode()


def test_observability_sweep_narrowed_to_the_cluster():
    nerdgraph = FakeNerdGraph(fail=("NrAiIncident",))
    section = observability(NewRelic(8638414, "EU", "nr-key", nerdgraph), "my-cluster")
    assert set(section) == {"errorLogs", "containerRestarts", "oomKills", "pendingPods", "incidents", "pvcUsage"}
    assert section["pvcUsage"] == {"rows": [["apps / data-db-0", 91.23]]}
    assert section["pendingPods"] == {"rows": [["ci", 3.0]]}
    assert section["errorLogs"] == {"rows": [["claude / runner", 12.0]]}  # the zero row left out
    assert section["incidents"]["error"] == "bad query, key [redacted]"
    logs = [q for q in nerdgraph.queries if "FROM Log" in q][0]
    assert "cluster_name = 'my-cluster'" in logs and "message" not in logs
    assert all("clusterName = 'my-cluster'" in q for q in nerdgraph.queries if "K8s" in q)
    assert NewRelic(1, "EU", "k").url == "https://api.eu.newrelic.com/graphql"
    assert observability(None, "my-cluster") == {}


def test_the_review_runs_the_sweep_with_a_key(tmp_path):
    fake = FakeGitHub()
    open_issues(fake, [])
    review = make_review(tmp_path, fake, review={"dryRun": True, "newRelic": {"accountId": "1", "cluster": "c"}},
                         newrelic=NewRelic(1, "US", "nr-key", FakeNerdGraph()))
    digest = review.run_if_due()
    assert digest["observability"]["pvcUsage"]["rows"]
    assert "**pvcUsage**: `apps / data-db-0` 91.23" in markdown(digest)
    assert "Not run" not in markdown(digest)


def test_the_key_is_read_at_each_review_so_a_later_secret_is_used(tmp_path, monkeypatch):
    """The kind cluster's server started before its New Relic Secret synced, and, with the key an environment variable,
    ran without the sweep until a restart. The key is read from its mounted file at each review instead."""
    monkeypatch.delenv("NEW_RELIC_API_KEY", raising=False)
    key_file = tmp_path / "newrelic" / "new_relic_api_key"
    nerdgraph = FakeNerdGraph()

    def newrelic():
        key = read_key(str(key_file))
        return NewRelic(1, "US", key, nerdgraph) if key else None

    fake = FakeGitHub()
    open_issues(fake, [])
    clock = Clock(NOW)
    review = make_review(tmp_path, fake, review={"dryRun": True, "newRelic": {"accountId": "1", "cluster": "c"}},
                         clock=clock, newrelic=newrelic)
    first = review.run_if_due()
    assert first["observability"] == {} and nerdgraph.queries == []
    # The Secret syncs, and the kubelet writes its file into the mounted volume
    key_file.parent.mkdir()
    key_file.write_text("nr-key\n")
    clock.now = NOW + 86400
    second = review.run_if_due()
    assert second["observability"]["pvcUsage"]["rows"] and nerdgraph.queries


def test_read_key_prefers_the_file_then_the_environment(tmp_path, monkeypatch):
    monkeypatch.setenv("NEW_RELIC_API_KEY", "from-env")
    assert read_key(str(tmp_path / "missing")) == "from-env"
    empty = tmp_path / "empty"
    empty.write_text("  \n")
    assert read_key(str(empty)) == "from-env"
    full = tmp_path / "key"
    full.write_text("from-file\n")
    assert read_key(str(full)) == "from-file"
    assert read_key("") == "from-env"
    monkeypatch.delenv("NEW_RELIC_API_KEY")
    assert read_key(str(tmp_path / "missing")) == ""


def test_a_failing_client_factory_skips_only_the_sweep(tmp_path):
    fake = FakeGitHub()
    open_issues(fake, [])

    def broken():
        raise ValueError("bad account")

    review = make_review(tmp_path, fake, review={"dryRun": True}, newrelic=broken)
    digest = review.run_if_due()
    assert digest["observability"] == {} and digest["agent"]["totals"]["total"] > 0


# --- the server's events


def test_event_log_records_reads_and_prunes(tmp_path):
    clock = Clock(NOW)
    events = EventLog(str(tmp_path / "events.jsonl"), clock)
    events.record("nudge", what="conflict", ref="o/r#1", ignored={"not": "kept"})
    clock.now = NOW + 100
    events.record("cluster-action", action="restart", object="Deployment/apps/api", status=200)
    assert [e["kind"] for e in events.read(NOW - 1, NOW + 101)] == ["nudge", "cluster-action"]
    assert "ignored" not in events.read(NOW - 1, NOW + 1)[0]
    events.prune(NOW + 50)
    assert [e["kind"] for e in events.read(0, NOW + 1000)] == ["cluster-action"]


def test_the_orchestrator_records_nudges_and_give_ups(tmp_path):
    config = parse({"repositories": [{"repo": REPO, "namespace": "claude-example-repository"}], "dryRun": False})
    fake = FakeGitHub()
    orchestrator = Orchestrator(config, lambda repo: fake.client(), State(None), Clock(NOW), sleep=lambda s: None)
    orchestrator.recorder = EventLog(str(tmp_path / "events.jsonl"), Clock(NOW))
    gh = fake.client()
    orchestrator.comment(gh, REPO, 1, "nudge 12345", "answer the comment")
    orchestrator.comment(gh, REPO, 1, "nudge conflict aaa-bbb", "rebase")
    orchestrator.comment(gh, REPO, 1, "notice", "not recorded")
    orchestrator.comment(gh, REPO, 1, "approve-again abc", "approve again")
    orchestrator._act("rerun o/r's run 5, attempt 1 failure", lambda: None)
    events = orchestrator.recorder.read(0, NOW + 1)
    assert [(e["kind"], e.get("what")) for e in events] == [
        ("nudge", "comment"), ("nudge", "conflict"), ("approve-again", ""), ("rerun", "rerun o/r's run 5")]
    # Nothing in a dry run
    config.dry_run = True
    orchestrator.comment(gh, REPO, 1, "nudge 1", "x")
    assert len(orchestrator.recorder.read(0, NOW + 1)) == 4


# --- the scheduler's class


def scheduler_for(tmp_path, review, rules=None):
    path = tmp_path / "scheduler.json"
    path.write_text(json.dumps(rules or {}))
    config = parse({"repositories": [{"repo": REPO, "namespace": "claude-example-repository"}], "dryRun": False,
                    "schedulerFile": str(path), "dailyReview": review})
    return Scheduler(config, Activities(None), None)


def test_the_daily_review_class_is_below_issue(tmp_path):
    scheduler = scheduler_for(tmp_path, {"enabled": True})
    names = [(c["name"], c["priority"]) for c in scheduler.rules["classes"]]
    assert names == [("alert", 300), ("pull-request", 200), ("daily-review", 50), ("issue", 100)]
    review = {"labels": ["claude", "daily-review"], "pull": False}
    assert classify(scheduler.rules, review)["name"] == "daily-review"
    assert priority(scheduler.rules, review) == ("daily-review", 50)
    # Work already addressed goes first, but not the review, which only runs when there is room
    assert priority(scheduler.rules, dict(review, addressed=True)) == ("daily-review", 50)
    assert priority(scheduler.rules, {"labels": ["claude"], "addressed": False}) == ("issue", 100)
    assert priority(scheduler.rules, {"labels": ["claude"], "addressed": True}) == ("issue", 1100)


def test_the_daily_review_class_priority_and_rules(tmp_path):
    assert [c["priority"] for c in scheduler_for(tmp_path, {"enabled": True, "priority": 20}).rules["classes"]
            if c["name"] == "daily-review"] == [20]
    assert "daily-review" not in [c["name"] for c in scheduler_for(tmp_path, {}).rules["classes"]]
    own = {"classes": [{"name": "daily-review", "priority": 5, "match": {"labels": ["daily-review"]}},
                       {"name": "issue", "priority": 100, "match": {}}]}
    rules = scheduler_for(tmp_path, {"enabled": True}, own).rules
    assert [(c["name"], c["priority"]) for c in rules["classes"]] == [("daily-review", 5), ("issue", 100)]


# --- its configuration


def test_config_defaults_and_errors():
    config = parse({"repositories": [{"repo": REPO, "namespace": "claude-example-repository"}]})
    review = config.daily_review
    assert (review.enabled, review.time, review.max_issues, review.model, review.priority, review.dry_run) == \
        (False, "06:00", 3, "sonnet", 50, False)
    base = {"repositories": [{"repo": REPO, "namespace": "claude-example-repository"}]}
    for bad in ({"time": "6am"}, {"time": "24:00"}, {"maxIssues": -1}, {"maxIssues": True}, {"model": "Bad Name"},
                {"enabled": "yes"}, {"repo": "other/repo"}, {"typo": 1}, {"newRelic": {"region": "AP"}},
                {"newRelic": {"accountId": "abc"}}, {"newRelic": {"apiKey": "x"}}, {"priority": "low"}):
        with pytest.raises(ValueError):
            parse({**base, "dailyReview": bad})
    with pytest.raises(ValueError):
        parse({"repositories": [], "dailyReview": {"enabled": True}})
    eu = parse({**base, "dailyReview": {"newRelic": {"accountId": 8638414, "region": "eu", "cluster": "kind"}}})
    assert (eu.daily_review.newrelic_account, eu.daily_review.newrelic_region) == ("8638414", "EU")
