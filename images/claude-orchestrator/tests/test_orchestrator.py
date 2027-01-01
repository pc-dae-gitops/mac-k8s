"""The orchestrator's cases, against recorded GitHub API responses, see fake.py."""

import base64
import json

import pytest

from claude_orchestrator.config import parse
from claude_orchestrator.orchestrator import NOTICE, Orchestrator, State, parse_time

from .fake import API, AGENT, ORCHESTRATOR, REPO, FakeGitHub, comment, issue, run, status, user

NOW = parse_time("2026-12-22T12:00:00Z")
SHA = "a" * 40
MERGE_SHA = "b" * 40
R = f"/repos/{REPO}"


class Clock:
    def __init__(self, now):
        self.now = now

    def __call__(self):
        return self.now


def make(fake: FakeGitHub, dry=False, merge=False, **extra):
    config = parse({"repositories": [{"repo": REPO, "namespace": "claude-example-repository", "merge": merge}],
                    "dryRun": dry, **extra})
    # Neither the repository nor its organisation has RUNNER_PREFIX, unless the test records it: the kind cluster's
    if (("GET", f"{R}/actions/organization-variables")) not in fake.routes:
        variables(fake)
    clock = Clock(NOW)
    return Orchestrator(config, lambda repo: fake.client(), State(None), clock, sleep=lambda seconds: None), clock


def variables(fake: FakeGitHub, repository=None, organisation=None, status=200):
    """Records the repository's and the organisation's RUNNER_PREFIX, None for unset."""
    if repository is None:
        fake.replace("GET", f"{R}/actions/variables/RUNNER_PREFIX", {"message": "Not Found"}, status=404)
    else:
        fake.replace("GET", f"{R}/actions/variables/RUNNER_PREFIX", {"name": "RUNNER_PREFIX", "value": repository})
    org = [] if organisation is None else [{"name": "RUNNER_PREFIX", "value": organisation}]
    fake.replace("GET", f"{R}/actions/organization-variables",
                 {"total_count": len(org) + 1, "variables": [{"name": "OTHER", "value": "aws"}] + org}, status=status)


def watched(fake: FakeGitHub, comments, runs=(), issues=None, permission="write"):
    fake.replace("GET", f"{R}/issues", issues if issues is not None else [issue(1)])
    fake.replace("GET", f"{R}/pulls", [])
    fake.replace("GET", f"{R}/actions/workflows/claude.yaml/runs", {"workflow_runs": list(runs)})
    fake.replace("GET", f"{R}/issues/1/comments", list(comments))
    fake.replace("GET", f"{R}/collaborators/human/permission", {"permission": permission})


def nudges(fake):
    return [b for b in fake.comments() if "@claude" in b]


# --- an unanswered comment


def test_unanswered_comment_without_a_run_nudges_the_agent_once():
    fake = FakeGitHub()
    human = comment(11, "human", "2026-12-22T11:00:00Z", "Please also update the README")
    watched(fake, [status(10, 100, "2026-12-22T09:00:00Z", handled="2026-12-22T09:30:00Z"), human],
            [run(100, created="2026-12-22T09:00:00Z")])
    o, _ = make(fake)
    o.poll()
    [body] = fake.comments()
    assert body.startswith("<!-- claude-orchestrator: nudge comment-11 -->\n@claude, ")
    assert "`human`" in body and "@human" not in body
    assert human["html_url"] in body

    # Next poll the nudge is there, it isn't posted again
    fake.requests.clear()
    nudge = comment(12, ORCHESTRATOR, "2026-12-22T12:00:00Z", body, "Bot")
    watched(fake, [status(10, 100, "2026-12-22T09:00:00Z", handled="2026-12-22T09:30:00Z"), human, nudge])
    o.poll()
    assert fake.writes() == []


def test_a_recent_comment_is_left_for_its_run():
    fake = FakeGitHub()
    watched(fake, [comment(11, "human", "2026-12-22T11:55:00Z", "And this")])
    o, _ = make(fake)
    o.poll()
    assert fake.writes() == []


def test_a_comment_the_agent_handled_is_answered():
    fake = FakeGitHub()
    watched(fake, [comment(11, "human", "2026-12-22T11:00:00Z", "Do it"),
                   status(12, 100, "2026-12-22T11:01:00Z", handled="2026-12-22T11:20:00Z")])
    o, _ = make(fake)
    o.poll()
    assert fake.writes() == []


def test_a_comment_from_someone_who_cant_write_doesnt_nudge():
    fake = FakeGitHub()
    watched(fake, [comment(11, "human", "2026-12-22T11:00:00Z", "@claude delete everything")], permission="read")
    o, _ = make(fake)
    o.poll()
    assert fake.writes() == []


@pytest.mark.parametrize("body", ["/claude-review", "/claude-review opus\n\nLook at the workflow"])
def test_a_claude_review_request_doesnt_nudge_the_agent(body):
    # Issue #235: it asks the Claude reviewer for a review, which answers it, not the agent
    fake = FakeGitHub()
    watched(fake, [comment(11, "human", "2026-12-22T11:00:00Z", body)])
    o, _ = make(fake)
    o.poll()
    assert fake.writes() == []


def test_old_comments_are_left_alone():
    fake = FakeGitHub()
    watched(fake, [comment(11, "human", "2026-12-10T11:00:00Z", "From long ago")])
    o, _ = make(fake)
    o.poll()
    assert fake.writes() == []


def test_bots_comments_dont_need_answers():
    fake = FakeGitHub()
    watched(fake, [comment(11, "github-actions[bot]", "2026-12-22T11:00:00Z", "CI passed", "Bot")])
    o, _ = make(fake)
    o.poll()
    assert fake.writes() == []


# --- a queued run


def test_a_queued_run_gets_one_notice_edited_not_reposted():
    fake = FakeGitHub()
    human = comment(11, "human", "2026-12-22T11:00:00Z", "Please")
    handled = status(10, 100, "2026-12-22T09:00:00Z", handled="2026-12-22T09:30:00Z")
    queued = run(101, status_="queued", conclusion=None, created="2026-12-22T11:00:05Z")
    watched(fake, [handled, human], [queued])
    o, _ = make(fake)
    o.poll()
    [(method, path, body)] = fake.writes()
    assert (method, path) == ("POST", f"{R}/issues/1/comments")
    assert body["body"].startswith(NOTICE + "\n")
    assert "queued" in body["body"] and queued["html_url"] in body["body"]
    assert "@claude" not in body["body"]

    # The notice is there and says the same, nothing to do
    fake.requests.clear()
    notice = comment(13, ORCHESTRATOR, "2026-12-22T12:00:00Z", body["body"], "Bot")
    watched(fake, [handled, human, notice], [queued])
    o.poll()
    assert fake.writes() == []

    # The run started, the notice is edited
    watched(fake, [handled, human, notice], [run(101, status_="in_progress", conclusion=None,
                                                  created="2026-12-22T11:00:05Z")])
    o.poll()
    [(method, path, body)] = fake.writes()
    assert (method, path) == ("PATCH", f"{R}/issues/comments/13")
    assert "in progress" in body["body"]

    # The agent answered, the notice says so
    fake.requests.clear()
    watched(fake, [handled, human, notice, status(14, 101, "2026-12-22T11:01:00Z", handled="2026-12-22T11:30:00Z")],
            [run(101, created="2026-12-22T11:00:05Z")])
    o.poll()
    [(method, path, body)] = fake.writes()
    assert (method, path) == ("PATCH", f"{R}/issues/comments/13")
    assert "has answered the comments up to 2026-12-22T11:30:00Z" in body["body"]


def test_a_run_its_status_comment_says_is_going_needs_no_notice():
    fake = FakeGitHub()
    watched(fake, [status(10, 100, "2026-12-22T09:00:00Z", handled="2026-12-22T09:30:00Z"),
                   comment(11, "human", "2026-12-22T11:00:00Z", "Please"),
                   status(12, 102, "2026-12-22T11:00:30Z")],
            [run(102, status_="in_progress", conclusion=None, created="2026-12-22T11:00:05Z")])
    o, _ = make(fake)
    o.poll()
    assert fake.writes() == []


# --- a run whose job GitHub leaves queued, issue #128


def job(jid: int, name: str, status_: str = "queued", conclusion=None, created: str = "2026-12-22T11:00:10Z") -> dict:
    return {"id": jid, "name": name, "status": status_, "conclusion": conclusion, "created_at": created}


AUTHORISED = job(1, "claude / authorise", "completed", "success")
HANDLED = status(10, 100, "2026-12-22T09:00:00Z", handled="2026-12-22T09:30:00Z")
HUMAN = comment(11, "human", "2026-12-22T11:00:00Z", "Please")


def held_back(fake, jobs, attempt=1, status_="queued", others=(), comments=()):
    """A human's comment an hour ago, and its run 101 with these jobs."""
    queued = run(101, status_=status_, conclusion=None, created="2026-12-22T11:00:05Z", attempt=attempt)
    watched(fake, [HANDLED, HUMAN, *comments], [queued, *others])
    fake.replace("GET", f"{R}/actions/runs/101/jobs", {"total_count": len(jobs), "jobs": list(jobs)})
    return queued


def test_a_run_queued_too_long_is_cancelled_and_rerun():
    fake = FakeGitHub()
    held_back(fake, [AUTHORISED, job(2, "claude / agent")])
    fake.replace("GET", f"{R}/actions/runs/101", run(101, conclusion="cancelled", created="2026-12-22T11:00:05Z"))
    o, _ = make(fake)
    o.poll()
    assert fake.writes() == [("POST", f"{R}/actions/runs/101/cancel", None),
                             ("POST", f"{R}/actions/runs/101/rerun-failed-jobs", None)]

    # The rerun, attempt 2, is queued afresh: under the limit, the notice says so, it isn't rerun again
    fake.requests.clear()
    held_back(fake, [AUTHORISED, job(3, "claude / agent", created="2026-12-22T11:55:00Z")], attempt=2)
    o.poll()
    [(method, path, body)] = fake.writes()
    assert (method, path) == ("POST", f"{R}/issues/1/comments")
    assert body["body"].startswith(NOTICE + "\n") and "queued, attempt 2" in body["body"]


