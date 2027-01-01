"""The issues the orchestrator raises for the agent when it gives up, issue #252."""

import pytest

from claude_orchestrator.config import parse
from claude_orchestrator.orchestrator import GIVE_UP_MARKER, Orchestrator, State

from .fake import API, ORCHESTRATOR, REPO, FakeGitHub, comment, issue, run
from .test_orchestrator import (ANSWERED, AUTHORISED, NOW, R, SHA, alert_watched, approved_pull, firing, held_back,
                                job, make, queued_ci, runs_on, status, watched)


def raised(fake):
    """The issues it raised, their request bodies."""
    return [b for m, path, b in fake.writes() if m == "POST" and path == f"{R}/issues"]


def labelled(fake):
    return [path for m, path, b in fake.writes() if m == "POST" and path.endswith("/labels")]


def failed_run(fake, attempt=3, rid=100, comments=()):
    working = status(10, rid, "2026-12-22T11:00:00Z")
    watched(fake, [working, *comments], [run(rid, conclusion="failure", attempt=attempt, created="2026-12-22T11:00:00Z")])


def still_firing(fake, extra=()):
    earlier = [comment(30 + i, ORCHESTRATOR, "2026-12-22T11:00:00Z",
                       f"<!-- claude-orchestrator: nudge still-firing 20-{i} -->\n@claude, still firing", "Bot")
               for i in (1, 2, 3)]
    alert_watched(fake, [ANSWERED, firing(), *earlier, *extra])


# --- each give-up raises an issue, labelled, with the origin marker, and its notice links it


def check_issue(body, kind, number=1):
    assert f"<!-- claude-origin: {REPO}#{number} -->" in body
    assert f"{GIVE_UP_MARKER}{kind} {REPO}#{number} -->" in body
    assert "@claude" not in body
    assert "report-origin" in body


def test_a_queued_run_past_max_reruns_raises_an_issue():
    fake = FakeGitHub()
    held_back(fake, [AUTHORISED, job(2, "claude / agent")], attempt=3)
    o, _ = make(fake)
    o.poll()
    [body] = raised(fake)
    assert body["title"] == "An agent run on #1 is stuck queued"
    check_issue(body["body"], "queuedRerun")
    assert "gh run view 101" in body["body"] and "has been queued since 2026-12-22T11:00:10Z" in body["body"]
    assert labelled(fake) == [f"{R}/issues/999/labels"]
    assert f"{API}/created" in fake.comments()[-1]

    # The next poll finds the same stuck run, it raises nothing more
    fake.requests.clear()
    o.poll()
    assert raised(fake) == [] and labelled(fake) == []


def test_a_failed_run_past_max_reruns_raises_an_issue_and_the_nudge_links_it():
    fake = FakeGitHub()
    failed_run(fake)
    o, _ = make(fake)
    o.poll()
    [body] = raised(fake)
    assert body["title"] == "The agent's runs on #1 keep failing"
    check_issue(body["body"], "failedRerun")
    assert "gh run view 100 --log-failed" in body["body"] and "maxReruns allows, 2" in body["body"]
    [nudge] = fake.comments()
    assert nudge.startswith("<!-- claude-orchestrator: nudge run-100 -->\n@claude, ")
    assert f"look into it on {API}/created" in nudge


def test_a_failed_run_under_max_reruns_is_rerun_not_raised():
    fake = FakeGitHub()
    failed_run(fake, attempt=1)
    o, _ = make(fake)
    o.poll()
    assert raised(fake) == []


def test_an_alert_still_firing_past_alert_renudge_max_raises_an_issue():
    fake = FakeGitHub()
    still_firing(fake)
    o, _ = make(fake)
    o.poll()
    [body] = raised(fake)
    assert body["title"] == "The alert on #1 is still firing after the agent's fixes"
    check_issue(body["body"], "stillFiring")
    [notice] = fake.comments()
    assert notice.startswith("<!-- claude-orchestrator: notice still-firing -->\n")
    assert "A human should look" in notice and f"look into it on {API}/created" in notice


def test_a_merge_still_waiting_for_the_agent_at_merge_give_up_minutes_raises_an_issue():
    fake = FakeGitHub()
    approved_pull(fake)
    fake.replace("GET", f"{R}/issues/1/comments", [status(10, 400, "2026-12-22T11:58:00Z")])
    fake.replace("GET", f"{R}/actions/runs/400", run(400, status_="in_progress", conclusion=None))
    runs_on(fake, SHA, [])
    o, clock = make(fake, merge=True)
    o.poll()
    clock.now = NOW + 360 * 60 + 1
    o.advance_merges()
    [body] = raised(fake)
    assert body["title"] == "The merge of #5 gave up after 360 minutes"
    check_issue(body["body"], "merge", 5)
    assert "`human` approved #5" in body["body"] and "@human" not in body["body"]
    assert "the Claude agent was still working on it" in body["body"]
    assert f"look into it on {API}/created" in fake.comments()[-1]


