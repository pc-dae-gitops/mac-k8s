"""The scheduler, issue #204: its rules, order, the cluster's room, CI/CD holds, starting and following runs, joining
pull requests to their issues, notices and pause requests, against recorded GitHub responses and a fake Kubernetes
API."""

import json
import time

import pytest

from claude_orchestrator.activities import DISPATCHED, IDLE, PAUSING, QUEUED, RUNNING, Activities
from claude_orchestrator.config import parse
from claude_orchestrator.scheduler import Capacity, Scheduler, classify, parse_rules, pod_requests, quantity

from .fake import AGENT, ORCHESTRATOR, REPO, FakeGitHub, comment

NOW = 1_800_000_000.0
GI = 1024 ** 3
MI = 1024 ** 2


def iso(ts):
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(ts))


class FakeKube:
    def __init__(self, free_gi=8.0, pending=(), cpu="1500m"):
        self.free_gi = free_gi
        self.pending = list(pending)
        self.fail = False
        self.cpu = cpu  # n1's CPU use, of its 6 allocatable cores, None for no metrics-server

    def get(self, path, params=None):
        if self.fail:
            raise RuntimeError("forbidden")
        if path == "/api/v1/nodes":
            return {"items": [{"metadata": {"name": "n1"}, "spec": {},
                               "status": {"allocatable": {"memory": "16Gi", "cpu": "6"},
                                          "conditions": [{"type": "Ready", "status": "True"}]}}]}
        if path == "/apis/metrics.k8s.io/v1beta1/nodes":
            if self.cpu is None:
                raise RuntimeError("404 the server could not find the requested resource")
            return {"items": [{"metadata": {"name": "n1"}, "usage": {"cpu": self.cpu, "memory": "8Gi"}}]}
        used = f"{int((16 - self.free_gi) * 1024)}Mi"
        pods = [{"metadata": {"namespace": "x", "name": "busy"}, "spec": {"nodeName": "n1", "containers": [
            {"resources": {"requests": {"memory": used}}}]}, "status": {"phase": "Running"}}]
        for ns in self.pending:
            pods.append({"metadata": {"namespace": ns, "name": "p"}, "spec": {"containers": []},
                         "status": {"phase": "Pending"}})
        return {"items": pods}


def ev(eid, number=7, sender="human", name="issue_comment", t=None, received=NOW - 600):
    return {"id": eid, "event": name, "action": "created", "sender": sender, "objectId": int(eid.split(":")[1]),
            "url": f"https://github.com/{REPO}/issues/{number}#issuecomment-1", "number": number,
            "time": t or iso(received), "receivedAt": received, "runId": "1", "runAttempt": 1}


@pytest.fixture
def env(tmp_path):
    rules_file = tmp_path / "scheduler.json"
    rules_file.write_text(json.dumps({"tickSeconds": 15}))
    config = parse({"repositories": [{"repo": REPO, "namespace": "claude-example-repository"}], "dryRun": False,
                    "schedulerFile": str(rules_file)})
    fake = FakeGitHub()
    fake.on("GET", f"/repos/{REPO}", {"default_branch": "main"})
    fake.on("GET", f"/repos/{REPO}/actions/runs", {"workflow_runs": []})
    clock = [NOW]
    activities = Activities(str(tmp_path / "activities.json"), clock=lambda: clock[0])
    kube = FakeKube()
    merges = []
    scheduler = Scheduler(config, activities, lambda repo: fake.client(), kube=kube, merges=lambda: merges,
                          clock=lambda: clock[0])
    return scheduler, activities, fake, kube, clock, merges, rules_file


def queued(activities, number, events, labels=(), pull=False, addressed=False, since=NOW - 600, title="t"):
    key = f"{REPO}#{number}"
    a = activities.new(REPO, number)
    a.update(state=QUEUED, events=events, seen=[e["id"] for e in events], labels=list(labels), pull=pull,
             addressed=addressed, enriched=True, queuedSince=since, title=title)
    activities.activities[key] = a
    return key


def dispatches(fake):
    return [b["inputs"] for m, p, b in fake.writes() if p.endswith("/dispatches")]


# --- the rules