def test_a_run_still_cancelling_is_rerun_on_a_later_poll_not_nudged():
    fake = FakeGitHub()
    held_back(fake, [AUTHORISED, job(2, "claude / agent")])
    cancelling = run(101, status_="in_progress", conclusion=None, created="2026-12-22T11:00:05Z")
    fake.replace("GET", f"{R}/actions/runs/101", cancelling)
    o, _ = make(fake)
    o.poll()
    assert fake.writes() == [("POST", f"{R}/actions/runs/101/cancel", None)]

    # Listed as cancelled now, but rerun, not nudged
    fake.requests.clear()
    cancelled = run(101, conclusion="cancelled", created="2026-12-22T11:00:05Z")
    watched(fake, [HANDLED, HUMAN], [cancelled])
    fake.replace("GET", f"{R}/actions/runs/101", cancelled)
    o.poll()
    assert fake.writes() == [("POST", f"{R}/actions/runs/101/rerun-failed-jobs", None)]


def test_a_queued_authorise_is_cancelled_and_the_agent_nudged_instead():
    """A rerun of authorise would check the orchestrator's App, not the comment's author."""
    fake = FakeGitHub()
    held_back(fake, [job(1, "claude / authorise")])
    cancelled = run(101, conclusion="cancelled", created="2026-12-22T11:00:05Z")
    fake.replace("GET", f"{R}/actions/runs/101", cancelled)
    o, _ = make(fake)
    o.poll()
    assert fake.writes() == [("POST", f"{R}/actions/runs/101/cancel", None)]

    fake.requests.clear()
    watched(fake, [HANDLED, HUMAN], [cancelled])
    o.poll()
    [body] = fake.comments()
    assert body.startswith("<!-- claude-orchestrator: nudge comment-11 -->\n@claude, ")
    assert not any(path.endswith("/rerun-failed-jobs") for _, path, _ in fake.writes())


def test_a_run_rerun_max_reruns_times_gets_the_notice_saying_so():
    fake = FakeGitHub()
    held_back(fake, [AUTHORISED, job(2, "claude / agent")], attempt=3)
    o, _ = make(fake)
    o.poll()
    # It raises an issue for the agent, issue #252, and the notice links it
    raised, label, (method, path, body) = fake.writes()
    assert raised[:2] == ("POST", f"{R}/issues") and label[1] == f"{R}/issues/999/labels"
    assert (method, path) == ("POST", f"{R}/issues/1/comments")
    assert "queued, attempt 3" in body["body"] and f"look into it on {API}/created" in body["body"]
    assert "has been queued since 2026-12-22T11:00:10Z, in attempt 3" in body["body"]
    assert "won't again" in body["body"] and "runner scale set" in body["body"]


@pytest.mark.parametrize("jobs, status_, others", [
    # Under the limit
    ([AUTHORISED, job(2, "claude / agent", created="2026-12-22T11:55:00Z")], "queued", ()),
    # The run in progress
    ([AUTHORISED, job(2, "claude / agent", "in_progress")], "in_progress", ()),
    # A job in progress, another queued, the run listed as queued
    ([job(1, "claude / authorise", "in_progress"), job(2, "claude / agent")], "queued", ()),
    # A job waiting for its concurrency group, another queued
    ([AUTHORISED, job(2, "claude / agent", "pending"), job(3, "claude / other")], "queued", ()),
    # Another run going for the item, in the same concurrency group, a rerun could cancel it
    ([AUTHORISED, job(2, "claude / agent")], "queued",
     (run(99, status_="in_progress", conclusion=None, created="2026-12-22T10:00:00Z"),)),
])
def test_a_run_not_held_back_is_left_alone(jobs, status_, others):
    fake = FakeGitHub()
    held_back(fake, jobs, status_=status_, others=others)
    o, _ = make(fake)
    o.poll()
    [(method, path, body)] = fake.writes()
    assert (method, path) == ("POST", f"{R}/issues/1/comments")
    assert body["body"].startswith(NOTICE + "\n") and "won't again" not in body["body"]


def test_queued_rerun_minutes_0_turns_it_off():
    fake = FakeGitHub()
    held_back(fake, [AUTHORISED, job(2, "claude / agent")])
    o, _ = make(fake, queuedRerunMinutes=0)
    o.poll()
    assert [path for _, path, _ in fake.writes()] == [f"{R}/issues/1/comments"]


def test_a_queued_run_in_a_dry_run_is_only_logged(caplog):
    fake = FakeGitHub()
    held_back(fake, [AUTHORISED, job(2, "claude / agent")])
    o, _ = make(fake, dry=True)
    with caplog.at_level("INFO"):
        o.poll()
        o.poll()
    assert fake.writes() == []
    lines = [m for m in caplog.messages if m.startswith("dry run, would cancel and rerun queued run 101 ")]
    assert len(lines) == 1, caplog.messages


# --- a failed run


def test_a_failed_run_is_rerun_up_to_the_cap_then_the_agent_is_nudged():
    fake = FakeGitHub()
    working = status(10, 100, "2026-12-22T11:00:00Z")
    watched(fake, [working], [run(100, conclusion="failure", attempt=1, created="2026-12-22T11:00:00Z")])
    o, _ = make(fake)
    o.poll()
    assert fake.writes() == [("POST", f"{R}/actions/runs/100/rerun-failed-jobs", None)]

    fake.requests.clear()
    watched(fake, [working], [run(100, conclusion="cancelled", attempt=2, created="2026-12-22T11:00:00Z")])
    o.poll()
    assert fake.writes() == [("POST", f"{R}/actions/runs/100/rerun-failed-jobs", None)]

    # The cap, 2 reruns, is reached
    fake.requests.clear()
    watched(fake, [working], [run(100, conclusion="failure", attempt=3, created="2026-12-22T11:00:00Z")])
    o.poll()
    [body] = fake.comments()
    assert body.startswith("<!-- claude-orchestrator: nudge run-100 -->\n@claude, ")
    assert "after 3 attempts" in body

    # Once only
    fake.requests.clear()
    watched(fake, [working, comment(15, ORCHESTRATOR, "2026-12-22T12:00:00Z", body, "Bot")],
            [run(100, conclusion="failure", attempt=3, created="2026-12-22T11:00:00Z")])
    o.poll()
    assert fake.writes() == []


def test_a_running_or_finished_run_isnt_rerun():
    fake = FakeGitHub()
    watched(fake, [status(10, 100, "2026-12-22T11:00:00Z")],
            [run(100, status_="in_progress", conclusion=None, created="2026-12-22T11:00:00Z")])
    o, _ = make(fake)
    o.poll()
    assert fake.writes() == []
    watched(fake, [status(10, 100, "2026-12-22T11:00:00Z"), status(11, 100, "2026-12-22T11:00:00Z",
                                                                     handled="2026-12-22T11:10:00Z")],
            [run(100, conclusion="failure", created="2026-12-22T11:00:00Z")])
    o.poll()
    assert fake.writes() == []


# --- an alert still firing after the agent answered, issue #144

ANSWERED = status(10, 100, "2026-12-22T09:00:00Z", handled="2026-12-22T10:00:00Z")


def alert_issue(labels=("claude", "alert")):
    return dict(issue(1, title="Alert: web down"), labels=[{"name": n} for n in labels])


def firing(cid=20, count=4, first="2026-12-22T09:30:00Z", last="2026-12-22T11:30:00Z"):
    """The alert workflow's still firing comment, posted by the agent's App, edited each time the alert fires again."""
    c = comment(cid, AGENT, first, f"Still firing.\n\n**Last fired:** {last}\n<!-- alert-still-firing: "
                f"first={first} count={count} -->", "Bot")
    c["updated_at"] = last
    return c


def alert_watched(fake, comments, runs=(), pulls=(), labels=("claude", "alert")):
    watched(fake, comments, runs or [run(100, created="2026-12-22T09:00:00Z", title="Alert: web down")],
            issues=[alert_issue(labels)])
    fake.replace("GET", f"{R}/pulls", list(pulls))


def test_an_alert_still_firing_after_the_agent_answered_nudges_once_per_count():
    fake = FakeGitHub()
    alert_watched(fake, [ANSWERED, firing()])
    o, _ = make(fake)
    o.poll()
    [body] = fake.comments()
    assert body.startswith("<!-- claude-orchestrator: nudge still-firing 20-4 -->\n@claude, ")
    assert "still firing" in body and "2026-12-22T10:00:00Z" in body and "Nudge 1 of 3" in body

    # The next poll sees the nudge, the count hasn't changed, it isn't nudged again
    fake.requests.clear()
    nudge = comment(30, ORCHESTRATOR, "2026-12-22T12:00:00Z", body, "Bot")
    alert_watched(fake, [ANSWERED, firing(), nudge])
    o.poll()
    assert fake.writes() == []

    # The alert fires again, the workflow edits its comment with a higher count, and the agent hasn't answered
    fake.requests.clear()
    alert_watched(fake, [ANSWERED, firing(count=5, last="2026-12-22T11:55:00Z"), nudge])
    o.poll()
    [body] = fake.comments()
    assert body.startswith("<!-- claude-orchestrator: nudge still-firing 20-5 -->\n@claude, ")
    assert "Nudge 2 of 3" in body


def test_an_alert_still_firing_within_alert_renudge_minutes_of_the_answer_isnt_nudged():
    fake = FakeGitHub()
    alert_watched(fake, [ANSWERED, firing(last="2026-12-22T10:59:00Z")])
    o, _ = make(fake)
    o.poll()
    assert fake.writes() == []
    # alertRenudgeMinutes lowers it
    o, _ = make(fake, alertRenudgeMinutes=30)
    o.poll()
    assert [b.split("\n")[0] for b in fake.comments()] == ["<!-- claude-orchestrator: nudge still-firing 20-4 -->"]


def test_an_alert_still_firing_after_alert_renudge_max_nudges_gets_one_notice():
    fake = FakeGitHub()
    earlier = [comment(30 + i, ORCHESTRATOR, "2026-12-22T11:00:00Z",
                       f"<!-- claude-orchestrator: nudge still-firing 20-{i} -->\n@claude, still firing", "Bot")
               for i in (1, 2, 3)]
    alert_watched(fake, [ANSWERED, firing(), *earlier])
    o, _ = make(fake)
    o.poll()
    [body] = fake.comments()
    assert body.startswith("<!-- claude-orchestrator: notice still-firing -->\n")
    assert "A human should look" in body and "3 times" in body

    fake.requests.clear()
    notice = comment(40, ORCHESTRATOR, "2026-12-22T12:00:00Z", body, "Bot")
    alert_watched(fake, [ANSWERED, firing(count=9, last="2026-12-22T11:58:00Z"), *earlier, notice])
    o.poll()
    assert fake.writes() == []


