"""The session store's API, served on a local port, with a fake TokenReview."""

import gzip
import http.client
import os
import socket
import threading
import uuid

import pytest

from claude_orchestrator.config import parse
from claude_orchestrator.orchestrator import Orchestrator, State, iso, parse_time
from claude_orchestrator.sessions import SessionStore, TokenReviewer, serve

from .fake import FakeGitHub

AUDIENCE = "claude-session-store"
# token: the TokenReview's answer, as the API server gives it
TOKENS = {
    "runner-token": {"authenticated": True, "audiences": [AUDIENCE],
                     "user": {"username": "system:serviceaccount:claude-example-repository:claude-runner-sa"}},
    "other-runner": {"authenticated": True, "audiences": [AUDIENCE],
                     "user": {"username": "system:serviceaccount:claude-other-repository:claude-runner-sa"}},
    "other-sa": {"authenticated": True, "audiences": [AUDIENCE],
                 "user": {"username": "system:serviceaccount:claude-example-repository:default"}},
    # A token for the Kubernetes API, without the store's audience
    "api-token": {"authenticated": False, "error": "token audiences don't match"},
    "no-audience": {"authenticated": True, "audiences": ["https://kubernetes.default.svc"],
                    "user": {"username": "system:serviceaccount:claude-example-repository:claude-runner-sa"}},
}


@pytest.fixture
def store(tmp_path):
    config = parse({
        "repositories": [{"repo": "example/repository", "namespace": "claude-example-repository"},
                         {"repo": "example/other", "namespace": "claude-other-repository"}],
        "maxSessionMB": 1,
    })
    reviews = []

    def api(body):
        reviews.append(body)
        assert body["spec"]["audiences"] == [AUDIENCE]
        return {"status": TOKENS.get(body["spec"]["token"], {"authenticated": False})}

    sessions = SessionStore(str(tmp_path / "sessions"))
    server = serve(config, sessions, TokenReviewer(AUDIENCE, api), port=0)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    yield server.server_address[1], sessions, reviews, config
    server.shutdown()