def test_the_defaults_put_alerts_before_pull_requests_before_issues():
    rules = parse_rules({})
    assert [c["name"] for c in rules["classes"]] == ["alert", "pull-request", "issue"]
    assert classify(rules, {"labels": ["alert", "claude"]})["name"] == "alert"
    assert classify(rules, {"pull": True})["name"] == "pull-request"
    assert classify(rules, {"labels": ["claude"]})["name"] == "issue"


@pytest.mark.parametrize("rules,message", [
    ({"maxRun": 2}, "unknown scheduler keys"),
    ({"maxRuns": -1}, "maxRuns"),
    ({"agentMemory": "lots"}, "quantity"),
    ({"classes": [{"name": "a", "priority": 1, "match": {"labels": ["x"]}}]}, "last class must match everything"),
    ({"classes": [{"name": "a", "priority": 1, "match": {"colour": "red"}}]}, "match may only have"),
    ({"classes": [{"name": "a", "priority": 1}, {"name": "a", "priority": 2}]}, "unique"),
    ({"pause": {"after": 3}}, "pause must be"),
    ({"tickSeconds": 1}, "tickSeconds"),
    ({"maxNodeCpu": "lots"}, "maxNodeCpu"),
    ({"maxNodeCpu": 70}, "maxNodeCpu"),
    ({"maxNodeCpu": "0%"}, "maxNodeCpu"),
    ({"maxNodeCpu": "150%"}, "maxNodeCpu"),
    ({"cpuCalmSeconds": -1}, "cpuCalmSeconds"),
    ({"agentCpu": "half"}, "quantity"),
])
def test_invalid_rules_are_refused(rules, message):
    with pytest.raises(ValueError, match=message):
        parse_rules(rules)


def test_rules_are_read_again_when_their_file_changes_and_bad_ones_are_ignored(env):
    scheduler, _, _, _, _, _, rules_file = env
    assert scheduler.rules["maxRuns"] == 2
    rules_file.write_text(json.dumps({"maxRuns": 5}))
    import os
    os.utime(rules_file, (NOW + 10, NOW + 10))
    scheduler.load_rules()
    assert scheduler.rules["maxRuns"] == 5
    rules_file.write_text(json.dumps({"maxRuns": "five"}))
    os.utime(rules_file, (NOW + 20, NOW + 20))
    scheduler.load_rules()
    assert scheduler.rules["maxRuns"] == 5


def test_quantities_and_pod_requests():
    assert quantity("1536Mi") == 1536 * MI and quantity("2Gi") == 2 * GI and quantity("500m") == 0.5
    pod = {"spec": {"containers": [{"resources": {"requests": {"memory": "512Mi"}}}],
                    "initContainers": [{"restartPolicy": "Always", "resources": {"requests": {"memory": "2Gi"}}},
                                       {"resources": {"requests": {"memory": "3Gi"}}}]}}
    assert pod_requests(pod)[0] == 3 * GI  # the largest init container is more than the containers and sidecar


# --- the order and the room


def test_work_already_addressed_goes_first_then_alerts_then_issues(env):
    scheduler, activities, fake, *_ = env
    scheduler.rules["maxRuns"] = 0
    queued(activities, 1, [ev("issue_comment:1", 1)], since=NOW - 3000)                  # a new issue, oldest
    queued(activities, 2, [ev("issue_comment:2", 2)], labels=["alert"], since=NOW - 900)  # a new alert
    queued(activities, 3, [ev("issue_comment:3", 3)], addressed=True, since=NOW - 60)     # an issue under way
    queued(activities, 4, [ev("issue_comment:4", 4)], labels=["alert"], addressed=True, since=NOW - 60)
    scheduler.capacity = Capacity(FakeKube(free_gi=16)).read(scheduler.rules)
    plan = scheduler.make_plan(activities.snapshot(), NOW)
    assert [p["key"].split("#")[1] for p in plan] == ["4", "3", "2", "1"]


def test_it_starts_as_many_as_the_clusters_memory_allows(env):
    scheduler, activities, fake, kube, *_ = env
    scheduler.rules["maxRuns"] = 0
    for n in (1, 2, 3, 4):
        queued(activities, n, [ev(f"issue_comment:{n}", n)], labels=["alert"], since=NOW - 100 * n)
    # 6Gi free, less 2.5Gi for CI/CD, is room for two 1.5Gi runs, not three
    kube.free_gi = 6
    scheduler.tick()
    assert [d["number"] for d in dispatches(fake)] == ["4", "3"]
    plan = {p["key"]: p for p in scheduler.plan}
    assert "not enough memory" in plan[f"{REPO}#2"]["why"]
    assert activities.activities[f"{REPO}#4"]["state"] == DISPATCHED
    # Started runs without a pod yet still count: nothing more starts on the next tick
    scheduler.tick()
    assert len(dispatches(fake)) == 2