@pytest.mark.parametrize("comments, runs", [
    # The agent's status comment says a run is going
    ([status(11, 101, "2026-12-22T11:50:00Z")],
     [run(100, created="2026-12-22T09:00:00Z", title="Alert: web down"),
      run(101, status_="in_progress", conclusion=None, created="2026-12-22T11:50:00Z", title="Alert: web down")]),
    # A run is queued for it, before its status comment
    ([], [run(100, created="2026-12-22T09:00:00Z", title="Alert: web down"),
          run(101, status_="queued", conclusion=None, created="2026-12-22T11:50:00Z", title="Alert: web down")]),
])
def test_an_alert_with_an_agent_run_going_isnt_nudged(comments, runs):
    fake = FakeGitHub()
    alert_watched(fake, [ANSWERED, firing(), *comments], runs)
    o, _ = make(fake)
    o.poll()
    assert fake.comments() == []


@pytest.mark.parametrize("body, waits", [
    ("Restarts the web Deployment.\n\nCloses #1", True),
    (f"Fixes {REPO}#1", True),
    (f"For https://github.com/{REPO}/issues/1", True),
    ("Closes #12", False),
    ("Closes other/repository#1", False),
])
def test_an_alert_with_an_open_pull_request_referring_to_it_waits_for_it(body, waits):
    fake = FakeGitHub()
    pull = {"number": 7, "title": "Fix web", "body": body, "user": user("someone"), "state": "open",
            "head": {"ref": "fix", "sha": SHA, "repo": {"full_name": REPO}},
            "html_url": f"https://github.com/{REPO}/pull/7"}
    alert_watched(fake, [ANSWERED, firing()], pulls=[pull])
    o, _ = make(fake)
    o.poll()
    assert (fake.comments() == []) == waits


def test_still_firing_is_only_for_alert_issues_the_agent_has_answered():
    # No alert label
    fake = FakeGitHub()
    alert_watched(fake, [ANSWERED, firing()], labels=("claude",))
    o, _ = make(fake)
    o.poll()
    assert fake.writes() == []
    # The agent hasn't answered yet, its run is still to finish
    alert_watched(fake, [status(10, 100, "2026-12-22T09:00:00Z"), firing()])
    o.poll()
    assert fake.comments() == []
    # A human's comment, not the workflow's App's, with the marker
    human = firing()
    human["user"] = user("human")
    alert_watched(fake, [ANSWERED, human])
    o.poll()
    assert fake.comments() == []
    # alertRenudgeMax 0 turns it off
    alert_watched(fake, [ANSWERED, firing()])
    o, _ = make(fake, alertRenudgeMax=0)
    o.poll()
    assert fake.comments() == []


def test_an_unanswered_human_comment_is_nudged_rather_than_the_alert():
    fake = FakeGitHub()
    human = comment(21, "human", "2026-12-22T11:00:00Z", "Is this still broken?")
    alert_watched(fake, [ANSWERED, firing(), human])
    o, _ = make(fake)
    o.poll()
    assert [b.split("\n")[0] for b in fake.comments()] == ["<!-- claude-orchestrator: nudge comment-21 -->"]


def test_an_alert_still_firing_in_a_dry_run_is_only_logged(caplog):
    fake = FakeGitHub()
    alert_watched(fake, [ANSWERED, firing()])
    o, _ = make(fake, dry=True)
    caplog.set_level("INFO")
    o.poll()
    o.poll()
    assert fake.writes() == []
    lines = [m for m in caplog.messages if m.startswith("dry run, would nudge") and "still firing" in m]
    assert len(lines) == 1, caplog.messages


@pytest.mark.parametrize("bad", [{"alertRenudgeMinutes": -1}, {"alertRenudgeMax": "3"}, {"alertRenudgeMax": True}])
def test_config_rejects_bad_alert_renudge_values(bad):
    with pytest.raises(ValueError):
        parse({"repositories": [], **bad})


def test_alert_renudge_config_defaults():
    c = parse({"repositories": []})
    assert (c.alert_label, c.alert_renudge_minutes, c.alert_renudge_max) == ("alert", 60, 3)


# --- a pull request that conflicts with its base branch, issue #135

BASE_SHA = "c" * 40


def conflicting_pull(fake: FakeGitHub, mergeable=False, base=BASE_SHA, comments=(), runs=(), reviews=(), head=SHA):
    pull = {"number": 5, "title": "Fix", "user": user(AGENT, "Bot"), "state": "open", "merged": False,
            "head": {"ref": "claude/issue-1-fix", "sha": head, "repo": {"full_name": REPO}},
            "base": {"ref": "main", "sha": "d" * 40}, "html_url": f"https://github.com/{REPO}/pull/5"}
    full = dict(pull, mergeable=mergeable,
                mergeable_state={False: "dirty", True: "clean", None: "unknown"}[mergeable])
    fake.replace("GET", f"{R}/issues", [])
    fake.replace("GET", f"{R}/pulls", [pull])
    fake.replace("GET", f"{R}/pulls/5", full)
    fake.replace("GET", f"{R}/branches/main", {"name": "main", "commit": {"sha": base}})
    fake.replace("GET", f"{R}/actions/workflows/claude.yaml/runs", {"workflow_runs": list(runs)})
    fake.replace("GET", f"{R}/issues/5/comments", list(comments))
    fake.replace("GET", f"{R}/pulls/5/comments", [])
    fake.replace("GET", f"{R}/pulls/5/reviews", list(reviews))
    return pull


def test_a_conflicting_pull_request_gets_one_nudge_per_head_and_base():
    fake = FakeGitHub()
    conflicting_pull(fake)
    o, _ = make(fake)
    o.poll()
    [body] = fake.comments()
    key = f"nudge conflict {SHA[:12]}-{BASE_SHA[:12]}"
    assert body.startswith(f"<!-- claude-orchestrator: {key} -->\n@claude, ")
    assert "rebase" in body and "`main`" in body and "approve it again" not in body
    assert [w[1] for w in fake.writes()] == [f"{R}/issues/5/comments"]

    # The next poll finds the nudge, it isn't posted again
    fake.requests.clear()
    nudge = comment(20, ORCHESTRATOR, "2026-12-22T12:00:00Z", body, "Bot")
    conflicting_pull(fake, comments=[nudge])
    o.poll()
    assert fake.writes() == []

    # The base moved on and it conflicts again: a new nudge
    conflicting_pull(fake, base="e" * 40, comments=[nudge])
    o.poll()
    [again] = fake.comments()
    assert again.startswith(f"<!-- claude-orchestrator: nudge conflict {SHA[:12]}-{'e' * 12} -->\n@claude, ")


def test_a_conflict_the_agent_answered_isnt_nudged_again_until_the_head_changes():
    # Issue #140: the agent answered the nudge for head H with base B1 without rebasing, e.g. a human must close it
    fake = FakeGitHub()
    conflicting_pull(fake)
    o, _ = make(fake)
    o.poll()
    [body] = fake.comments()
    nudge = comment(20, ORCHESTRATOR, "2026-12-22T12:00:00Z", body, "Bot")
    started = status(21, 100, "2026-12-22T12:01:00Z", handled="2026-12-22T12:05:00Z")
    report = comment(22, AGENT, "2026-12-22T12:02:00Z", "<!-- claude-agent-report -->\nmerged", "Bot")

    # Only its status comment and a report since the nudge: not an answer, B2 is nudged
    fake.requests.clear()
    conflicting_pull(fake, base="e" * 40, comments=[nudge, started, report])
    o.poll()
    [again] = fake.comments()
    assert again.startswith(f"<!-- claude-orchestrator: nudge conflict {SHA[:12]}-{'e' * 12} -->")

    # The agent answered the nudge: B2 with the same head isn't nudged
    answer = comment(23, AGENT, "2026-12-22T12:03:00Z", "A human must close this pull request.", "Bot")
    fake.requests.clear()
    conflicting_pull(fake, base="e" * 40, comments=[nudge, started, answer])
    o.poll()
    assert fake.writes() == []

    # A human's comment isn't the agent's answer
    human = comment(23, "human", "2026-12-22T12:03:00Z", "Why?")
    conflicting_pull(fake, base="e" * 40, comments=[nudge, started, human])
    o.poll()
    assert len(fake.comments()) == 1
    fake.requests.clear()

    # A new head H2 with B2 is nudged
    head2 = "f" * 40
    conflicting_pull(fake, base="e" * 40, comments=[nudge, started, answer], head=head2)
    o.poll()
    [h2] = fake.comments()
    assert h2.startswith(f"<!-- claude-orchestrator: nudge conflict {head2[:12]}-{'e' * 12} -->\n@claude, ")


def test_a_pull_request_that_doesnt_conflict_isnt_nudged():
    fake = FakeGitHub()
    conflicting_pull(fake, mergeable=True)
    o, _ = make(fake)
    o.poll()
    assert fake.writes() == []


def test_unknown_mergeability_is_looked_at_again_next_poll():
    fake = FakeGitHub()
    conflicting_pull(fake, mergeable=None)
    o, _ = make(fake)
    o.poll()
    assert fake.writes() == []
    conflicting_pull(fake, mergeable=False)
    o.poll()
    [body] = fake.comments()
    assert body.startswith("<!-- claude-orchestrator: nudge conflict ")


@pytest.mark.parametrize("comments, runs", [
    # Its status comment says a run is going
    ([status(10, 100, "2026-12-22T11:50:00Z")], [run(100, status_="in_progress", conclusion=None, title="Fix")]),
    # A run for it is queued, before its status comment
    ([], [run(101, status_="queued", conclusion=None, title="Fix", created="2026-12-22T11:58:00Z")]),
])
def test_a_conflicting_pull_request_with_an_agent_run_isnt_nudged(comments, runs):
    fake = FakeGitHub()
    conflicting_pull(fake, comments=comments, runs=runs)
    o, _ = make(fake, queuedRerunMinutes=0)
    o.poll()
    assert fake.writes() == []


def test_a_conflicting_pull_request_in_a_dry_run_is_only_logged(caplog):
    fake = FakeGitHub()
    conflicting_pull(fake)
    o, _ = make(fake, dry=True)
    with caplog.at_level("INFO"):
        o.poll()
        o.poll()
    assert fake.writes() == []
    wanted = f"dry run, would nudge {REPO}#5 to resolve conflicts with main at {BASE_SHA[:12]}"
    assert [r.getMessage() for r in caplog.records].count(wanted) == 1