def test_a_merge_still_waiting_for_runs_at_merge_give_up_minutes_raises_an_issue():
    fake = FakeGitHub()
    approved_pull(fake)
    runs_on(fake, SHA, [queued_ci("in_progress")])
    o, clock = make(fake, merge=True)
    o.poll()
    clock.now = NOW + 361 * 60
    o.advance_merges()
    [body] = raised(fake)
    check_issue(body["body"], "merge", 5)
    assert "workflow runs on it were still going" in body["body"] and "CI" in body["body"]
    # The pull request's comment and the closed issue's both link it
    assert f"look into it on {API}/created" in fake.comments()[-2]
    assert f"look into it on {API}/created" in fake.comments()[-1]
    # Still going on later polls, it gave up once
    o.advance_merges()
    assert len(raised(fake)) == 1


# --- one issue per kind and issue or pull request


def with_record(o, kind="failedRerun", number=1, issue_number=50, event="run-99-3"):
    o.state.data["giveUps"] = {f"{kind} {REPO}#{number}".lower(): {
        "event": event, "issue": issue_number, "url": f"https://github.com/{REPO}/issues/{issue_number}", "at": ""}}


def test_a_give_up_while_its_issue_is_open_nudges_the_agent_on_it():
    fake = FakeGitHub()
    failed_run(fake)
    fake.replace("GET", f"{R}/issues/50", dict(issue(50), state="open"))
    o, _ = make(fake)
    with_record(o)
    o.poll()
    assert raised(fake) == []
    nudge = next(b for b in fake.comments() if "nudge give-up" in b)
    assert nudge.startswith("<!-- claude-orchestrator: nudge give-up run-100-3 -->\n@claude, ")
    assert ("POST", f"{R}/issues/50/comments") in [(m, p) for m, p, _ in fake.writes()]
    assert "issues/50" in next(b for b in fake.comments() if "nudge run-100" in b)
    assert o.state.data["giveUps"][f"failedrerun {REPO}#1".lower()]["event"] == "run-100-3"


def test_a_give_up_soon_after_its_issue_closed_reopens_it():
    fake = FakeGitHub()
    failed_run(fake)
    fake.replace("GET", f"{R}/issues/50", dict(issue(50), state="closed", closed_at="2026-12-22T06:00:00Z"))
    o, _ = make(fake)
    with_record(o)
    o.poll()
    assert raised(fake) == []
    assert ("PATCH", f"{R}/issues/50", {"state": "open"}) in fake.writes()
    assert any(b.startswith("<!-- claude-orchestrator: nudge give-up run-100-3 -->\n@claude, ")
               for b in fake.comments())


def test_a_give_up_long_after_its_issue_closed_raises_a_new_one():
    fake = FakeGitHub()
    failed_run(fake)
    fake.replace("GET", f"{R}/issues/50", dict(issue(50), state="closed", closed_at="2026-12-20T06:00:00Z"))
    o, _ = make(fake)
    with_record(o)
    o.poll()
    assert len(raised(fake)) == 1
    assert not any(m == "PATCH" for m, _, _ in fake.writes())
    assert o.state.data["giveUps"][f"failedrerun {REPO}#1".lower()]["issue"] == 999


def test_reopen_hours_zero_never_reopens():
    fake = FakeGitHub()
    failed_run(fake)
    fake.replace("GET", f"{R}/issues/50", dict(issue(50), state="closed", closed_at="2026-12-22T11:00:00Z"))
    o, _ = make(fake, giveUpIssues={"reopenHours": 0})
    with_record(o)
    o.poll()
    assert len(raised(fake)) == 1


def test_the_same_event_again_does_nothing():
    fake = FakeGitHub()
    failed_run(fake)
    o, _ = make(fake)
    with_record(o, event="run-100-3")
    o.poll()
    assert raised(fake) == []
    assert not any("give-up" in b.split("\n")[0] for b in fake.comments())


def test_a_give_up_issue_never_raises_another():
    fake = FakeGitHub()
    body = f"Gave up.\n<!-- claude-origin: {REPO}#7 -->\n{GIVE_UP_MARKER}failedRerun {REPO}#7 -->\n"
    working = status(10, 100, "2026-12-22T11:00:00Z")
    watched(fake, [working], [run(100, conclusion="failure", attempt=3, created="2026-12-22T11:00:00Z")],
            issues=[issue(1, body=body)])
    o, _ = make(fake)
    o.poll()
    assert raised(fake) == []
    # The agent is still nudged, as before
    assert fake.comments()[0].startswith("<!-- claude-orchestrator: nudge run-100 -->")