def test_max_runs_and_a_class_limit_hold_the_rest(env):
    scheduler, activities, fake, *_ = env
    scheduler.rules["classes"][0]["maxRuns"] = 1
    for n in (1, 2):
        queued(activities, n, [ev(f"issue_comment:{n}", n)], labels=["alert"], since=NOW - 100 * n)
    queued(activities, 3, [ev("issue_comment:3", 3)])
    scheduler.tick()
    assert [d["number"] for d in dispatches(fake)] == ["2", "3"]
    plan = {p["key"]: p for p in scheduler.plan}
    assert "alert class has its most runs" in plan[f"{REPO}#1"]["why"]


def test_without_the_kubernetes_api_only_max_runs_limits(env):
    scheduler, activities, fake, kube, *_ = env
    kube.fail = True
    for n in (1, 2, 3):
        queued(activities, n, [ev(f"issue_comment:{n}", n)], since=NOW - 100 * n)
    scheduler.tick()
    assert len(dispatches(fake)) == 2 and not scheduler.capacity["known"]


# --- the nodes' CPU, issue #260


def test_cpu_rules_default_to_70_percent_and_can_be_turned_off():
    assert parse_rules({})["maxNodeCpu"] == "70%" and parse_rules({})["cpuCalmSeconds"] == 30
    assert parse_rules({})["agentCpu"] == "500m"
    assert parse_rules({"maxNodeCpu": "82.5%"})["maxNodeCpu"] == "82.5%"
    assert parse_rules({"maxNodeCpu": ""})["maxNodeCpu"] == ""


def test_capacity_reads_the_nodes_cpu_from_the_metrics_server():
    capacity = Capacity(FakeKube(cpu="4535123456n")).read(parse_rules({}))
    assert capacity["cpuKnown"] and capacity["cpuAllocatable"] == 6
    assert round(capacity["cpuPercent"]) == 76
    assert "CPU 76% used, 4.5 of 6 cores, new runs wait at 70% or above" in capacity["summary"]
    assert "memory free" in capacity["summary"]


def test_busy_node_cpu_holds_new_runs_with_the_reason(env):
    scheduler, activities, fake, kube, *_ = env
    kube.cpu = "4700m"  # 78% of 6 cores
    queued(activities, 1, [ev("issue_comment:1", 1)], labels=["alert"])
    scheduler.tick()
    assert dispatches(fake) == []
    assert scheduler.plan[0]["why"] == "node CPU busy: 78% used, new runs wait below 70%"
    assert activities.activities[f"{REPO}#1"]["state"] == QUEUED


def test_runs_start_once_the_cpu_has_stayed_below_the_limit(env):
    scheduler, activities, fake, kube, clock, *_ = env
    kube.cpu = "4500m"  # 75%
    queued(activities, 1, [ev("issue_comment:1", 1)])
    scheduler.tick()
    assert dispatches(fake) == []
    # A dip below 70% doesn't start it at once
    kube.cpu = "3000m"
    clock[0] += 15
    scheduler.tick()
    assert dispatches(fake) == []
    assert "below 70% since less than 30s" in scheduler.plan[0]["why"]
    # It starts once the CPU has stayed below for cpuCalmSeconds
    clock[0] += 15
    scheduler.tick()
    assert [d["number"] for d in dispatches(fake)] == ["1"]


def test_runs_starting_in_the_same_tick_count_their_cpu(env):
    scheduler, activities, fake, kube, *_ = env
    scheduler.rules["maxRuns"] = 0
    kube.cpu = "4140m"  # 69% of 6 cores: one starts, then 69% + 500m is 77%
    queued(activities, 1, [ev("issue_comment:1", 1)], since=NOW - 200)
    queued(activities, 2, [ev("issue_comment:2", 2)], since=NOW - 100)
    scheduler.tick()
    assert [d["number"] for d in dispatches(fake)] == ["1"]
    plan = {p["key"]: p for p in scheduler.plan}
    assert plan[f"{REPO}#2"]["why"] == ("node CPU busy: 69% used, 77% counting 500m for each run starting, new runs "
                                        "wait below 70%")
    # The started run, with no pod yet, still counts on the next tick
    scheduler.tick()
    assert len(dispatches(fake)) == 1