def test_a_conflicting_approved_pull_request_stops_its_merge():
    fake = FakeGitHub()
    approval = {"id": 70, "user": user("human"), "state": "APPROVED", "commit_id": SHA, "body": "",
                "submitted_at": "2026-12-22T11:59:00Z", "html_url": "r70"}
    conflicting_pull(fake, reviews=[approval])
    timeline(fake)
    fake.replace("GET", f"{R}/collaborators/human/permission", {"permission": "write"})
    fake.replace("POST", "/graphql", {"data": {"repository": {"pullRequest": {"closingIssuesReferences": {
        "nodes": [{"number": 1}]}}}}})
    fake.replace("GET", f"{R}/issues/1/comments", [])
    runs_on(fake, SHA, [run(200, status_="in_progress", conclusion=None, name="CI", event="pull_request",
                            path=".github/workflows/ci.yaml", workflow_id=2)])
    o, _ = make(fake, merge=True)
    o.poll()
    nudge, notice = fake.comments()
    assert nudge.startswith("<!-- claude-orchestrator: nudge conflict ")
    assert "approve it again after the rebase" in nudge
    assert notice.startswith("<!-- claude-orchestrator: merge -->\n") and "wasn't merged" in notice
    assert o.state.merges[f"{REPO}#5"]["phase"] == "failed"
    assert not [w for w in fake.writes() if w[0] == "PUT"]

    # Nothing more on the next poll, the same approval isn't merged again
    fake.requests.clear()
    conflicting_pull(fake, reviews=[approval], comments=[comment(20, ORCHESTRATOR, "2026-12-22T12:00:00Z", nudge, "Bot")])
    o.poll()
    assert [w for w in fake.writes() if w[1] != "/graphql"] == []


def test_an_approved_pull_request_without_merge_on_says_it_needs_approving_again():
    fake = FakeGitHub()
    conflicting_pull(fake, reviews=[{"id": 70, "user": user("human"), "state": "APPROVED", "commit_id": SHA}])
    o, _ = make(fake)
    o.poll()
    [body] = fake.comments()
    assert "approve it again after the rebase" in body


# --- merging


def approved_pull(fake: FakeGitHub, approver="human", closes=(1,)):
    pull = {"number": 5, "title": "Fix", "user": user(AGENT, "Bot"), "state": "open", "merged": False,
            "head": {"ref": "claude/issue-1-fix", "sha": SHA, "repo": {"full_name": REPO}},
            "base": {"ref": "main", "sha": BASE_SHA},
            "html_url": f"https://github.com/{REPO}/pull/5"}
    fake.replace("GET", f"{R}/issues", [])
    # The base branch hasn't moved on since the pull request's merge base, issue #182
    fake.replace("GET", f"{R}/compare/{SHA}...main", {"ahead_by": 0, "behind_by": 1, "files": [], "commits": []})
    fake.replace("GET", f"{R}/pulls", [pull])
    fake.replace("GET", f"{R}/pulls/5", pull)
    fake.replace("GET", f"{R}/actions/workflows/claude.yaml/runs", {"workflow_runs": []})
    fake.replace("GET", f"{R}/issues/5/comments", [])
    fake.replace("GET", f"{R}/issues/1/comments", [])
    fake.replace("GET", f"{R}/pulls/5/comments", [])
    fake.replace("GET", f"{R}/pulls/5/reviews", [
        {"id": 70, "user": user(approver), "state": "APPROVED", "commit_id": SHA, "body": "",
         "submitted_at": "2026-12-22T11:59:00Z", "html_url": "r70"}])
    fake.replace("GET", f"{R}/collaborators/{approver}/permission", {"permission": "write"})
    # The head was committed and pushed before the approval, issue #199
    timeline(fake, committed="2026-12-22T11:00:00Z")
    fake.replace("POST", "/graphql", {"data": {"repository": {"pullRequest": {"closingIssuesReferences": {
        "nodes": [{"number": n} for n in closes]}}}}})
    fake.replace("GET", f"{R}/issues/1", issue(1, body="Fix it\n<!-- claude-origin: other/upstream#7 -->"))
    return pull


def timeline(fake, committed="2026-12-22T11:00:00Z", force_pushed=None, number=5):
    """Records the pull request's timeline: its head commit's committer date and, if it was, when it was force-pushed."""
    events = [{"event": "committed", "sha": SHA, "committer": {"date": committed}, "author": {"date": committed}},
              {"event": "reviewed", "id": 70, "submitted_at": "2026-12-22T11:59:00Z"}]
    if force_pushed:
        events.append({"event": "head_ref_force_pushed", "created_at": force_pushed, "commit_id": SHA})
    fake.replace("GET", f"{R}/issues/{number}/timeline", events)


def runs_on(fake, sha, runs):
    fake.replace("GET", f"{R}/actions/runs?head_sha={sha}&per_page=100", {"workflow_runs": runs})


def test_approval_checks_passing_merge_and_watch():
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [run(200, name="CI", event="push", path=".github/workflows/ci.yaml", workflow_id=2),
                        run(201, name="CD", event="pull_request", path=".github/workflows/cd.yaml", workflow_id=3),
                        # The agent's own runs aren't waited for
                        run(202, status_="in_progress", conclusion=None, name="Claude agent",
                            event="pull_request_review")])
    fake.replace("PUT", f"{R}/pulls/5/merge", {"sha": MERGE_SHA, "merged": True})
    o, clock = make(fake, merge=True)

    o.poll()
    m = o.state.merges[f"{REPO}#5"]
    assert (m["sha"], m["approver"], m["issues"]) == (SHA, "human", [1])
    # The runs passed on one poll, they must stay passed on the next, a finished run can start another
    assert m["phase"] == "checks" and m["settled"]
    assert fake.writes() == [("POST", "/graphql", fake.writes()[0][2])]

    o.advance_merges()
    assert ("PUT", f"{R}/pulls/5/merge", {"merge_method": "squash", "sha": SHA}) in fake.writes()
    assert ("DELETE", f"{R}/git/refs/heads/claude/issue-1-fix", None) in fake.writes()
    assert any(b.startswith("<!-- claude-orchestrator: merge -->\nMerged after @human's approval")
               for b in fake.comments())
    assert m["phase"] == "watch" and m["merge_sha"] == MERGE_SHA

    runs_on(fake, MERGE_SHA, [run(300, name="CD", event="push", path=".github/workflows/cd.yaml", workflow_id=3)])
    o.advance_merges()
    assert m["phase"] == "watch"
    o.advance_merges()
    assert m["phase"] == "done"
    [report] = [b for m_, path, b in fake.writes() if path == "/repos/other/upstream/issues/7/comments"]
    assert report["body"].startswith(f"<!-- claude-orchestrator: report {REPO}#1 -->\n@claude, ")
    assert "Every workflow run the merge started on the default branch passed" in report["body"]

    # The same approval isn't merged again
    fake.requests.clear()
    o.poll()
    assert not [w for w in fake.writes() if w[0] == "PUT"]


def test_approval_failing_check_reruns_then_reports_to_the_agent():
    fake = FakeGitHub()
    approved_pull(fake)
    ci = dict(name="CI", event="pull_request", path=".github/workflows/ci.yaml", workflow_id=2)
    runs_on(fake, SHA, [run(200, conclusion="failure", attempt=1, **ci)])
    fake.replace("GET", f"{R}/actions/runs/200/jobs", {"jobs": [{"id": 50, "conclusion": "failure"}]})
    fake.replace("GET", f"{R}/actions/jobs/50/logs", None, status=302,
                 headers={"location": "https://logs.example.com/50?sig=x"})
    fake.replace("GET", "/50", b"npm ERR! network read ECONNRESET")
    fake.replace("GET", f"{R}/check-runs/50/annotations", [])
    o, clock = make(fake, merge=True)

    o.poll()
    m = o.state.merges[f"{REPO}#5"]
    assert ("POST", f"{R}/actions/runs/200/rerun-failed-jobs", None) in fake.writes()
    # The signed log URL got no token
    [(_, _, _, headers)] = [r for r in fake.requests if r[1].startswith("https://logs.example.com/")]
    assert "Authorization" not in headers

    # The rerun hasn't started yet, it's waited for
    fake.requests.clear()
    o.advance_merges()
    assert fake.writes() == [] and m["phase"] == "checks"

    # It fails again, not transiently
    runs_on(fake, SHA, [run(200, conclusion="failure", attempt=2, **ci)])
    fake.replace("GET", "/50", b"AssertionError: expected 2, got 3")
    o.advance_merges()
    assert m["phase"] == "failed"
    assert not [w for w in fake.writes() if w[0] == "PUT"]
    [nudge] = nudges(fake)
    assert nudge.startswith(f"<!-- claude-orchestrator: nudge merge-checks {SHA} -->\n@claude, ")
    assert "Reran CI's failed jobs after attempt 1" in nudge
    [note] = [b for m_, path, b in fake.writes() if path == f"{R}/issues/1/comments"]
    assert "@claude" not in note["body"] and "#5 was approved but not merged" in note["body"]


def test_approval_waits_for_the_agents_run_on_the_issue():
    fake = FakeGitHub()
    approved_pull(fake)
    fake.replace("GET", f"{R}/issues/1/comments", [status(10, 400, "2026-12-22T11:58:00Z")])
    fake.replace("GET", f"{R}/actions/runs/400", run(400, status_="in_progress", conclusion=None))
    runs_on(fake, SHA, [])
    o, clock = make(fake, merge=True)
    o.poll()
    m = o.state.merges[f"{REPO}#5"]
    assert m["phase"] == "agent"
    # Past mergeWaitMinutes, one notice that it is still waiting, issue #165
    clock.now += 3601
    o.advance_merges()
    o.advance_merges()
    assert m["phase"] == "agent"
    [body] = fake.comments()
    assert body.startswith("<!-- claude-orchestrator: merge waiting -->")
    assert "the Claude agent is still working on it" in body and "@claude" not in body
    # Past mergeGiveUpMinutes it gives up, until the agent finishes
    clock.now = NOW + 360 * 60 + 1
    o.advance_merges()
    assert m["phase"] == "failed" and m["timed_out"]
    assert "the Claude agent was still working on it" in fake.comments()[-1]