# --- the cap and turning it off


def test_at_most_max_per_day_issues_a_day():
    fake = FakeGitHub()
    failed_run(fake)
    o, clock = make(fake, giveUpIssues={"maxPerDay": 1})
    o.state.data["giveUpsDay"] = {"day": "2026-12-22", "count": 1}
    o.poll()
    assert raised(fake) == []
    # The nudge is still posted, without a link
    [nudge] = fake.comments()
    assert "look into it" not in nudge

    # A new day, UTC, it raises it
    fake.requests.clear()
    o2 = Orchestrator(o.config, o.client, State(None), clock, sleep=lambda s: None)
    o2.state.data["giveUpsDay"] = {"day": "2026-12-21", "count": 5}
    o2.poll()
    assert len(raised(fake)) == 1
    assert o2.state.data["giveUpsDay"] == {"day": "2026-12-22", "count": 1}


def test_max_per_day_counts_reopens_and_nudges():
    fake = FakeGitHub()
    failed_run(fake)
    fake.replace("GET", f"{R}/issues/50", dict(issue(50), state="open"))
    o, _ = make(fake, giveUpIssues={"maxPerDay": 2})
    with_record(o)
    o.state.data["giveUpsDay"] = {"day": "2026-12-22", "count": 2}
    o.poll()
    assert not any("give-up" in b.split("\n")[0] for b in fake.comments())


@pytest.mark.parametrize("settings", [
    {"enabled": False},
    {"kinds": {"failedRerun": False}},
])
def test_a_give_up_kind_turned_off_raises_nothing(settings):
    fake = FakeGitHub()
    failed_run(fake)
    o, _ = make(fake, giveUpIssues=settings)
    o.poll()
    assert raised(fake) == []
    assert fake.comments()[0].startswith("<!-- claude-orchestrator: nudge run-100 -->")


def test_other_kinds_stay_on_when_one_is_off():
    fake = FakeGitHub()
    still_firing(fake)
    o, _ = make(fake, giveUpIssues={"kinds": {"failedRerun": False, "merge": False}})
    o.poll()
    assert len(raised(fake)) == 1


def test_a_dry_run_raises_nothing():
    fake = FakeGitHub()
    failed_run(fake)
    o, _ = make(fake, dry=True)
    o.poll()
    assert fake.writes() == []
    assert any(a.startswith(f"raise an issue on {REPO}") for a in o.actions)
    assert "giveUps" not in o.state.data or not o.state.data["giveUps"]


def test_a_dry_run_with_an_open_issue_records_nothing():
    fake = FakeGitHub()
    failed_run(fake)
    fake.replace("GET", f"{R}/issues/50", dict(issue(50), state="open"))
    o, _ = make(fake, dry=True)
    with_record(o)
    o.poll()
    assert fake.writes() == []
    assert o.state.data["giveUps"][f"failedrerun {REPO}#1".lower()]["event"] == "run-99-3"


@pytest.mark.parametrize("settings, error", [
    ({"maxPerDay": -1}, "maxPerDay"),
    ({"maxPerDay": True}, "maxPerDay"),
    ({"reopenHours": "1"}, "reopenHours"),
    ({"enabled": "yes"}, "enabled"),
    ({"kinds": {"other": True}}, "other"),
    ({"kinds": {"merge": 1}}, "merge"),
    ({"unknown": 1}, "unknown"),
])
def test_invalid_give_up_settings_are_refused(settings, error):
    with pytest.raises(ValueError, match=error):
        parse({"repositories": [], "giveUpIssues": settings})


def test_give_up_settings_default_on():
    settings = parse({"repositories": []}).give_up_issues
    assert settings.enabled and settings.max_per_day == 10 and settings.reopen_hours == 24
    assert all(settings.on(k) for k in ("merge", "queuedRerun", "failedRerun", "stillFiring"))


# --- review of #255: a failed label is retried, a gone issue is replaced


def test_a_failed_label_is_retried_on_the_next_poll():
    fake = FakeGitHub()
    still_firing(fake)
    # Fails when it raises the issue, and again when the poll retries it at its end
    fake.on("POST", f"{R}/issues/999/labels", {"message": "Server Error"}, status=500)
    fake.on("POST", f"{R}/issues/999/labels", {"message": "Server Error"}, status=500)
    fake.on("POST", f"{R}/issues/999/labels", [{"name": "claude"}])
    o, _ = make(fake)
    o.poll()
    assert len(raised(fake)) == 1 and labelled(fake) == [f"{R}/issues/999/labels"] * 2
    record = o.state.data["giveUps"][f"stillfiring {REPO}#1".lower()]
    assert record["labelled"] is False

    # The notice was posted, so the still-firing path doesn't call again: the poll retries the label itself
    fake.requests.clear()
    notice = comment(40, ORCHESTRATOR, "2026-12-22T12:00:00Z", fake_notice(), "Bot")
    still_firing(fake, [notice])
    o.poll()
    assert raised(fake) == [] and labelled(fake) == [f"{R}/issues/999/labels"]
    assert record["labelled"] is True

    # Labelled, it isn't labelled again
    fake.requests.clear()
    o.poll()
    assert labelled(fake) == []