def test_several_runs_start_in_a_tick_when_the_cpu_has_room(env):
    scheduler, activities, fake, kube, *_ = env
    scheduler.rules["maxRuns"] = 0
    kube.cpu = "1500m"  # 25%, each starting run adds about 8%
    for n in (1, 2, 3):
        queued(activities, n, [ev(f"issue_comment:{n}", n)], since=NOW - 100 * n)
    kube.free_gi = 16
    scheduler.tick()
    assert len(dispatches(fake)) == 3


def test_a_node_without_metrics_yet_doesnt_open_the_gate():
    class TwoNodes(FakeKube):
        def get(self, path, params=None):
            if path == "/api/v1/nodes":
                return {"items": [{"metadata": {"name": n}, "spec": {},
                                   "status": {"allocatable": {"memory": "16Gi", "cpu": "6"},
                                              "conditions": [{"type": "Ready", "status": "True"}]}}
                                  for n in ("n1", "n2")]}
            return super().get(path, params)
    capacity = Capacity(TwoNodes(cpu="4800m")).read(parse_rules({}))
    assert capacity["cpuKnown"] and round(capacity["cpuPercent"]) == 80 and capacity["cpuMissing"] == ["n2"]
    assert "no metrics yet for n2" in capacity["summary"]


def test_cpu_below_the_limit_starts_runs_at_once(env):
    scheduler, activities, fake, kube, *_ = env
    kube.cpu = "3000m"  # 50%
    queued(activities, 1, [ev("issue_comment:1", 1)])
    scheduler.tick()
    assert [d["number"] for d in dispatches(fake)] == ["1"]


def test_without_cpu_metrics_cpu_holds_nothing_back(env):
    scheduler, activities, fake, kube, *_ = env
    kube.cpu = None
    queued(activities, 1, [ev("issue_comment:1", 1)])
    scheduler.tick()
    assert [d["number"] for d in dispatches(fake)] == ["1"]
    assert scheduler.capacity["known"] and not scheduler.capacity["cpuKnown"]
    assert "CPU unknown" in scheduler.capacity["summary"]


def test_no_cpu_limit_when_max_node_cpu_is_empty(env):
    scheduler, activities, fake, kube, *_ = env
    scheduler.rules["maxNodeCpu"] = ""
    kube.cpu = "6000m"
    queued(activities, 1, [ev("issue_comment:1", 1)])
    scheduler.tick()
    assert [d["number"] for d in dispatches(fake)] == ["1"]


def test_busy_cpu_doesnt_stop_runs_already_going(env):
    scheduler, activities, fake, kube, *_ = env
    key = queued(activities, 1, [ev("issue_comment:1", 1)])
    scheduler.tick()
    assert activities.activities[key]["state"] == DISPATCHED
    kube.cpu = "5500m"
    scheduler.tick()
    assert activities.activities[key]["state"] == DISPATCHED
    assert fake.writes() and not [p for m, p, b in fake.writes() if "cancel" in p]


# --- CI/CD first


def test_pending_ci_pods_hold_every_new_run(env):
    scheduler, activities, fake, kube, *_ = env
    kube.pending = ["cd-example-repository"]
    queued(activities, 1, [ev("issue_comment:1", 1)], labels=["alert"])
    scheduler.tick()
    assert dispatches(fake) == []
    assert "CI/CD runner pods are waiting" in scheduler.plan[0]["why"]