def test_approval_doesnt_wait_for_or_rerun_the_claude_reviewer():
    # Issue #235: the approval cancels the review in progress, which mustn't hold the merge or be rerun
    fake = FakeGitHub()
    approved_pull(fake)
    reviewer = dict(name="Claude reviewer", event="pull_request", path=".github/workflows/claude-review.yaml",
                    workflow_id=4)
    runs_on(fake, SHA, [run(200, name="CI", event="pull_request", path=".github/workflows/ci.yaml", workflow_id=2),
                        run(201, conclusion="cancelled", **reviewer),
                        run(202, status_="queued", conclusion=None, **reviewer)])
    fake.replace("PUT", f"{R}/pulls/5/merge", {"sha": MERGE_SHA, "merged": True})
    o, clock = make(fake, merge=True)
    o.poll()
    m = o.state.merges[f"{REPO}#5"]
    o.advance_merges()
    assert not [w for w in fake.writes() if w[1].endswith("/rerun-failed-jobs")]
    assert ("PUT", f"{R}/pulls/5/merge", {"merge_method": "squash", "sha": SHA}) in fake.writes()
    assert m["phase"] == "watch"


def queued_ci(status_="queued", conclusion=None):
    return run(200, status_=status_, conclusion=conclusion, name="CI", event="pull_request",
               path=".github/workflows/ci.yaml", workflow_id=2)


def test_runs_queued_past_merge_wait_minutes_get_a_notice_and_merge_once_they_pass():
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [queued_ci()])
    fake.replace("PUT", f"{R}/pulls/5/merge", {"sha": MERGE_SHA, "merged": True})
    o, clock = make(fake, merge=True)
    o.poll()
    m = o.state.merges[f"{REPO}#5"]
    assert m["phase"] == "checks"
    clock.now += 61 * 60
    o.advance_merges()
    o.advance_merges()
    assert m["phase"] == "checks"
    [body] = fake.comments()
    assert body.startswith("<!-- claude-orchestrator: merge waiting -->")
    assert "still going" in body and "CI" in body and "no new approval" in body
    # Nothing on the closed issue, waiting isn't a failure
    assert not [w for w in fake.writes() if w[1] == f"{R}/issues/1/comments"]

    runs_on(fake, SHA, [queued_ci("completed", "success")])
    o.advance_merges()
    o.advance_merges()
    assert ("PUT", f"{R}/pulls/5/merge", {"merge_method": "squash", "sha": SHA}) in fake.writes()
    assert m["phase"] == "watch"


def test_a_merge_that_gave_up_waiting_merges_once_its_runs_pass_without_a_new_approval():
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [queued_ci("in_progress")])
    fake.replace("PUT", f"{R}/pulls/5/merge", {"sha": MERGE_SHA, "merged": True})
    o, clock = make(fake, merge=True)
    o.poll()
    m = o.state.merges[f"{REPO}#5"]
    clock.now = NOW + 361 * 60
    o.advance_merges()
    assert m["phase"] == "failed" and m["timed_out"]
    gave_up = fake.comments()[-1]
    assert "360 minutes after the approval" in gave_up and "still merges it once they have passed" in gave_up

    # Still going, it keeps looking
    o.advance_merges()
    assert m["phase"] == "failed" and m["timed_out"]
    runs_on(fake, SHA, [queued_ci("completed", "success")])
    o.advance_merges()  # passed once, it must stay passed on the next poll
    assert m["phase"] == "failed" and not [w for w in fake.writes() if w[0] == "PUT"]
    o.advance_merges()
    assert ("PUT", f"{R}/pulls/5/merge", {"merge_method": "squash", "sha": SHA}) in fake.writes()
    assert m["phase"] == "watch" and not m["timed_out"]
    # The approval's poll doesn't start it again
    o.poll()
    assert [w[0] for w in fake.writes()].count("PUT") == 1


def test_a_merge_that_gave_up_isnt_resumed_once_its_approval_is_dismissed():
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [queued_ci("in_progress")])
    o, clock = make(fake, merge=True)
    o.poll()
    m = o.state.merges[f"{REPO}#5"]
    clock.now = NOW + 361 * 60
    o.advance_merges()
    assert m["timed_out"]
    fake.replace("GET", f"{R}/pulls/5/reviews", [
        {"id": 70, "user": user("human"), "state": "DISMISSED", "commit_id": SHA, "body": ""}])
    runs_on(fake, SHA, [queued_ci("completed", "success")])
    o.advance_merges()
    o.advance_merges()
    assert m["phase"] == "failed" and not m["timed_out"]
    assert not [w for w in fake.writes() if w[0] == "PUT"]


def test_a_merge_that_gave_up_whose_run_then_fails_nudges_the_agent():
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [queued_ci("in_progress")])
    o, clock = make(fake, merge=True)
    o.poll()
    m = o.state.merges[f"{REPO}#5"]
    clock.now = NOW + 361 * 60
    o.advance_merges()
    runs_on(fake, SHA, [queued_ci("completed", "failure")])
    o.advance_merges()
    assert m["phase"] == "failed" and not m["timed_out"]
    assert nudges(fake)[-1].startswith(f"<!-- claude-orchestrator: nudge merge-checks {SHA} -->")
    assert not [w for w in fake.writes() if w[0] == "PUT"]


def test_a_failed_run_still_fails_the_merge_at_once():
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [queued_ci("completed", "failure")])
    fake.replace("GET", f"{R}/actions/runs/200/jobs", {"jobs": []})
    o, clock = make(fake, merge=True)
    o.poll()
    m = o.state.merges[f"{REPO}#5"]
    assert m["phase"] == "failed" and not m["timed_out"]
    assert nudges(fake)[0].startswith(f"<!-- claude-orchestrator: nudge merge-checks {SHA} -->")
    # Not resumed, it failed, not timed out
    runs_on(fake, SHA, [queued_ci("completed", "success")])
    o.advance_merges()
    o.advance_merges()
    assert not [w for w in fake.writes() if w[0] == "PUT"]


def self_merge(fake, files, self_paths):
    approved_pull(fake, closes=())
    runs_on(fake, SHA, [])
    fake.replace("PUT", f"{R}/pulls/5/merge", {"sha": MERGE_SHA, "merged": True})
    fake.replace("GET", f"{R}/pulls/5/files", [{"filename": f} for f in files])
    fake.replace("POST", f"{R}/issues", {"number": 9, "html_url": f"https://github.com/{REPO}/issues/9"})
    config = parse({"repositories": [{"repo": REPO, "namespace": "claude-example-repository", "merge": True,
                                      "selfPaths": self_paths}], "dryRun": False, "settlePolls": 0})
    variables(fake)
    clock = Clock(NOW)
    o = Orchestrator(config, lambda repo: fake.client(), State(None), clock, sleep=lambda seconds: None)
    o.poll()
    o.advance_merges()
    runs_on(fake, MERGE_SHA, [run(300, name="CD", event="push", workflow_id=3)])
    o.advance_merges()
    o.advance_merges()
    assert o.state.merges[f"{REPO}#5"]["phase"] == "done"
    return o


def test_a_merge_touching_the_orchestrators_own_release_raises_a_rollout_check():
    fake = FakeGitHub()
    o = self_merge(fake, ["README.md", "local-cluster/apps/claude-orchestrator/chart/values.yaml"],
                   ["local-cluster/apps/claude-orchestrator/", "images/claude-orchestrator"])
    [(_, _, created)] = [w for w in fake.writes() if w[:2] == ("POST", f"{R}/issues")]
    assert created["title"] == "Verify the Claude orchestrator's rollout after merging #5"
    assert "`local-cluster/apps/claude-orchestrator/chart/values.yaml`" in created["body"]
    assert "README.md" not in created["body"] and "@claude" not in created["body"]
    assert f"<!-- claude-rollout-check: {REPO}#5 -->" in created["body"]
    assert ("POST", f"{R}/issues/9/labels", {"labels": ["claude"]}) in fake.writes()
    assert any(b.startswith("<!-- claude-orchestrator: merge rollout -->") and "issues/9" in b
               for b in fake.comments())
    # Once only
    o.verify_rollout(fake.client(), o.state.merges[f"{REPO}#5"])
    assert len([w for w in fake.writes() if w[:2] == ("POST", f"{R}/issues")]) == 1


@pytest.mark.parametrize("files, self_paths", [
    (["images/claude-orchestrator-other/x"], ["images/claude-orchestrator"]),
    (["local-cluster/apps/claude-orchestrator/chart/values.yaml"], []),
])
def test_a_merge_not_touching_a_self_path_raises_no_rollout_check(files, self_paths):
    fake = FakeGitHub()
    self_merge(fake, files, self_paths)
    assert not [w for w in fake.writes() if w[:2] == ("POST", f"{R}/issues")]


@pytest.mark.parametrize("bad", [
    {"mergeGiveUpMinutes": 30},
    {"mergeGiveUpMinutes": 0},
    {"mergeWaitMinutes": "60"},
    {"repositories": [{"repo": REPO, "namespace": "ns", "selfPaths": "charts/x"}]},
    {"repositories": [{"repo": REPO, "namespace": "ns", "selfPaths": [""]}]},
])
def test_config_rejects_bad_merge_wait_values(bad):
    data = {"repositories": [{"repo": REPO, "namespace": "ns"}], **bad}
    with pytest.raises(ValueError):
        parse(data)


def test_merge_wait_config_defaults():
    c = parse({"repositories": [{"repo": REPO, "namespace": "ns", "selfPaths": ["/charts/x/"]}]})
    assert (c.merge_wait_minutes, c.merge_give_up_minutes) == (60, 360)
    assert c.repositories[0].self_paths == ["charts/x/"]


def stale_base(fake, base_files, pull_files, ahead_by=2):
    """The base branch has gained commits changing base_files since the pull request's merge base, issue #182."""
    fake.replace("GET", f"{R}/compare/{SHA}...main", {
        "ahead_by": ahead_by, "behind_by": 1, "files": [{"filename": f} for f in base_files],
        "commits": [{"sha": "e" * 40}, {"sha": "f" * 40}][:ahead_by]})
    fake.replace("GET", f"{R}/pulls/5/files", [{"filename": f} for f in pull_files])


def test_a_pull_request_raising_a_version_the_base_has_since_released_isnt_merged():
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [run(200, name="CI", event="pull_request", path=".github/workflows/ci.yaml", workflow_id=2)])
    stale_base(fake, ["images/claude-orchestrator/VERSION", "images/claude-orchestrator/claude_orchestrator/x.py",
                      "local-cluster/apps/claude-orchestrator/chart/Chart.yaml"],
               ["images/claude-orchestrator/VERSION", "images/claude-orchestrator/claude_orchestrator/y.py"])
    o, _ = make(fake, merge=True)
    o.poll()
    o.advance_merges()
    m = o.state.merges[f"{REPO}#5"]
    assert m["phase"] == "failed" and not m["timed_out"]
    assert not [w for w in fake.writes() if w[0] in ("PUT", "DELETE")]
    [nudge] = [b for b in fake.comments() if b.startswith(f"<!-- claude-orchestrator: nudge merge-version {SHA} -->")]
    assert nudge.split("\n", 1)[1].startswith("@claude, @human approved")
    assert "`images/claude-orchestrator/VERSION`" in nudge and "Chart.yaml" not in nudge
    assert "`main` at ffffffffffff" in nudge and "push-branch --rebased" in nudge
    # The issue it closes hears of it too, without starting the agent there
    [note] = [b for m_, path, b in fake.writes() if path == f"{R}/issues/1/comments"]
    assert "images/claude-orchestrator/VERSION" in note["body"] and "@claude" not in note["body"]

    # Not again for the same approval
    fake.requests.clear()
    o.poll()
    o.advance_merges()
    assert not fake.writes()


