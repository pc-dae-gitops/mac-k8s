import re

import pytest

from .fake import FakeGitHub


@pytest.fixture(autouse=True)
def notices_never_start_the_agent():
    """The rule for the orchestrator's comments, in every test: each starts with its marker, and only nudges and
    reports, which start the agent, mention the trigger phrase, at the start of their second line. Issues it raises
    start the agent by their author, not the phrase, see claude-agent.yaml's authorise, so they don't mention it."""
    FakeGitHub.posted.clear()
    yield
    for body in FakeGitHub.posted:
        if any(m in body for m in ("<!-- claude-merge-watch: ", "<!-- claude-rollout-check: ",
                                   "<!-- claude-give-up: ",
                                   "<!-- claude-daily-review: ")):  # an issue it raises
            assert "@claude" not in body, body
            continue
        assert body.startswith("<!-- claude-orchestrator: "), body
        kind = re.match(r"<!-- claude-orchestrator: (\w+)", body).group(1)
        if kind in ("nudge", "report"):
            assert body.split("\n")[1].startswith("@claude, "), body
        else:
            assert "@claude" not in body, body