def test_a_queued_ci_job_on_the_clusters_runners_holds_new_runs(env):
    scheduler, activities, fake, *_ = env
    fake.replace("GET", f"/repos/{REPO}/actions/runs", {"workflow_runs": [
        {"id": 5, "name": "CD", "path": ".github/workflows/cd.yaml", "html_url": "https://x/5"},
        {"id": 6, "name": "Claude agent", "path": ".github/workflows/claude.yaml", "html_url": "https://x/6"}]})
    fake.on("GET", f"/repos/{REPO}/actions/runs/5/jobs", {"jobs": [
        {"name": "publish", "status": "queued", "labels": ["cd-example-repository"], "created_at": iso(NOW - 300)}]})
    fake.on("GET", f"/repos/{REPO}/actions/runs/6/jobs", {"jobs": [
        {"name": "agent", "status": "queued", "labels": ["claude-example"], "created_at": iso(NOW - 300)}]})
    queued(activities, 1, [ev("issue_comment:1", 1)])
    scheduler.tick()
    assert dispatches(fake) == [] and "CD job publish has been waiting" in scheduler.plan[0]["why"]
    # A job on GitHub's hosted runners, or only just queued, doesn't hold it
    fake.replace("GET", f"/repos/{REPO}/actions/runs/5/jobs", {"jobs": [
        {"name": "lint", "status": "queued", "labels": ["ubuntu-latest"], "created_at": iso(NOW - 300)},
        {"name": "test", "status": "queued", "labels": ["arc-runners"], "created_at": iso(NOW - 10)}]})
    scheduler.tick()
    assert len(dispatches(fake)) == 1


def test_a_merge_holds_new_runs_until_its_runs_start(env):
    scheduler, activities, fake, _, clock, merges, _ = env
    merges.append({"repo": REPO, "number": 9, "phase": "watch", "merged_at": NOW - 60, "settled": False})
    queued(activities, 1, [ev("issue_comment:1", 1)])
    scheduler.tick()
    assert dispatches(fake) == [] and "was merged at" in scheduler.plan[0]["why"]
    clock[0] = NOW + 11 * 60
    scheduler.tick()
    assert len(dispatches(fake)) == 1


# --- starting and following runs


def test_a_dispatch_names_the_event_and_follows_its_run(env):
    scheduler, activities, fake, _, clock, *_ = env
    key = queued(activities, 7, [ev("issue_comment:101", 7)])
    fake.on("POST", f"/repos/{REPO}/actions/workflows/claude.yaml/dispatches",
            {"workflow_run_id": 555, "html_url": "https://github.com/x/runs/555"})
    scheduler.tick()
    (sent,) = [b for m, p, b in fake.writes() if p.endswith("/dispatches")]
    assert sent["ref"] == "main" and sent["return_run_details"] is True
    assert sent["inputs"] == {"event": "issue_comment", "action": "created", "number": "7", "object-id": "101",
                              "sender": "human", "activity": key}
    a = activities.activities[key]
    assert a["state"] == DISPATCHED and a["runs"][-1]["id"] == 555 and a["addressed"]
    fake.on("GET", f"/repos/{REPO}/actions/runs/555", {"id": 555, "status": "in_progress"})
    scheduler.tick()
    assert activities.activities[key]["state"] == RUNNING
    # The run finishes, having handled the comment: the activity is idle
    fake.replace("GET", f"/repos/{REPO}/actions/runs/555", {"id": 555, "status": "completed", "conclusion": "success"})
    fake.on("GET", f"/repos/{REPO}/issues/7/comments", [
        comment(1, AGENT, iso(NOW), f"<!-- claude-agent-status run=555 handled-through={iso(NOW + 5)} -->\ndone")])
    clock[0] = NOW + 60
    scheduler.tick()
    a = activities.activities[key]
    assert a["state"] == IDLE and a["events"] == [] and a["runs"][-1]["conclusion"] == "success"


def test_a_comment_the_run_didnt_handle_queues_it_again(env):
    scheduler, activities, fake, _, clock, *_ = env
    key = queued(activities, 7, [ev("issue_comment:101", 7), ev("issue_comment:102", 7, t=iso(NOW + 100))])
    fake.on("POST", f"/repos/{REPO}/actions/workflows/claude.yaml/dispatches", {"workflow_run_id": 555})
    scheduler.tick()
    fake.on("GET", f"/repos/{REPO}/actions/runs/555", {"id": 555, "status": "completed", "conclusion": "success"})
    fake.on("GET", f"/repos/{REPO}/issues/7/comments", [
        comment(1, AGENT, iso(NOW), f"<!-- claude-agent-status run=555 handled-through={iso(NOW + 5)} -->")])
    scheduler.tick()
    # The second comment came after the run's handled-through: it is started for that next
    a = activities.activities[key]
    assert [e["id"] for e in a["events"]] == ["issue_comment:102"]
    assert a["state"] in (QUEUED, DISPATCHED)
    assert dispatches(fake)[-1]["object-id"] == "102"