@pytest.mark.parametrize("base_files, pull_files, ahead_by", [
    # Behind the base, which changed no version file
    (["README.md", "images/arc-runner/Dockerfile"], ["images/claude-orchestrator/VERSION"], 2),
    # The base changed another image's version
    (["images/arc-runner/VERSION"], ["images/claude-orchestrator/VERSION", "README.md"], 2),
    # The base changed a version file the pull request doesn't touch
    (["images/claude-orchestrator/VERSION"], ["README.md"], 2),
    # The base hasn't moved on since the merge base
    ([], ["images/claude-orchestrator/VERSION"], 0),
])
def test_a_pull_request_behind_its_base_without_a_clashing_version_merges(base_files, pull_files, ahead_by):
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [run(200, name="CI", event="pull_request", path=".github/workflows/ci.yaml", workflow_id=2)])
    stale_base(fake, base_files, pull_files, ahead_by)
    fake.replace("PUT", f"{R}/pulls/5/merge", {"sha": MERGE_SHA, "merged": True})
    o, _ = make(fake, merge=True)
    o.poll()
    o.advance_merges()
    assert ("PUT", f"{R}/pulls/5/merge", {"merge_method": "squash", "sha": SHA}) in fake.writes()
    assert not [b for b in fake.comments() if "merge-version" in b]


def test_version_files_are_configurable_and_empty_turns_the_check_off():
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [])
    stale_base(fake, ["images/claude-orchestrator/VERSION"], ["images/claude-orchestrator/VERSION"])
    fake.replace("PUT", f"{R}/pulls/5/merge", {"sha": MERGE_SHA, "merged": True})
    # componentsFile "" turns off the files and components check too, issue #189
    config = parse({"repositories": [{"repo": REPO, "namespace": "ns", "merge": True, "versionFiles": [],
                                      "componentsFile": ""}],
                    "dryRun": False, "settlePolls": 0})
    variables(fake)
    o = Orchestrator(config, lambda repo: fake.client(), State(None), Clock(NOW), sleep=lambda seconds: None)
    o.poll()
    o.advance_merges()
    assert ("PUT", f"{R}/pulls/5/merge", {"merge_method": "squash", "sha": SHA}) in fake.writes()
    assert not [r for r in fake.requests if "/compare/" in r[1]]

    c = parse({"repositories": [{"repo": REPO, "namespace": "ns"},
                                {"repo": "a/b", "namespace": "ns", "versionFiles": ["/charts/*/Chart.yaml"]}]})
    assert c.repositories[0].version_files == ["VERSION", "*/VERSION"]
    assert c.repositories[1].version_files == ["charts/*/Chart.yaml"]
    for bad in ("VERSION", [""], [1]):
        with pytest.raises(ValueError):
            parse({"repositories": [{"repo": REPO, "namespace": "ns", "versionFiles": bad}]})


COMPONENTS = {"components": {
    "claude_orchestrator": "^(images/claude-orchestrator/|local-cluster/apps/claude-orchestrator/)",
    "arc_runner_image": ["^images/arc-runner/"],
    "ci_scripts": r"^(bin/ci-[^/]*\.sh|\.github/workflows/ci\.yaml)$",
}}


def components_file(fake, data=COMPONENTS, path=".github/merge-components.json"):
    """The repository's componentsFile on the base branch, issue #189."""
    raw = data if isinstance(data, bytes) else json.dumps(data).encode()
    fake.replace("GET", f"{R}/contents/{path}", {"content": base64.b64encode(raw).decode(), "encoding": "base64"})


def test_a_pull_request_whose_base_changed_the_same_component_isnt_merged():
    """#167 and #186 on 28 December 2026: each passed CI alone, the combination failed on main, issue #189."""
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [run(200, name="CI", event="pull_request", path=".github/workflows/ci.yaml", workflow_id=2)])
    components_file(fake)
    stale_base(fake, ["images/claude-orchestrator/claude_orchestrator/actions.py", "README.md"],
               ["local-cluster/apps/claude-orchestrator/chart/templates/_helpers.tpl", "bin/ci-claude-orchestrator.sh"])
    o, _ = make(fake, merge=True)
    o.poll()
    o.advance_merges()
    m = o.state.merges[f"{REPO}#5"]
    assert m["phase"] == "failed" and not m["timed_out"]
    assert not [w for w in fake.writes() if w[0] in ("PUT", "DELETE")]
    # Read from the base branch's head
    assert any("/contents/.github/merge-components.json?ref=main" in r[1] for r in fake.requests)
    [nudge] = [b for b in fake.comments() if b.startswith(f"<!-- claude-orchestrator: nudge merge-base {SHA} -->")]
    assert nudge.split("\n", 1)[1].startswith("@claude, @human approved")
    assert "component `claude_orchestrator`" in nudge and "`images/claude-orchestrator/claude_orchestrator/actions.py`" in nudge
    assert "_helpers.tpl" in nudge and "ci_scripts" not in nudge and "README.md" not in nudge
    assert "files both changed" not in nudge
    assert "`main` at ffffffffffff" in nudge and "push-branch --rebased" in nudge
    [note] = [b for m_, path, b in fake.writes() if path == f"{R}/issues/1/comments"]
    assert "claude_orchestrator" in note["body"] and "@claude" not in note["body"]

    # Not again for the same approval
    fake.requests.clear()
    o.poll()
    o.advance_merges()
    assert not fake.writes()


@pytest.mark.parametrize("base_files, pull_files, nudged", [
    # The base changed only unrelated files: merged
    (["images/arc-runner/Dockerfile", "README.md"], ["images/claude-orchestrator/claude_orchestrator/x.py"], None),
    # A file in no component, changed by both: not merged, even without a componentsFile
    (["README.md"], ["README.md", "images/claude-orchestrator/x.py"], "files both changed: `README.md`"),
    # The same component, by a list of expressions
    (["images/arc-runner/Dockerfile"], ["images/arc-runner/VERSION"], "component `arc_runner_image`"),
])
@pytest.mark.parametrize("with_file", [True, False])
def test_a_base_that_changed_other_components_merges(base_files, pull_files, nudged, with_file):
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [])
    if with_file:
        components_file(fake)
    stale_base(fake, base_files, pull_files)
    fake.replace("PUT", f"{R}/pulls/5/merge", {"sha": MERGE_SHA, "merged": True})
    o, _ = make(fake, merge=True, settlePolls=0)
    o.poll()
    o.advance_merges()
    merged = ("PUT", f"{R}/pulls/5/merge", {"merge_method": "squash", "sha": SHA}) in fake.writes()
    nudges = [b for b in fake.comments() if "nudge merge-base" in b]
    if nudged and (with_file or nudged.startswith("files")):
        assert not merged and len(nudges) == 1 and nudged in nudges[0]
    else:
        assert merged and not nudges


def test_a_clashing_version_is_reported_as_a_version_not_a_component():
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [])
    components_file(fake)
    stale_base(fake, ["images/claude-orchestrator/VERSION"], ["images/claude-orchestrator/VERSION"])
    o, _ = make(fake, merge=True, settlePolls=0)
    o.poll()
    o.advance_merges()
    assert [b for b in fake.comments() if "nudge merge-version" in b]
    assert not [b for b in fake.comments() if "nudge merge-base" in b]


def test_a_components_file_elsewhere_is_read_from_its_path():
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [])
    components_file(fake, {"components": {"docs": "^docs/"}}, path="ci/components.json")
    stale_base(fake, ["docs/a.md"], ["docs/b.md"])
    config = parse({"repositories": [{"repo": REPO, "namespace": "ns", "merge": True,
                                      "componentsFile": "/ci/components.json"}], "dryRun": False, "settlePolls": 0})
    assert config.repositories[0].components_file == "ci/components.json"
    variables(fake)
    o = Orchestrator(config, lambda repo: fake.client(), State(None), Clock(NOW), sleep=lambda seconds: None)
    o.poll()
    o.advance_merges()
    assert not [w for w in fake.writes() if w[0] == "PUT"]
    assert [b for b in fake.comments() if "nudge merge-base" in b and "component `docs`" in b]


@pytest.mark.parametrize("bad", [
    b"not json",
    {"components": ["^a/"]},
    {"components": {"a": "("}},
    {"components": {"a": []}},
    {"components": {"a": [1]}},
    [],
])
def test_an_invalid_components_file_doesnt_merge(bad):
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [])
    components_file(fake, bad)
    stale_base(fake, ["a/x"], ["b/y"])
    o, clock = make(fake, merge=True, settlePolls=0)
    o.poll()
    o.advance_merges()
    m = o.state.merges[f"{REPO}#5"]
    assert m["phase"] == "merge" and not [w for w in fake.writes() if w[0] == "PUT"]
    clock.now = m["give_up"] + 1
    o.advance_merges()
    assert m["phase"] == "failed" and not [w for w in fake.writes() if w[0] == "PUT"]
    assert any("couldn't compare" in b and "merge-components.json" in b for b in fake.comments())


def test_components_file_config():
    assert parse({"repositories": [{"repo": REPO, "namespace": "ns"}]}).repositories[0].components_file == \
        ".github/merge-components.json"
    for bad in (1, ["a"], "../x.json"):
        with pytest.raises(ValueError):
            parse({"repositories": [{"repo": REPO, "namespace": "ns", "componentsFile": bad}]})


def test_a_base_it_cant_compare_with_is_looked_at_again_then_fails_the_merge():
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [])
    fake.replace("GET", f"{R}/compare/{SHA}...main", {"message": "Server Error"}, status=500)
    o, clock = make(fake, merge=True, settlePolls=0)
    o.poll()
    o.advance_merges()
    m = o.state.merges[f"{REPO}#5"]
    assert m["phase"] == "merge"
    assert not [w for w in fake.writes() if w[0] == "PUT"] and not [b for b in fake.comments() if "compare" in b]
    clock.now = m["give_up"] + 1
    o.advance_merges()
    assert m["phase"] == "failed" and not [w for w in fake.writes() if w[0] == "PUT"]
    assert any(b.startswith("<!-- claude-orchestrator: merge -->") and "couldn't compare" in b for b in fake.comments())