def request(port, method, path, token="runner-token", body=None, headers=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    h = dict(headers or {})
    if token:
        h["Authorization"] = f"Bearer {token}"
    conn.request(method, path, body=body, headers=h)
    r = conn.getresponse()
    data = r.read()
    conn.close()
    return r.status, dict(r.getheaders()), data


def session(text="{}\n"):
    return gzip.compress(text.encode())


def put(port, path, body, sid=None, token="runner-token", run="123"):
    return request(port, "PUT", path, token, body,
                   {"Claude-Session-Id": sid or str(uuid.uuid4()), "Claude-Agent-Run-Id": run})


def test_round_trip(store):
    port, sessions, _, _ = store
    sid = str(uuid.uuid4())
    first = session('{"sessionId":"x","n":1}\n')
    assert put(port, "/v1/sessions/example/repository/12", first, sid)[0] == 204
    status, headers, data = request(port, "GET", "/v1/sessions/example/repository/12")
    assert status == 200 and data == first and headers["Claude-Session-Id"] == sid

    # A newer session replaces it, only the latest is kept
    sid2 = str(uuid.uuid4())
    second = session('{"n":2}\n')
    assert put(port, "/v1/sessions/Example/Repository/12", second, sid2)[0] == 204
    status, headers, data = request(port, "GET", "/v1/sessions/example/repository/12")
    assert (status, data, headers["Claude-Session-Id"]) == (200, second, sid2)
    # Not the GET's snapshot, a hidden file it may not have removed yet
    files = sorted(f for f in os.listdir(os.path.join(sessions.directory, "example", "repository"))
                   if not f.startswith("."))
    assert files == [f"12.{sid2}.gz", "12.json"]


def test_404_when_there_is_no_session(store):
    port, *_ = store
    assert request(port, "GET", "/v1/sessions/example/repository/13")[0] == 404


def test_another_namespaces_token_gets_403(store):
    port, *_ = store
    assert request(port, "GET", "/v1/sessions/example/repository/12", token="other-runner")[0] == 403
    assert put(port, "/v1/sessions/example/repository/12", session(), token="other-runner")[0] == 403
    # It can use its own repository's
    assert put(port, "/v1/sessions/example/other/12", session(), token="other-runner")[0] == 204
    # Another ServiceAccount in the runner's namespace can't
    assert request(port, "GET", "/v1/sessions/example/repository/12", token="other-sa")[0] == 403


def test_a_token_without_the_audience_gets_403(store):
    port, *_ = store
    for token in ("api-token", "no-audience", "made-up"):
        assert request(port, "GET", "/v1/sessions/example/repository/12", token=token)[0] == 403
    assert request(port, "GET", "/v1/sessions/example/repository/12", token=None)[0] == 401


@pytest.mark.parametrize("path", [
    "/v1/sessions/example/repository/..",
    "/v1/sessions/example/../12",
    "/v1/sessions/../repository/12",
    "/v1/sessions/example/repository/12/..",
    "/v1/sessions/example/repository/1.2",
    "/v1/sessions/example/repository/%2e%2e",
    "/v1/sessions/example/repository/-1",
    "/v1/sessions/example/repo%2Fsitory/12",
    "/v1/sessions/example/repository/12345678901",
])
def test_path_traversal_is_rejected(store, path):
    port, sessions, reviews, _ = store
    status, _, _ = put(port, path, session())
    assert status in (400, 404)
    assert request(port, "GET", path)[0] in (400, 404)
    # Rejected before the token is even checked, and nothing was written
    assert reviews == []
    assert not os.path.exists(sessions.directory) or not any(
        f for _, _, files in os.walk(sessions.directory) for f in files)


def test_an_oversized_body_is_rejected(store):
    """Refused on its Content-Length, before the body is read, as curl sends it, so a client's large session isn't
    read into the store at all."""
    port, sessions, _, _ = store
    with socket.create_connection(("127.0.0.1", port), timeout=10) as conn:
        conn.sendall(("PUT /v1/sessions/example/repository/12 HTTP/1.1\r\nHost: x\r\n"
                      "Authorization: Bearer runner-token\r\n"
                      f"Claude-Session-Id: {uuid.uuid4()}\r\nContent-Length: {1024 * 1024 + 1}\r\n\r\n").encode())
        assert conn.recv(100).startswith(b"HTTP/1.1 413 ")
    # Sent in full, the connection is closed early, a broken pipe for the client, or the 413
    try:
        status = put(port, "/v1/sessions/example/repository/12", os.urandom(1024 * 1024 + 1))[0]
    except (BrokenPipeError, ConnectionResetError):
        status = 413
    assert status == 413
    assert request(port, "GET", "/v1/sessions/example/repository/12")[0] == 404


def test_bad_ids_and_bodies_are_rejected(store):
    port, *_ = store
    path = "/v1/sessions/example/repository/12"
    assert put(port, path, session(), sid="not-a-uuid")[0] == 400
    assert put(port, path, session(), sid=str(uuid.uuid4()).upper())[0] == 400
    assert put(port, path, session(), run="12; rm")[0] == 400
    assert put(port, path, b"not gzipped")[0] == 400
    assert request(port, "GET", path)[0] == 404


def test_token_reviews_are_cached():
    calls = []

    def api(body):
        calls.append(body)
        return {"status": TOKENS["runner-token"]}

    now = [0.0]
    reviewer = TokenReviewer(AUDIENCE, api, clock=lambda: now[0])
    assert reviewer.review("runner-token") == ("claude-example-repository", "claude-runner-sa")
    assert reviewer.review("runner-token") == ("claude-example-repository", "claude-runner-sa")
    assert len(calls) == 1
    now[0] = 61
    reviewer.review("runner-token")
    assert len(calls) == 2


def test_a_failing_token_review_refuses():
    def api(body):
        raise OSError("API server unreachable")

    assert TokenReviewer(AUDIENCE, api).review("runner-token") is None


def test_sessions_of_issues_closed_long_ago_are_removed(store):
    port, sessions, _, config = store
    for number in (1, 2, 3, 4):
        assert put(port, f"/v1/sessions/example/repository/{number}", session())[0] == 204
    now = parse_time("2026-12-22T12:00:00Z")
    fake = FakeGitHub()
    r = "/repos/example/repository/issues"
    fake.on("GET", f"{r}/1", {"state": "closed", "closed_at": iso(now - 31 * 86400)})
    fake.on("GET", f"{r}/2", {"state": "closed", "closed_at": iso(now - 5 * 86400)})
    fake.on("GET", f"{r}/3", {"state": "open", "closed_at": None})
    fake.on("GET", f"{r}/4", {"message": "Server Error"}, status=500)
    Orchestrator(config, lambda repo: fake.client(), State(None), lambda: now).clean_sessions(sessions)
    left = sorted(n for _, _, n, _ in sessions.sessions())
    assert left == ["2", "3", "4"]


def test_healthz(store):
    port, *_ = store
    assert request(port, "GET", "/healthz", token=None)[0] == 200


def test_store_serves_whatever_the_runner_prefix(tmp_path):
    """The session store doesn't read RUNNER_PREFIX: a server whose repositories are managed by the other cluster's
    server still serves its own cluster's runners, its NetworkPolicy and TokenReview keep the others out."""
    config = parse({"repositories": [{"repo": "example/repository", "namespace": "claude-example-repository"}],
                    "runnerPrefix": "aws"})
    fake = FakeGitHub()  # every GitHub read fails, as when RUNNER_PREFIX can't be read
    o = Orchestrator(config, lambda repo: fake.client(), State(None))
    o.poll()
    assert fake.writes() == []

    def api(body):
        return {"status": TOKENS.get(body["spec"]["token"], {"authenticated": False})}

    server = serve(config, SessionStore(str(tmp_path / "sessions")), TokenReviewer(AUDIENCE, api), port=0)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        port = server.server_address[1]
        body = session('{"n":1}\n')
        assert put(port, "/v1/sessions/example/repository/12", body)[0] == 204
        status, _, data = request(port, "GET", "/v1/sessions/example/repository/12")
        assert (status, data) == (200, body)
    finally:
        server.shutdown()