def test_a_run_dispatched_without_its_id_is_found(env):
    scheduler, activities, fake, *_ = env
    key = queued(activities, 7, [ev("issue_comment:101", 7)])
    fake.on("POST", f"/repos/{REPO}/actions/workflows/claude.yaml/dispatches", None, status=204)
    scheduler.tick()
    assert activities.activities[key]["runs"][-1]["id"] is None
    fake.on("GET", f"/repos/{REPO}/actions/workflows/claude.yaml/runs", {"workflow_runs": [
        {"id": 41, "created_at": iso(NOW - 3600), "html_url": "old"},
        {"id": 42, "created_at": iso(NOW + 2), "html_url": "https://x/42"}]})
    fake.on("GET", f"/repos/{REPO}/actions/runs/42", {"id": 42, "status": "queued"})
    scheduler.tick()
    assert activities.activities[key]["runs"][-1]["id"] == 42


def test_an_event_whose_runs_keep_failing_is_dropped_with_a_notice(env):
    scheduler, activities, fake, _, clock, *_ = env
    key = queued(activities, 7, [ev("issue_comment:101", 7)])
    fake.on("POST", f"/repos/{REPO}/actions/workflows/claude.yaml/dispatches", {"workflow_run_id": 1})
    fake.on("GET", f"/repos/{REPO}/actions/runs/1", {"id": 1, "status": "completed", "conclusion": "failure"})
    fake.on("GET", f"/repos/{REPO}/issues/7/comments", [])
    for _ in range(4):
        scheduler.tick()
    assert len(dispatches(fake)) == 2
    assert activities.activities[key]["state"] == IDLE
    assert any("didn't finish" in c for c in fake.comments())


def test_a_pull_request_that_closes_an_issue_joins_its_activity(env):
    scheduler, activities, fake, *_ = env
    activities.add(REPO, 9, ev("issue_comment:201", 9))
    fake.on("GET", f"/repos/{REPO}/issues/9", {"number": 9, "title": "Fix", "labels": [], "pull_request": {},
                                                "user": {"login": AGENT}, "body": "Closes #7"})
    fake.on("GET", f"/repos/{REPO}/issues/7", {"number": 7, "title": "Bug", "labels": [{"name": "alert"}],
                                                "user": {"login": "human"}, "body": ""})
    fake.on("POST", "/graphql", {"data": {"repository": {"pullRequest": {"closingIssuesReferences": {
        "nodes": [{"number": 7, "repository": {"nameWithOwner": REPO}}]}}}}})
    scheduler.rules["maxRuns"] = 0
    scheduler.capacity_reader = None
    scheduler.tick()
    scheduler.tick()
    a = activities.activities[f"{REPO}#7"]
    assert a["members"] == [7, 9] and a["addressed"] and a["labels"] == ["alert"]
    assert dispatches(fake)[0]["number"] == "9" and dispatches(fake)[0]["activity"] == f"{REPO}#7"


# --- notices and pauses


def test_a_waiting_activity_gets_one_notice_edited_as_it_moves(env):
    scheduler, activities, fake, kube, clock, *_ = env
    kube.pending = ["arc-example-repository-runners"]
    key = queued(activities, 7, [ev("issue_comment:101", 7)], since=NOW - 600)
    scheduler.tick()
    scheduler.tick()
    posted = [b["body"] for m, p, b in fake.writes() if m == "POST" and p.endswith("/issues/7/comments")]
    assert len(posted) == 1 and posted[0].startswith("<!-- claude-orchestrator: queue -->")
    assert "number 1 of 1" in posted[0] and "CI/CD runner pods" in posted[0]
    kube.pending = []
    fake.on("POST", f"/repos/{REPO}/actions/workflows/claude.yaml/dispatches", {"workflow_run_id": 3,
                                                                                "html_url": "https://x/3"})
    scheduler.tick()
    edits = [b["body"] for m, p, b in fake.writes() if m == "PATCH"]
    assert edits and "started the Claude agent" in edits[-1] and "https://x/3" in edits[-1]
    assert activities.activities[key]["notice"]["id"] == 999