def fake_notice():
    return "<!-- claude-orchestrator: notice still-firing -->\nThe alert on #1 is still firing."


def test_the_same_event_retries_a_failed_label():
    fake = FakeGitHub()
    failed_run(fake)
    o, _ = make(fake)
    with_record(o, event="run-100-3")
    o.state.data["giveUps"][f"failedrerun {REPO}#1".lower()].update(labelled=False, repo=REPO)
    url = o.raise_give_up(fake.client(), REPO, 1, "failedRerun", "run-100-3", "t", "e")
    assert url.endswith("/issues/50") and labelled(fake) == [f"{R}/issues/50/labels"]


@pytest.mark.parametrize("status_", [404, 410])
def test_an_unlabelled_issue_that_is_gone_is_forgotten_not_retried_for_ever(status_):
    fake = FakeGitHub()
    still_firing(fake)
    fake.on("POST", f"{R}/issues/999/labels", {"message": "Server Error"}, status=500)
    fake.on("POST", f"{R}/issues/999/labels", {"message": "Not Found"}, status=status_)
    o, _ = make(fake)
    o.poll()
    # Raised, the label failed, then the poll's retry found the issue gone and dropped its record
    assert len(raised(fake)) == 1 and labelled(fake) == [f"{R}/issues/999/labels"] * 2
    assert f"stillfiring {REPO}#1".lower() not in o.state.data["giveUps"]

    # No poll tries to label it again
    fake.requests.clear()
    notice = comment(40, ORCHESTRATOR, "2026-12-22T12:00:00Z", fake_notice(), "Bot")
    still_firing(fake, [notice])
    o.poll()
    assert labelled(fake) == []


@pytest.mark.parametrize("status_", [404, 410])
def test_the_same_event_replaces_an_unlabelled_issue_that_is_gone(status_):
    fake = FakeGitHub()
    failed_run(fake)
    fake.on("POST", f"{R}/issues/50/labels", {"message": "Not Found"}, status=status_)
    o, _ = make(fake)
    with_record(o, event="run-100-3")
    o.state.data["giveUps"][f"failedrerun {REPO}#1".lower()].update(labelled=False, repo=REPO)
    url = o.raise_give_up(fake.client(), REPO, 1, "failedRerun", "run-100-3", "t", "e")
    assert url == f"{API}/created" and len(raised(fake)) == 1
    record = o.state.data["giveUps"][f"failedrerun {REPO}#1".lower()]
    assert (record["issue"], record["event"], record["labelled"]) == (999, "run-100-3", True)


def test_a_transient_label_failure_keeps_the_record():
    fake = FakeGitHub()
    failed_run(fake)
    fake.on("POST", f"{R}/issues/50/labels", {"message": "Server Error"}, status=502)
    o, _ = make(fake)
    with_record(o, event="run-100-3")
    o.state.data["giveUps"][f"failedrerun {REPO}#1".lower()].update(labelled=False, repo=REPO)
    url = o.raise_give_up(fake.client(), REPO, 1, "failedRerun", "run-100-3", "t", "e")
    assert url.endswith("/issues/50") and raised(fake) == []
    assert o.state.data["giveUps"][f"failedrerun {REPO}#1".lower()]["labelled"] is False


@pytest.mark.parametrize("status_", [404, 410])
def test_a_deleted_or_transferred_issue_is_replaced(status_):
    fake = FakeGitHub()
    failed_run(fake)
    fake.replace("GET", f"{R}/issues/50", {"message": "Not Found"}, status=status_)
    o, _ = make(fake)
    with_record(o)
    o.poll()
    assert len(raised(fake)) == 1
    assert o.state.data["giveUps"][f"failedrerun {REPO}#1".lower()]["issue"] == 999


def test_an_issue_it_cant_read_for_now_is_tried_again_later():
    fake = FakeGitHub()
    failed_run(fake)
    fake.replace("GET", f"{R}/issues/50", {"message": "Server Error"}, status=500)
    o, _ = make(fake)
    with_record(o)
    o.poll()
    assert raised(fake) == []
    # The record is unchanged, so the next give-up tries again
    assert o.state.data["giveUps"][f"failedrerun {REPO}#1".lower()]["event"] == "run-99-3"