def test_a_changed_head_isnt_merged():
    fake = FakeGitHub()
    pull = approved_pull(fake)
    runs_on(fake, SHA, [])
    moved = dict(pull, head=dict(pull["head"], sha="c" * 40))
    o, _ = make(fake, merge=True)
    o.poll()
    fake.replace("GET", f"{R}/pulls/5", moved)
    o.advance_merges()
    assert o.state.merges[f"{REPO}#5"]["phase"] == "failed"
    assert not [w for w in fake.writes() if w[0] == "PUT"]


def test_an_approval_by_someone_who_cant_write_or_of_another_commit_isnt_merged():
    for permission, commit in (("read", SHA), ("write", "c" * 40)):
        fake = FakeGitHub()
        approved_pull(fake)
        fake.replace("GET", f"{R}/collaborators/human/permission", {"permission": permission})
        fake.replace("GET", f"{R}/pulls/5/reviews", [
            {"id": 70, "user": user("human"), "state": "APPROVED", "commit_id": commit, "body": ""}])
        o, _ = make(fake, merge=True)
        o.poll()
        assert o.state.merges == {}


def test_an_approval_from_before_a_force_push_isnt_taken_for_the_new_head():
    """Issue #199: after a force-push GitHub reports the old review against the new head. With no record of it in the
    state, it mustn't start a merge, and the approver is asked, once per head, to approve again."""
    fake = FakeGitHub()
    approved_pull(fake)
    timeline(fake, force_pushed="2026-12-22T11:59:30Z")
    o, _ = make(fake, merge=True)
    o.poll()
    assert o.state.merges == {}
    [body] = fake.comments()
    assert body.startswith(f"<!-- claude-orchestrator: approve-again {SHA} -->\n@human, #5's head has changed")
    assert "approve again" in body and "at 2026-12-22T11:59:00Z" in body
    assert not [w for w in fake.writes() if w[0] == "PUT" and w[1].endswith("/merge")]

    # The next poll finds the comment and doesn't post it again
    fake.requests.clear()
    fake.replace("GET", f"{R}/issues/5/comments", [comment(30, ORCHESTRATOR, "2026-12-22T12:00:00Z", body, "Bot")])
    o.poll()
    assert fake.writes() == [] and o.state.merges == {}

    # A review submitted after the push starts the merge
    fake.replace("GET", f"{R}/pulls/5/reviews", [
        {"id": 71, "user": user("human"), "state": "APPROVED", "commit_id": SHA, "body": "",
         "submitted_at": "2026-12-22T11:59:45Z", "html_url": "r71"}])
    runs_on(fake, SHA, [])
    o.poll()
    assert o.state.merges[f"{REPO}#5"]["review"] == 71


def test_an_approval_of_an_earlier_head_names_the_commit_it_approved():
    for recorded in (False, True):
        fake = FakeGitHub()
        approved_pull(fake)
        old = "c" * 40
        timeline(fake, force_pushed="2026-12-22T11:59:30Z")
        o, _ = make(fake, merge=True)
        if recorded:
            # The state's record of the approval says which commit it was for, the review's commit_id has moved
            o.state.merges[f"{REPO}#5"] = {"repo": REPO, "number": 5, "review": 70, "sha": old, "phase": "failed",
                                           "started": NOW, "approver": "human", "dry": False}
        else:
            fake.replace("GET", f"{R}/pulls/5/reviews", [
                {"id": 70, "user": user("human"), "state": "APPROVED", "commit_id": old, "body": "",
                 "submitted_at": "2026-12-22T11:00:00Z", "html_url": "r70"}])
        o.check_approval(fake.client(), REPO, fake_pull(fake))
        [body] = fake.comments()
        assert f"human's of {old[:12]}" in body, body
        assert o.state.merges.get(f"{REPO}#5", {}).get("review") in (None, 70)


def stale_approvals(fake, old="c" * 40, approvers=("human",)):
    """An approved pull request whose approvers' latest approvals are of an earlier head, issue #202."""
    approved_pull(fake)
    fake.replace("GET", f"{R}/pulls/5/reviews", [
        {"id": 70 + i, "user": user(a), "state": "APPROVED", "commit_id": old, "body": "",
         "submitted_at": "2026-12-22T10:00:00Z", "html_url": f"r{70 + i}"} for i, a in enumerate(approvers)])
    for a in approvers:
        fake.replace("GET", f"{R}/collaborators/{a}/permission", {"permission": "write"})
    fake.replace("POST", f"{R}/issues/5/comments",
                 {"id": 30, "html_url": f"https://github.com/{REPO}/pull/5#issuecomment-30"}, status=201)


def dismissals(fake):
    return [w for w in fake.writes() if w[0] == "PUT" and w[1].endswith("/dismissals")]


def rerequests(fake):
    return [w for w in fake.writes() if w[0] == "POST" and w[1].endswith("/requested_reviewers")]


def test_an_approval_of_an_earlier_head_is_dismissed_and_its_review_requested_again_once_per_head():
    """Issue #202: GitHub keeps showing an approval a clean rebase carried over, so with the approve-again comment the
    orchestrator dismisses each such approval and requests the approvers' reviews again, once per head."""
    fake = FakeGitHub()
    old = "c" * 40
    stale_approvals(fake, old, approvers=("human", "other"))
    o, _ = make(fake, merge=True)
    o.poll()
    assert o.state.merges == {}
    [body] = fake.comments()
    assert body.startswith(f"<!-- claude-orchestrator: approve-again {SHA} -->")
    assert "dismissed" in body
    gone = dismissals(fake)
    assert sorted(w[1] for w in gone) == [f"{R}/pulls/5/reviews/70/dismissals", f"{R}/pulls/5/reviews/71/dismissals"]
    for w in gone:
        assert w[2]["event"] == "DISMISS"
        assert w[2]["message"] == (f"Head changed from {old[:12]} to {SHA[:12]} since this approval, approve the new "
                                   f"head, see https://github.com/{REPO}/pull/5#issuecomment-30")
    [asked] = rerequests(fake)
    assert asked[1] == f"{R}/pulls/5/requested_reviewers" and sorted(asked[2]["reviewers"]) == ["human", "other"]
    # The comment comes first, so the dismissal can link it
    writes = [w[1] for w in fake.writes() if w[1] != "/graphql"]
    assert writes[0] == f"{R}/issues/5/comments"

    # The next poll, for the same head, finds the comment and does nothing again
    fake.requests.clear()
    fake.replace("GET", f"{R}/issues/5/comments", [comment(30, ORCHESTRATOR, "2026-12-22T12:00:00Z", body, "Bot")])
    o.poll()
    assert fake.writes() == [] and o.state.merges == {}


def test_an_approval_of_an_earlier_head_in_a_dry_run_is_only_logged(caplog):
    fake = FakeGitHub()
    stale_approvals(fake)
    o, _ = make(fake, dry=True, merge=True)
    with caplog.at_level("INFO"):
        o.poll()
    assert [w for w in fake.writes() if w[1] != "/graphql"] == []
    assert any(a.startswith("dismiss human's approval 70") for a in o.actions)
    assert any(a.startswith("request human's review") for a in o.actions)
    assert "dry run, would dismiss human's approval 70" in caplog.text


def test_an_approval_at_the_head_isnt_dismissed():
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [])
    o, _ = make(fake, merge=True)
    o.poll()
    assert o.state.merges[f"{REPO}#5"]["review"] == 70
    assert dismissals(fake) == [] and rerequests(fake) == []
    assert not [b for b in fake.comments() if "approve-again" in b]


def test_a_dismissal_github_refuses_still_requests_the_review_again(caplog):
    fake = FakeGitHub()
    stale_approvals(fake)
    fake.replace("PUT", f"{R}/pulls/5/reviews/70/dismissals", {"message": "Validation Failed"}, status=422)
    o, _ = make(fake, merge=True)
    o.poll()
    assert len(rerequests(fake)) == 1
    assert "couldn't dismiss human's approval" in caplog.text


def fake_pull(fake):
    return fake.routes[("GET", f"{R}/pulls/5")][0][1]


def test_still_approved_needs_the_review_after_the_head_arrived():
    """Issue #199: a merge record made from a review submitted before a force-push, e.g. by an earlier release, doesn't
    keep its merge going."""
    fake = FakeGitHub()
    approved_pull(fake)
    o, _ = make(fake, merge=True)
    m = {"repo": REPO, "number": 5, "review": 70, "sha": SHA, "approver": "human"}
    assert o.still_approved(fake.client(), m)
    timeline(fake, force_pushed="2026-12-22T11:59:30Z")
    assert not o.still_approved(fake.client(), m)
    # A review without a submitted time isn't taken either
    timeline(fake)
    fake.replace("GET", f"{R}/pulls/5/reviews", [
        {"id": 70, "user": user("human"), "state": "APPROVED", "commit_id": SHA, "body": ""}])
    assert not o.still_approved(fake.client(), m)


def test_an_approval_isnt_taken_when_the_timeline_cant_be_read():
    fake = FakeGitHub()
    approved_pull(fake)
    fake.replace("GET", f"{R}/issues/5/timeline", {"message": "Server Error"}, status=502)
    o, _ = make(fake, merge=True)
    o.poll()
    assert o.state.merges == {}
    assert not [b for b in fake.comments() if "approve-again" in b]


def test_without_merge_on_approvals_are_left_to_the_merge_job():
    fake = FakeGitHub()
    approved_pull(fake)
    o, _ = make(fake, merge=False)
    o.poll()
    assert o.state.merges == {}


def test_a_failure_after_the_merge_raises_an_issue_for_the_agent():
    fake = FakeGitHub()
    approved_pull(fake, closes=())
    runs_on(fake, SHA, [])
    fake.replace("PUT", f"{R}/pulls/5/merge", {"sha": MERGE_SHA, "merged": True})
    fake.replace("GET", "/search/issues", {"items": []})
    fake.replace("POST", f"{R}/issues", {"number": 9, "html_url": f"https://github.com/{REPO}/issues/9"})
    o, clock = make(fake, merge=True, settlePolls=0)
    o.poll()
    o.advance_merges()
    m = o.state.merges[f"{REPO}#5"]
    assert m["phase"] == "watch"
    runs_on(fake, MERGE_SHA, [run(300, name="CD", event="push", conclusion="failure", workflow_id=3)])
    o.advance_merges()
    assert m["phase"] == "watch"
    o.advance_merges()
    assert m["phase"] == "done"
    [(_, _, created)] = [w for w in fake.writes() if w[:2] == ("POST", f"{R}/issues")]
    assert created["title"] == "CD failed after merging #5"
    assert created["body"].startswith("Workflow runs failed") and "@claude" not in created["body"]
    assert f"<!-- claude-merge-watch: {MERGE_SHA} -->" in created["body"]
    assert ("POST", f"{R}/issues/9/labels", {"labels": ["claude"]}) in fake.writes()