def test_a_lower_priority_run_is_asked_to_pause_as_a_last_resort(env):
    scheduler, activities, fake, kube, clock, *_ = env
    scheduler.rules["maxRuns"] = 1
    running = queued(activities, 3, [], title="docs")
    activities.update(running, lambda a: a.update(state=RUNNING, runs=[
        {"id": 77, "url": "https://x/77", "dispatchedAt": NOW - 3600, "startedAt": NOW - 3600, "number": 3,
         "event": "issue_comment:9"}]))
    fake.on("GET", f"/repos/{REPO}/actions/runs/77", {"id": 77, "status": "in_progress"})
    queued(activities, 5, [ev("issue_comment:5", 5)], labels=["alert"], since=NOW - 10 * 60)
    scheduler.tick()
    assert not [c for c in fake.comments() if "pause" in c]  # it hasn't waited long enough yet
    clock[0] = NOW + 25 * 60
    scheduler.tick()
    pauses = [c for c in fake.comments() if c.startswith("<!-- claude-orchestrator: pause -->")]
    assert len(pauses) == 1 and "@claude" not in pauses[0] and "isn't cancelled" in pauses[0]
    assert activities.activities[running]["state"] == PAUSING
    scheduler.tick()
    assert len([c for c in fake.comments() if c.startswith("<!-- claude-orchestrator: pause")]) == 1
    # It pauses: queued again with a resume event, after the alert
    fake.replace("GET", f"/repos/{REPO}/actions/runs/77", {"id": 77, "status": "completed", "conclusion": "success"})
    fake.on("GET", f"/repos/{REPO}/issues/3/comments", [])
    fake.on("POST", f"/repos/{REPO}/actions/workflows/claude.yaml/dispatches", {"workflow_run_id": 78})
    scheduler.tick()
    a = activities.activities[running]
    assert [e["event"] for e in a["events"]] == ["resume"] and a["pause"] is None
    assert dispatches(fake)[0]["number"] == "5"


def test_it_never_pauses_for_a_ci_hold(env):
    scheduler, activities, fake, kube, clock, *_ = env
    kube.pending = ["cd-example-repository"]
    running = queued(activities, 3, [])
    activities.update(running, lambda a: a.update(state=RUNNING, runs=[
        {"id": 77, "dispatchedAt": NOW - 7200, "startedAt": NOW - 7200, "number": 3, "event": "x:1"}]))
    fake.on("GET", f"/repos/{REPO}/actions/runs/77", {"id": 77, "status": "in_progress"})
    queued(activities, 5, [ev("issue_comment:5", 5)], labels=["alert"], since=NOW - 7200)
    scheduler.tick()
    assert not [c for c in fake.comments() if "pause" in c]


def test_it_starts_nothing_in_a_dry_run(env):
    scheduler, activities, fake, *_ = env
    scheduler.config.dry_run = True
    queued(activities, 7, [ev("issue_comment:101", 7)])
    scheduler.tick()
    assert dispatches(fake) == [] and not scheduler.dispatching()


def test_the_status_view(env):
    scheduler, activities, fake, kube, *_ = env
    kube.pending = ["cd-x"]
    queued(activities, 7, [ev("issue_comment:101", 7)], labels=["alert"], title="Disk full")
    scheduler.tick()
    view = scheduler.status()
    (a,) = view["activities"]
    assert a["class"] == "alert" and a["position"] == 1 and a["title"] == "Disk full" and "held" in a["why"]
    assert view["holds"] and view["capacity"]["known"]
    assert "Disk full" in scheduler.status_text() and "Hold:" in scheduler.status_text()


def test_its_comments_never_start_the_agent(env):
    scheduler, *_ = env
    assert "@claude" not in scheduler.safe("ask @claude")
    assert ORCHESTRATOR.endswith("[bot]")


# --- one run per alert, issue #274


def alert_issue(fake, number, state="closed", key="key-0123456789abcdef"):
    fake.on("GET", f"/repos/{REPO}/issues/{number}", {
        "number": number, "state": state, "title": "Alert KubeNodeMemoryHigh", "labels": [{"name": "alert"}],
        "user": {"login": AGENT}, "body": f"An alert\n<!-- alert-fingerprint: f{number} -->\n<!-- alert-key: {key} -->"})


