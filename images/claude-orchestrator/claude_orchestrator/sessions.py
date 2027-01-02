"""The session store, and the recovery actions' route: keeps the Claude agent's latest Claude Code session for each issue and pull request, issue #116.

  GET /v1/sessions/<owner>/<repo>/<number>   200, the gzipped transcript, its id in Claude-Session-Id, or 404
  PUT /v1/sessions/<owner>/<repo>/<number>   the gzipped transcript, Claude-Session-Id and Claude-Agent-Run-Id
                                             headers, 204 once it's stored

Each request has a runner's ServiceAccount token, projected for the store's audience. A TokenReview checks it, and the
runner's namespace and ServiceAccount map, in configuration, to the one repository it may use. The transcripts hold
what the agent read, so their contents are never logged.

  POST /v1/actions/<owner>/<repo>/<number>   a recovery action, authorised the same way, see actions.py
  POST /v1/start/<owner>/<repo>/<number>     start the agent on another issue of the repository, for the agent working
                                             on <number>, authorised as the actions are, see starts.py, issue #267
  POST /v1/events/<owner>/<repo>/<number>    an event from claude-agent.yaml's notify job, authorised by a token for
                                             the events audience from the repository's general runners, see
                                             activities.py, issue #204
  GET  /v1/activities[?format=text]          the activities the scheduler knows: running, queued, paused and
  GET  /v1/activities/<owner>/<repo>/<number>  recently done, for humans and agents, no token, see activities.py
  POST /mcp                                  the MCP server's tools for the agent, issue #259, authorised as the
                                             actions are, for the repository the token maps to, see mcp_server.py
"""

import hashlib
import json
import logging
import os
import re
import ssl
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Callable, Dict, Optional, Tuple

from .config import Config, valid_repo_part

log = logging.getLogger(__name__)

UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
RUN_ID = re.compile(r"^[0-9]{0,20}$")
NUMBER = re.compile(r"^[1-9][0-9]{0,9}$")
SA_USER = re.compile(r"^system:serviceaccount:([a-z0-9-]+):([a-z0-9.-]+)$")
GZIP_MAGIC = b"\x1f\x8b"


class TokenReviewer:
    """Checks a token with the Kubernetes API's TokenReview, for the store's audience. Returns the token's namespace and
    ServiceAccount, or None. Caches each answer for a minute, by the token's hash, so a burst of requests makes one
    review."""

    def __init__(self, audience: str, api: Optional[Callable[[dict], dict]] = None, clock=time.monotonic,
                 cache_seconds: int = 60):
        self.audience = audience
        self.api = api or in_cluster_token_review
        self.clock = clock
        self.cache_seconds = cache_seconds
        self._cache: Dict[str, Tuple[float, Optional[Tuple[str, str]]]] = {}
        self._lock = threading.Lock()

    def review(self, token: str) -> Optional[Tuple[str, str]]:
        key = hashlib.sha256(token.encode()).hexdigest()
        now = self.clock()
        with self._lock:
            cached = self._cache.get(key)
            if cached and cached[0] > now:
                return cached[1]
        result = None
        try:
            status = self.api({
                "apiVersion": "authentication.k8s.io/v1",
                "kind": "TokenReview",
                "spec": {"token": token, "audiences": [self.audience]},
            }).get("status") or {}
            if status.get("authenticated") and self.audience in (status.get("audiences") or []):
                m = SA_USER.match((status.get("user") or {}).get("username", ""))
                if m:
                    result = (m.group(1), m.group(2))
        except Exception as e:  # noqa: BLE001 - a review that fails refuses the request
            log.warning("TokenReview failed: %s", e)
            return None
        with self._lock:
            if len(self._cache) > 1000:
                self._cache.clear()
            self._cache[key] = (now + self.cache_seconds, result)
        return result


SA_DIR = "/var/run/secrets/kubernetes.io/serviceaccount"


