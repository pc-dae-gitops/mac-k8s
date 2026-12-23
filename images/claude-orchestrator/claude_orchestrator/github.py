"""A small GitHub REST client: the App's installation tokens, ETag conditional requests, pagination.

The transport is a function, so the tests replay recorded responses instead of calling GitHub.
"""

import json
import logging
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import Callable, Dict, List, Optional

log = logging.getLogger(__name__)


@dataclass
class Response:
    status: int
    body: bytes = b""
    headers: Dict[str, str] = field(default_factory=dict)

    def json(self):
        return json.loads(self.body) if self.body else None


Transport = Callable[[str, str, Dict[str, str], Optional[bytes]], Response]


class GitHubError(Exception):
    def __init__(self, method: str, url: str, response: Response):
        self.status = response.status
        self.response = response
        message = ""
        try:
            message = (response.json() or {}).get("message", "")
        except (ValueError, AttributeError):
            pass
        # The path only, never a token
        super().__init__(f"{method} {urllib.parse.urlsplit(url).path}: {response.status} {message}".strip())


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


_opener = urllib.request.build_opener(_NoRedirect)


def urllib_transport(method: str, url: str, headers: Dict[str, str], body: Optional[bytes]) -> Response:
    """Doesn't follow redirects, so a token is never sent to another host, see GitHub.text."""
    request = urllib.request.Request(url, data=body, method=method, headers=headers)
    try:
        with _opener.open(request, timeout=60) as r:
            return Response(r.status, r.read(), {k.lower(): v for k, v in r.headers.items()})
    except urllib.error.HTTPError as e:
        return Response(e.code, e.read() or b"", {k.lower(): v for k, v in (e.headers or {}).items()})


class AppAuth:
    """Mints the GitHub App's installation tokens, one per owner, looked up from each repository, and caches them."""

    def __init__(self, app_id: str, private_key: str, api: str, transport: Transport = urllib_transport,
                 clock: Callable[[], float] = time.time):
        self.app_id = str(app_id)
        self.private_key = private_key
        self.api = api.rstrip("/")
        self.transport = transport
        self.clock = clock
        self._installations: Dict[str, int] = {}
        self._tokens: Dict[int, tuple] = {}
        self._lock = threading.Lock()

    def _jwt(self) -> str:
        import jwt  # PyJWT, imported here so the tests needn't have it

        now = int(self.clock())
        return jwt.encode({"iat": now - 60, "exp": now + 540, "iss": self.app_id}, self.private_key, algorithm="RS256")

    def _app_request(self, method: str, path: str) -> dict:
        url = self.api + path
        r = self.transport(method, url, {
            "Authorization": f"Bearer {self._jwt()}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "claude-orchestrator",
        }, None)
        if r.status >= 300:
            raise GitHubError(method, url, r)
        return r.json()

    def token(self, repo: str) -> str:
        owner, name = repo.split("/", 1)
        with self._lock:
            installation = self._installations.get(repo.lower())
            if installation is None:
                installation = int(self._app_request("GET", f"/repos/{owner}/{name}/installation")["id"])
                self._installations[repo.lower()] = installation
            cached = self._tokens.get(installation)
            if cached and cached[1] - 300 > self.clock():
                return cached[0]
            data = self._app_request("POST", f"/app/installations/{installation}/access_tokens")
            expires = _parse_time(data.get("expires_at")) or self.clock() + 3000
            self._tokens[installation] = (data["token"], expires)
            return data["token"]


def _parse_time(value: Optional[str]) -> Optional[float]:
    if not value:
        return None
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp()


class GitHub:
    """The REST API for one repository's installation. GETs are conditional on the last ETag, a 304 doesn't count
    against the rate limit, and return the cached body."""

    def __init__(self, api: str, token: Callable[[], str], transport: Transport = urllib_transport):
        self.api = api.rstrip("/")
        self.token = token
        self.transport = transport
        self._etags: Dict[str, tuple] = {}
        self.requests = 0

    def _headers(self, extra: Optional[Dict[str, str]] = None) -> Dict[str, str]:
        headers = {
            "Authorization": f"Bearer {self.token()}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "claude-orchestrator",
        }
        headers.update(extra or {})
        return headers

    def url(self, path: str, params: Optional[dict] = None) -> str:
        url = path if path.startswith("http") else self.api + path
        if params:
            url += ("&" if "?" in url else "?") + urllib.parse.urlencode(params)
        return url

    def get_response(self, path: str, params: Optional[dict] = None) -> Response:
        url = self.url(path, params)
        extra = {}
        cached = self._etags.get(url)
        if cached:
            extra["If-None-Match"] = cached[0]
        self.requests += 1
        r = self.transport("GET", url, self._headers(extra), None)
        if r.status == 304 and cached:
            return cached[1]
        if r.status >= 300:
            raise GitHubError("GET", url, r)
        if r.headers.get("etag"):
            self._etags[url] = (r.headers["etag"], r)
        return r

    def get(self, path: str, params: Optional[dict] = None):
        return self.get_response(path, params).json()

    def paginate(self, path: str, params: Optional[dict] = None, key: Optional[str] = None, limit: int = 1000) -> List:
        params = dict(params or {})
        params.setdefault("per_page", 100)
        url = self.url(path, params)
        items: List = []
        while url and len(items) < limit:
            r = self.get_response(url)
            data = r.json()
            items.extend(data[key] if key else data)
            url = _next_link(r.headers.get("link", ""))
        return items

    def send(self, method: str, path: str, body: Optional[dict] = None):
        url = self.url(path)
        data = json.dumps(body).encode() if body is not None else None
        self.requests += 1
        r = self.transport(method, url, self._headers({"Content-Type": "application/json"} if data else {}), data)
        if r.status >= 300:
            raise GitHubError(method, url, r)
        return r.json()

    def graphql(self, query: str, variables: dict):
        data = self.send("POST", "/graphql", {"query": query, "variables": variables})
        if data.get("errors"):
            raise RuntimeError(f"GraphQL: {data['errors'][0].get('message', '')}")
        return data["data"]

    def text(self, path: str, max_bytes: int = 500_000) -> str:
        """A text download, e.g. a job's log: GitHub redirects to a signed URL, fetched without the token."""
        url = self.url(path)
        self.requests += 1
        r = self.transport("GET", url, self._headers(), None)
        if r.status in (301, 302, 303, 307, 308) and r.headers.get("location"):
            r = self.transport("GET", r.headers["location"], {"User-Agent": "claude-orchestrator"}, None)
        if r.status >= 300:
            raise GitHubError("GET", url, r)
        return r.body[-max_bytes:].decode("utf-8", "replace")


def _next_link(link: str) -> Optional[str]:
    for part in link.split(","):
        section = part.split(";")
        if len(section) > 1 and section[1].strip() == 'rel="next"':
            return section[0].strip()[1:-1]
    return None