def alert_queued(activities, number, key="key-0123456789abcdef", since=NOW - 600, events=None):
    k = queued(activities, number, events or [ev(f"issues:{number}", number, sender=AGENT, name="issues")],
               labels=["alert", "claude"], since=since)
    activities.activities[k]["alertKey"] = key
    return k


def test_two_queued_runs_for_the_same_alert_both_closed_lead_to_one_run(env):
    scheduler, activities, fake, *_ = env
    scheduler.capacity_reader = None
    first = alert_queued(activities, 596, since=NOW - 900)
    second = alert_queued(activities, 597, since=NOW - 600)
    alert_issue(fake, 596)
    alert_issue(fake, 597)
    fake.on("POST", f"/repos/{REPO}/actions/workflows/claude.yaml/dispatches", {"workflow_run_id": 3})
    scheduler.tick()
    scheduler.tick()
    assert [d["number"] for d in dispatches(fake)] == ["597"]
    a = activities.activities[first]
    assert a["state"] == IDLE and a["events"] == [] and a["foldedInto"] == second
    assert activities.activities[second]["state"] == DISPATCHED
    said = [c for c in fake.comments() if c.startswith("<!-- claude-orchestrator: folded -->")]
    assert len(said) == 1 and "#597" in said[0] and "key-0123456789abcdef" in said[0]


def test_a_closed_alert_issue_folds_into_a_run_going_for_the_same_alert(env):
    scheduler, activities, fake, *_ = env
    scheduler.capacity_reader = None
    going = alert_queued(activities, 596)
    activities.activities[going].update(state=RUNNING, runs=[{"id": 3, "dispatchedAt": NOW - 60, "event": "x"}])
    fake.on("GET", f"/repos/{REPO}/actions/runs/3", {"id": 3, "status": "in_progress"})
    later = alert_queued(activities, 598)
    activities.activities[later]["notice"] = {"id": 55, "number": 598, "text": "queued"}
    alert_issue(fake, 598)
    scheduler.tick()
    assert dispatches(fake) == []
    assert activities.activities[later]["state"] == IDLE and "notice" not in activities.activities[later]
    # Its queue notice is edited, so the alert workflow no longer counts a run as queued on it
    edits = [(p, b["body"]) for m, p, b in fake.writes() if m == "PATCH"]
    assert edits == [(f"/repos/{REPO}/issues/comments/55", edits[0][1])]
    assert edits[0][1].startswith("<!-- claude-orchestrator: folded -->") and "its run is going" in edits[0][1]


@pytest.mark.parametrize("case", ["open", "other key", "alone", "human comment", "not an alert"])
def test_an_alert_run_is_started_when_it_shouldnt_fold(env, case):
    scheduler, activities, fake, *_ = env
    scheduler.capacity_reader = None
    alert_queued(activities, 596, key="key-aaaaaaaaaaaaaaaa" if case == "other key" else "key-0123456789abcdef",
                 since=NOW - 60)
    scheduler.rules["maxRuns"] = 1
    events = [ev("issue_comment:11", 598)] if case == "human comment" else None
    k = alert_queued(activities, 598, since=NOW - 900, events=events)
    if case == "alone":
        del activities.activities[f"{REPO}#596"]
    if case == "not an alert":
        activities.activities[k]["labels"] = ["claude"]
        scheduler.rules["maxRuns"] = 2
    alert_issue(fake, 598, state="open" if case == "open" else "closed")
    fake.on("POST", f"/repos/{REPO}/actions/workflows/claude.yaml/dispatches", {"workflow_run_id": 3})
    scheduler.tick()
    assert "598" in [d["number"] for d in dispatches(fake)]
    assert activities.activities[k].get("foldedInto") is None
    assert not [c for c in fake.comments() if "folded" in c]


def test_enrich_records_the_alert_key(env):
    scheduler, activities, fake, *_ = env
    scheduler.rules["maxRuns"] = 0
    scheduler.capacity_reader = None
    activities.add(REPO, 600, ev("issues:600", 600, sender=AGENT, name="issues"))
    alert_issue(fake, 600, state="open")
    scheduler.tick()
    assert activities.activities[f"{REPO}#600"]["alertKey"] == "key-0123456789abcdef"