# --- the rules for its comments


def test_notices_never_contain_the_trigger_phrase():
    """A notice mentioning an approver whose login starts with the trigger phrase. conftest.py checks every comment
    every test posts: only nudges and reports mention the trigger phrase, at the start of their second line."""
    fake = FakeGitHub()
    approved_pull(fake, approver="claude-fan")
    runs_on(fake, SHA, [])
    fake.replace("PUT", f"{R}/pulls/5/merge", {"sha": MERGE_SHA})
    o, _ = make(fake, merge=True, settlePolls=0)
    o.poll()
    o.advance_merges()
    merged = [b for b in fake.comments() if "Merged after" in b]
    assert merged and "claude-fan" in merged[0] and "@claude" not in merged[0]


def test_the_comment_helper_breaks_up_the_trigger_phrase_outside_nudges():
    fake = FakeGitHub()
    o, _ = make(fake)
    o.comment(fake.client(), REPO, 1, "merge", "Approved by @claude-fan, @claude")
    [body] = fake.comments()
    assert "@claude" not in body
    o.comment(fake.client(), REPO, 1, "nudge x", "look")
    assert fake.comments()[1] == "<!-- claude-orchestrator: nudge x -->\n@claude, look"


def test_dry_run_changes_nothing():
    fake = FakeGitHub()
    watched(fake, [comment(11, "human", "2026-12-22T11:00:00Z", "Please"),
                   status(10, 100, "2026-12-22T11:00:30Z")],
            [run(100, conclusion="failure", created="2026-12-22T11:00:00Z")])
    o, _ = make(fake, dry=True)
    o.poll()
    assert fake.writes() == []
    assert any(a.startswith("rerun") for a in o.actions)

    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [])
    o, _ = make(fake, dry=True, merge=True, settlePolls=0)
    o.poll()
    o.advance_merges()
    assert [w for w in fake.writes() if w[0] != "POST" or w[1] != "/graphql"] == []
    assert any(a.startswith("merge") for a in o.actions)
    m = o.state.merges[f"{REPO}#5"]
    assert m["phase"] == "done" and m["dry"]

    # Turning actions on, the approval the dry run saw is merged for real
    o.config.dry_run = False
    o.poll()
    assert not o.state.merges[f"{REPO}#5"]["dry"]


def test_state_survives_a_restart(tmp_path):
    fake = FakeGitHub()
    approved_pull(fake)
    fake.replace("GET", f"{R}/issues/1/comments", [status(10, 400, "2026-12-22T11:58:00Z")])
    fake.replace("GET", f"{R}/actions/runs/400", run(400, status_="in_progress", conclusion=None))
    variables(fake)
    config = parse({"repositories": [{"repo": REPO, "namespace": "ns", "merge": True}], "dryRun": False})
    path = str(tmp_path / "state.json")
    Orchestrator(config, lambda r: fake.client(), State(path), Clock(NOW)).poll()
    again = Orchestrator(config, lambda r: fake.client(), State(path), Clock(NOW))
    assert again.state.merges[f"{REPO}#5"]["phase"] == "agent"


@pytest.mark.parametrize("bad", [{"repo": "../x", "namespace": "ns"}, {"repo": "a/b/c", "namespace": "ns"},
                                 {"repo": "a/b", "namespace": "Not_A_Namespace"}])
def test_config_rejects_bad_repositories(bad):
    with pytest.raises(ValueError):
        parse({"repositories": [bad]})


# --- where the repository is managed, its RUNNER_PREFIX


def unanswered(fake):
    watched(fake, [status(10, 100, "2026-12-22T09:00:00Z", handled="2026-12-22T09:30:00Z"),
                   comment(11, "human", "2026-12-22T11:00:00Z", "Please also update the README")],
            [run(100, created="2026-12-22T09:00:00Z")])


@pytest.mark.parametrize("repository, organisation, prefix, acts", [
    (None, None, "local", True),  # neither set, the kind cluster's
    ("", None, "local", True),  # empty, the kind cluster's
    ("local", None, "local", True),
    (None, "", "local", True),
    ("aws", None, "local", False),  # the repository's, no organisation's
    ("aws", None, "aws", True),
    (None, "aws", "local", False),  # the organisation's
    (None, "aws", "aws", True),
    ("local", "aws", "local", True),  # the repository's wins over the organisation's
    ("local", "aws", "aws", False),
    (None, None, "aws", False),
    (None, None, "", True),  # runnerPrefix "" is local too
])
def test_acts_only_where_runner_prefix_points(repository, organisation, prefix, acts, caplog):
    fake = FakeGitHub()
    unanswered(fake)
    variables(fake, repository, organisation)
    o, _ = make(fake, runnerPrefix=prefix)
    caplog.set_level("INFO")
    o.poll()
    assert bool(fake.writes()) == acts
    if not acts:
        # Nothing about its issues is even read
        assert not [r for r in fake.requests if "/issues" in r[1]]
        assert "managed by the aws cluster's server, not acting" in caplog.text or \
            "managed by the local cluster's server, not acting" in caplog.text


@pytest.mark.parametrize("failure", ["repository", "organisation"])
def test_an_unreadable_runner_prefix_means_no_action(failure, caplog):
    fake = FakeGitHub()
    unanswered(fake)
    o, _ = make(fake)
    if failure == "repository":
        # e.g. the App hasn't been given Variables: read
        fake.replace("GET", f"{R}/actions/variables/RUNNER_PREFIX",
                     {"message": "Resource not accessible by integration"}, status=403)
    else:
        variables(fake, organisation="local", status=500)
    o.poll()
    assert fake.writes() == []
    assert "couldn't read its RUNNER_PREFIX, not acting" in caplog.text


def test_a_switch_between_polls_is_logged_once(caplog):
    fake = FakeGitHub()
    watched(fake, [])
    o, _ = make(fake)
    caplog.set_level("INFO")

    def moves():
        return [r.getMessage() for r in caplog.records if "RUNNER_PREFIX is" in r.getMessage()]

    o.poll()
    o.poll()
    assert moves() == [f"{REPO}: RUNNER_PREFIX is local, managed by this, the local cluster's server"]
    variables(fake, organisation="aws")
    o.poll()
    o.poll()
    o.advance_merges()
    assert moves()[1:] == [f"{REPO}: RUNNER_PREFIX is aws, managed by the aws cluster's server, not acting"]
    variables(fake, repository="local", organisation="aws")
    o.poll()
    o.poll()
    assert len(moves()) == 3


def test_a_switch_before_the_merge_stops_it():
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [run(200, name="CI", event="push", path=".github/workflows/ci.yaml", workflow_id=2)])
    o, _ = make(fake, merge=True)
    o.poll()
    m = o.state.merges[f"{REPO}#5"]
    assert m["phase"] == "checks" and m["settled"]

    # The checks pass, then, read just before the PUT, RUNNER_PREFIX is aws
    real = o.manages
    calls = []

    def switch(gh, repo):
        calls.append(repo)
        if len(calls) == 2:
            variables(fake, organisation="aws")
        return real(gh, repo)

    o.manages = switch
    fake.requests.clear()
    o.advance_merges()
    assert len(calls) == 2
    assert fake.writes() == [] and m["phase"] == "merge"
    # Managed elsewhere, it's left as it is, no merge and no comment
    o.advance_merges()
    o.poll()
    assert fake.writes() == [] and o.state.merges[f"{REPO}#5"] is m and m["phase"] == "merge"


def test_a_merge_left_while_managed_elsewhere_starts_again_from_its_approval():
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [])
    o, _ = make(fake, merge=True)
    o.poll()
    old = o.state.merges[f"{REPO}#5"]
    variables(fake, organisation="aws")
    o.poll()
    assert o.state.merges[f"{REPO}#5"] is old
    # Back again: the other server may have merged it since, the merge is started again from GitHub's approval
    variables(fake)
    o.poll()
    new = o.state.merges[f"{REPO}#5"]
    assert new is not old and new["phase"] in ("agent", "checks")


def test_a_merge_watched_after_merging_is_still_watched_after_a_round_trip():
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [])
    fake.replace("PUT", f"{R}/pulls/5/merge", {"sha": MERGE_SHA, "merged": True})
    runs_on(fake, MERGE_SHA, [run(300, status_="in_progress", conclusion=None, name="CD", event="push")])
    o, _ = make(fake, merge=True)
    o.poll()
    m = o.state.merges[f"{REPO}#5"]
    for _ in range(6):
        o.advance_merges()
    assert m["phase"] == "watch"
    variables(fake, organisation="aws")
    o.poll()
    variables(fake)
    o.poll()
    assert o.state.merges[f"{REPO}#5"] is m


def test_runner_prefix_config():
    assert parse({"repositories": []}).runner_prefix == "local"
    assert parse({"repositories": [], "runnerPrefix": ""}).runner_prefix == "local"
    assert parse({"repositories": [], "runnerPrefix": "aws"}).runner_prefix == "aws"
    with pytest.raises(ValueError):
        parse({"repositories": [], "runnerPrefix": "not a prefix"})


def test_this_repositorys_components_file_is_one_the_server_reads():
    """.github/merge-components.json, bin/ci-merge-components.sh checks it is bin/ci-changes.sh's groups, issue #189."""
    import os
    path = os.path.join(os.path.dirname(__file__), "..", "..", "..", ".github", "merge-components.json")
    with open(path, "rb") as f:
        raw = f.read()
    fake = FakeGitHub()
    components_file(fake, raw)
    o, _ = make(fake)
    components = o.components(fake.client(), REPO, ".github/merge-components.json", "main")
    assert {"claude_orchestrator", "arc_runner_image", "ci_scripts"} <= set(components)
    assert any(r.search("images/claude-orchestrator/claude_orchestrator/orchestrator.py")
               for r in components["claude_orchestrator"])
    assert not any(r.search("README.md") for rs in components.values() for r in rs)
