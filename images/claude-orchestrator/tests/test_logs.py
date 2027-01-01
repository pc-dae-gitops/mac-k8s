"""The JSON log format, issue #252."""

import io
import json
import logging

import pytest

from claude_orchestrator import logs
from claude_orchestrator.github import GitHubError, Response
from claude_orchestrator.kube import KubeError


@pytest.fixture
def captured():
    stream = io.StringIO()
    handler = logging.StreamHandler(stream)
    handler.setFormatter(logs.JsonFormatter())
    logger = logging.getLogger("claude_orchestrator.scheduler")
    logger.addHandler(handler)
    logger.setLevel(logging.DEBUG)
    yield logger, lambda: [json.loads(line) for line in stream.getvalue().splitlines()]
    logger.removeHandler(handler)


def test_an_info_line_has_time_level_logger_and_message(captured):
    logger, lines = captured
    logger.info("watching %s", "example/repository")
    [line] = lines()
    assert set(line) == {"time", "level", "logger", "message"}
    assert line["level"] == "INFO" and line["logger"] == "claude_orchestrator.scheduler"
    assert line["message"] == "watching example/repository"
    assert line["time"].endswith("Z") and len(line["time"]) == len("2027-01-01T00:00:00.000Z")


def test_an_explicit_event_is_kept_at_any_level(captured):
    logger, lines = captured
    logger.info("raised", extra={"event": "give_up_issue"})
    logger.warning("gave up", extra={"event": "merge_give_up"})
    assert [line["event"] for line in lines()] == ["give_up_issue", "merge_give_up"]


def test_a_github_or_kube_error_argument_is_its_event(captured):
    logger, lines = captured
    logger.warning("couldn't read: %s", GitHubError("GET", "https://api.github.com/x", Response(500, b"{}", {})))
    logger.error("couldn't act: %s", KubeError("GET", "/api/v1/x", 403, {}))
    assert [line["event"] for line in lines()] == ["github_error", "kube_error"]


def test_a_warning_without_one_gets_its_modules_event(captured):
    logger, lines = captured
    logger.warning("something odd")
    logger.error("something wrong")
    assert [line["event"] for line in lines()] == ["scheduler_warning", "scheduler_error"]


def test_an_exception_is_in_the_same_line(captured):
    logger, lines = captured
    try:
        raise RuntimeError("boom\nsecond line")
    except RuntimeError:
        logger.exception("the tick failed", extra={"event": "poll_exception"})
    [line] = lines()
    assert line["level"] == "ERROR" and line["event"] == "poll_exception"
    assert line["exception"].startswith("Traceback (most recent call last)")
    assert "RuntimeError: boom" in line["exception"]


def test_a_message_with_quotes_and_newlines_is_one_valid_line(captured):
    logger, lines = captured
    logger.info('a "quoted"\nmessage é')
    [line] = lines()
    assert line["message"] == 'a "quoted"\nmessage é'


@pytest.mark.parametrize("value, expected", [(None, "text"), ("", "text"), ("json", "json"), (" JSON ", "json"),
                                             ("text", "text")])
def test_log_format(value, expected, monkeypatch):
    monkeypatch.delenv("LOG_FORMAT", raising=False)
    assert logs.log_format(value) == expected


def test_log_format_from_the_environment(monkeypatch):
    monkeypatch.setenv("LOG_FORMAT", "json")
    assert logs.log_format() == "json"


def test_an_unknown_log_format_is_refused():
    with pytest.raises(ValueError, match="xml"):
        logs.log_format("xml")


def test_setup_json_logs_json(capsys):
    root = logging.getLogger()
    before = root.handlers[:], root.level
    try:
        logs.setup("INFO", "json")
        logging.getLogger("claude_orchestrator").warning("hello", extra={"event": "test_event"})
        line = json.loads(capsys.readouterr().err.strip().splitlines()[-1])
        assert (line["message"], line["event"], line["level"]) == ("hello", "test_event", "WARNING")
    finally:
        root.handlers[:], _ = before
        root.setLevel(before[1])