def in_cluster_token_review(body: dict) -> dict:
    host = os.environ["KUBERNETES_SERVICE_HOST"]
    port = os.environ.get("KUBERNETES_SERVICE_PORT", "443")
    with open(f"{SA_DIR}/token", encoding="utf-8") as f:
        own_token = f.read().strip()
    context = ssl.create_default_context(cafile=f"{SA_DIR}/ca.crt")
    host = f"[{host}]" if ":" in host else host
    request = urllib.request.Request(
        f"https://{host}:{port}/apis/authentication.k8s.io/v1/tokenreviews",
        data=json.dumps(body).encode(), method="POST",
        headers={"Authorization": f"Bearer {own_token}", "Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=10, context=context) as r:
        return json.loads(r.read())


class SessionStore:
    """The sessions on the volume: <dir>/<owner>/<repo>/<number>.<session id>.gz, and <number>.json, which names the
    latest. Each file is written to a temporary file and renamed, so a crash never leaves a half-written session."""

    def __init__(self, directory: str):
        self.directory = directory
        self._locks: Dict[str, threading.Lock] = {}
        self._locks_lock = threading.Lock()

    def _lock(self, key: str) -> threading.Lock:
        with self._locks_lock:
            return self._locks.setdefault(key, threading.Lock())

    def _dir(self, owner: str, repo: str) -> str:
        # Lowercase, GitHub's names aren't case sensitive
        return os.path.join(self.directory, owner.lower(), repo.lower())

    def get(self, owner: str, repo: str, number: str) -> Optional[Tuple[str, str]]:
        """The session's id and the path of its gzipped transcript, or None."""
        directory = self._dir(owner, repo)
        with self._lock(f"{directory}/{number}"):
            try:
                with open(os.path.join(directory, f"{number}.json"), encoding="utf-8") as f:
                    meta = json.load(f)
            except (OSError, ValueError):
                return None
            session_id = meta.get("sessionId", "")
            path = os.path.join(directory, f"{number}.{session_id}.gz")
            if not UUID.match(session_id) or not os.path.isfile(path):
                return None
            # A hard link, so a PUT replacing it while it's sent doesn't remove it from under the reader
            fd, snapshot = tempfile.mkstemp(dir=directory, prefix=".get-")
            os.close(fd)
            os.unlink(snapshot)
            os.link(path, snapshot)
            return session_id, snapshot

    def put(self, owner: str, repo: str, number: str, session_id: str, run_id: str, body_path: str) -> None:
        directory = self._dir(owner, repo)
        os.makedirs(directory, exist_ok=True)
        with self._lock(f"{directory}/{number}"):
            final = os.path.join(directory, f"{number}.{session_id}.gz")
            os.replace(body_path, final)
            _write_atomic(os.path.join(directory, f"{number}.json"), json.dumps({
                "sessionId": session_id, "runId": run_id, "savedAt": int(time.time())}).encode())
            for name in os.listdir(directory):
                if name.startswith(f"{number}.") and name.endswith(".gz") and name != os.path.basename(final):
                    _remove(os.path.join(directory, name))

    def temp_file(self, owner: str, repo: str) -> str:
        directory = self._dir(owner, repo)
        os.makedirs(directory, exist_ok=True)
        fd, path = tempfile.mkstemp(dir=directory, prefix=".put-")
        os.close(fd)
        return path

    def sessions(self):
        """(owner, repo, number, saved at) for every session, for clean-up."""
        if not os.path.isdir(self.directory):
            return
        for owner in os.listdir(self.directory):
            owner_dir = os.path.join(self.directory, owner)
            if not os.path.isdir(owner_dir):
                continue
            for repo in os.listdir(owner_dir):
                repo_dir = os.path.join(owner_dir, repo)
                if not os.path.isdir(repo_dir):
                    continue
                for name in os.listdir(repo_dir):
                    path = os.path.join(repo_dir, name)
                    if name.endswith(".json") and NUMBER.match(name[:-5]):
                        yield owner, repo, name[:-5], os.path.getmtime(path)
                    elif name.startswith((".put-", ".get-")) and time.time() - os.path.getmtime(path) > 3600:
                        # Left by a crash
                        _remove(path)

    def delete(self, owner: str, repo: str, number: str) -> None:
        directory = self._dir(owner, repo)
        with self._lock(f"{directory}/{number}"):
            for name in os.listdir(directory):
                if name == f"{number}.json" or (name.startswith(f"{number}.") and name.endswith(".gz")):
                    _remove(os.path.join(directory, name))


def _write_atomic(path: str, data: bytes) -> None:
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".put-")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    except BaseException:
        _remove(tmp)
        raise


def _remove(path: str) -> None:
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass


MAX_ACTION_BYTES = 16 * 1024


MAX_EVENT_BYTES = 4 * 1024
# A start request, issue #267: an issue number and a reason of at most 1000 characters
MAX_START_BYTES = 4 * 1024


MAX_MCP_BYTES = 64 * 1024


def make_handler(config: Config, store: SessionStore, reviewer: TokenReviewer, actions=None, events=None, mcp=None,
                 starter=None):
    max_bytes = config.max_session_mb * 1024 * 1024

    class Handler(BaseHTTPRequestHandler):
        server_version = "claude-orchestrator"
        sys_version = ""
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):  # the access log, the path only
            log.info("%s %s", self.address_string(), fmt % args)

        def _reply(self, status: int, message: str = "", headers: Optional[Dict[str, str]] = None):
            body = (json.dumps({"message": message}) + "\n").encode() if message else b""
            self.send_response(status)
            for k, v in (headers or {}).items():
                self.send_header(k, v)
            if body:
                self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if body:
                self.wfile.write(body)

        def _route(self, api: str = "sessions") -> Optional[Tuple[str, str, str]]:
            """Authorises the request, replies and returns None when it fails, else the owner, repo and number. A
            refused request's body is never read, so its connection is closed rather than read as the next request."""
            route = self._authorise(api)
            if not route:
                self.close_connection = True
            return route

        def _authorise(self, api: str) -> Optional[Tuple[str, str, str]]:
            parts = self.path.split("?", 1)[0].split("/")
            # ['', 'v1', 'sessions' or 'actions', owner, repo, number]
            if len(parts) != 6 or parts[:3] != ["", "v1", api]:
                self._reply(404, "not found")
                return None
            owner, repo, number = parts[3:]
            if not (valid_repo_part(owner) and valid_repo_part(repo) and NUMBER.match(number)):
                self._reply(400, f"the path must be /v1/{api}/<owner>/<repo>/<number>")
                return None
            auth = self.headers.get("Authorization", "")
            if not auth.startswith("Bearer ") or len(auth) < 8:
                self._reply(401, "a bearer token is required")
                return None
            if api == "events":
                # The notify job's token, for the events audience, from the repository's general runners
                if events is None:
                    self._reply(404, "the events API isn't on on this server")
                    return None
                identity = events.reviewer.review(auth[7:].strip())
                target = config.events_repository_for(*identity) if identity else None
            else:
                identity = reviewer.review(auth[7:].strip())
                target = config.repository_for(*identity) if identity else None
            if not target or target.repo.lower() != f"{owner}/{repo}".lower():
                log.warning("refused %s %s/%s#%s for %s", self.command, owner, repo, number,
                            ":".join(identity) if identity else "an invalid token")
                self._reply(403, f"this token can't use this repository's {api}")
                return None
            return owner, repo, number

        def _mcp(self):
            """The MCP server, issue #259: the token is checked here, before the SDK sees the request, and maps to
            the one repository its tools act for."""
            if mcp is None:
                self._reply(404, "the MCP server isn't on on this server")
                return
            auth = self.headers.get("Authorization", "")
            identity = reviewer.review(auth[7:].strip()) if auth.startswith("Bearer ") and len(auth) >= 8 else None
            target = config.repository_for(*identity) if identity else None
            if not target:
                # Without a token, INFO: mcp-config asks that way on every run, to tell this server has an MCP server
                log.log(logging.WARNING if auth else logging.INFO, "refused %s %s for %s", self.command,
                        self.path.split("?", 1)[0], ":".join(identity) if identity else
                        "an invalid token" if auth else "no token")
                self.close_connection = True
                if identity:
                    self._reply(403, "this token's namespace and ServiceAccount don't serve a repository")
                else:
                    self._reply(401, "a runner's valid token for the session store's audience is required")
                return
            body = b""
            if self.command == "POST":
                try:
                    length = int(self.headers.get("Content-Length", ""))
                except ValueError:
                    self.close_connection = True
                    self._reply(411, "Content-Length is required")
                    return
                if length <= 0 or length > MAX_MCP_BYTES:
                    self.close_connection = True
                    self._reply(400 if length <= 0 else 413, "the body must be a JSON-RPC message of at most 64KB")
                    return
                body = self.rfile.read(length)
            status, headers, data = mcp.handle(self.command, self.path, list(self.headers.items()), body, target)
            self.send_response(status)
            for k, v in headers:
                self.send_header(k, v)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_DELETE(self):  # noqa: N802
            if self.path.split("?", 1)[0] == "/mcp":
                self._mcp()
                return
            self._reply(405, "method not allowed")

        def do_GET(self):  # noqa: N802
            if self.path.split("?", 1)[0] == "/mcp":
                self._mcp()
                return
            if self.path == "/healthz":
                self._reply(200, "ok")
                return
            if self.path.split("?", 1)[0].rstrip("/") == "/v1/activities" or self.path.startswith("/v1/activities/"):
                self._activities()
                return
            route = self._route()
            if not route:
                return
            found = store.get(*route)
            if not found:
                self._reply(404, "no session")
                return
            session_id, path = found
            try:
                size = os.path.getsize(path)
                self.send_response(200)
                self.send_header("Content-Type", "application/gzip")
                self.send_header("Content-Length", str(size))
                self.send_header("Claude-Session-Id", session_id)
                self.end_headers()
                with open(path, "rb") as f:
                    while chunk := f.read(1 << 20):
                        self.wfile.write(chunk)
                log.info("sent session for %s/%s#%s, %d bytes", *route, size)
            finally:
                _remove(path)

        def do_POST(self):  # noqa: N802
            if self.path.split("?", 1)[0] == "/mcp":
                self._mcp()
                return
            if self.path.startswith("/v1/events/"):
                self._event()
                return
            if self.path.startswith("/v1/start/"):
                self._start()
                return
            route = self._route("actions")
            if not route:
                return
            if actions is None:
                self._reply(404, "recovery actions aren't turned on on this server, config.actions.enabled, or it "
                                 "has no GitHub App to check the issue with")
                return
            try:
                length = int(self.headers.get("Content-Length", ""))
            except ValueError:
                self._reply(411, "Content-Length is required")
                return
            if length <= 0 or length > MAX_ACTION_BYTES:
                self.close_connection = True
                self._reply(400 if length <= 0 else 413, "the body must be a JSON object of at most 16KB")
                return
            body = self.rfile.read(length)
            repository = config.repository(f"{route[0]}/{route[1]}")
            status, answer = actions.handle(repository, route[2], body)
            data = (json.dumps(answer) + "\n").encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def _activities(self):
            """The status API, issue #204: no token, the NetworkPolicy decides who reaches it, and it shows no
            comment bodies."""
            if events is None:
                self._reply(404, "the scheduler isn't on on this server")
                return
            path, _, query = self.path.partition("?")
            parts = path.rstrip("/").split("/")
            if len(parts) == 3:
                status, answer = events.status()
            elif len(parts) == 6 and valid_repo_part(parts[3]) and valid_repo_part(parts[4]) and NUMBER.match(parts[5]):
                status, answer = events.status(f"{parts[3]}/{parts[4]}", int(parts[5]))
            else:
                self._reply(400, "the path must be /v1/activities or /v1/activities/<owner>/<repo>/<number>")
                return
            if "format=text" in query.split("&") and status == 200:
                from .activities import status_text
                view = answer if len(parts) == 3 else dict(answer and {"activities": [answer]}, generated="")
                data = status_text(view).encode()
                content_type = "text/plain; charset=utf-8"
            else:
                data = (json.dumps(answer, indent=1) + "\n").encode()
                content_type = "application/json"
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def _start(self):
            """Starting the agent on another issue, issue #267, authorised as the recovery actions are."""
            route = self._route("start")
            if not route:
                return
            if starter is None:
                self.close_connection = True
                self._reply(404, "starting issues isn't on on this server, it has no GitHub App")
                return
            try:
                length = int(self.headers.get("Content-Length", ""))
            except ValueError:
                self.close_connection = True
                self._reply(411, "Content-Length is required")
                return
            if length <= 0 or length > MAX_START_BYTES:
                self.close_connection = True
                self._reply(400 if length <= 0 else 413, "the body must be a JSON object of at most 4KB")
                return
            body = self.rfile.read(length)
            repository = config.repository(f"{route[0]}/{route[1]}")
            status, answer = starter.handle(repository, route[2], body)
            data = (json.dumps(answer) + "\n").encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def _event(self):
            route = self._route("events")
            if not route:
                return
            try:
                length = int(self.headers.get("Content-Length", ""))
            except ValueError:
                self.close_connection = True
                self._reply(411, "Content-Length is required")
                return
            if length <= 0 or length > MAX_EVENT_BYTES:
                self.close_connection = True
                self._reply(400 if length <= 0 else 413, "the body must be a JSON object of at most 4KB")
                return
            body = self.rfile.read(length)
            repository = config.repository(f"{route[0]}/{route[1]}")
            status, answer = events.handle(config, repository.repo, route[2], body)
            data = (json.dumps(answer) + "\n").encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_PUT(self):  # noqa: N802
            route = self._route()
            if not route:
                return
            session_id = self.headers.get("Claude-Session-Id", "")
            run_id = self.headers.get("Claude-Agent-Run-Id", "")
            if not UUID.match(session_id):
                self._reply(400, "Claude-Session-Id isn't a session id")
                return
            if not RUN_ID.match(run_id):
                self._reply(400, "Claude-Agent-Run-Id isn't a run id")
                return
            try:
                length = int(self.headers.get("Content-Length", ""))
            except ValueError:
                self._reply(411, "Content-Length is required")
                return
            if length <= 0:
                self._reply(400, "the session is empty")
                return
            if length > max_bytes:
                self.close_connection = True
                self._reply(413, f"the session is larger than {config.max_session_mb}MB")
                return
            tmp = store.temp_file(route[0], route[1])
            try:
                remaining = length
                with open(tmp, "wb") as f:
                    while remaining > 0:
                        chunk = self.rfile.read(min(remaining, 1 << 20))
                        if not chunk:
                            break
                        f.write(chunk)
                        remaining -= len(chunk)
                    f.flush()
                    os.fsync(f.fileno())
                if remaining:
                    self.close_connection = True
                    self._reply(400, "the body is shorter than Content-Length")
                    return
                with open(tmp, "rb") as f:
                    if f.read(2) != GZIP_MAGIC:
                        self._reply(400, "the session isn't gzipped")
                        return
                store.put(*route, session_id, run_id, tmp)
                log.info("stored session for %s/%s#%s, %d bytes, run %s", *route, length, run_id or "unknown")
                self._reply(204)
            finally:
                _remove(tmp)

    return Handler


def serve(config: Config, store: SessionStore, reviewer: TokenReviewer, port: Optional[int] = None, actions=None,
          events=None, mcp=None, starter=None):
    server = ThreadingHTTPServer(("", config.listen_port if port is None else port),
                                 make_handler(config, store, reviewer, actions, events, mcp, starter))
    server.daemon_threads = True
    return server
