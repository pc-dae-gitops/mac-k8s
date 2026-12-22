"""A fake GitHub API for the tests: replays the responses each test records, and logs every request."""

import json
import urllib.parse
from typing import Dict, List, Optional, Tuple

from claude_orchestrator.github import GitHub, Response

API = "https://api.github.com"
AGENT = "pc-dae-claude-agent[bot]"
ORCHESTRATOR = "pc-dae-claude-orchestrator[bot]"
REPO = "example/repository"


class FakeGitHub:
    # Every comment and issue body any fake was sent, checked after each test, see conftest.py
    posted: List[str] = []

    def __init__(self):
        self.routes: Dict[Tuple[str, str], List] = {}
        self.requests: List[Tuple[str, str, Optional[dict], Dict[str, str]]] = []

    def on(self, method: str, path: str, body=None, status: int = 200, headers: Optional[Dict[str, str]] = None):
        """Answers method path, the query ignored unless the path has one, with body. A route recorded more than once
        gives each answer once, in order, and the last one from then on."""
        self.routes.setdefault((method, path), []).append((status, body, headers or {}))
        return self

    def replace(self, method: str, path: str, body=None, status: int = 200, headers: Optional[Dict[str, str]] = None):
        self.routes[(method, path)] = []
        return self.on(method, path, body, status, headers)

    def __call__(self, method: str, url: str, headers: Dict[str, str], data: Optional[bytes]) -> Response:
        parts = urllib.parse.urlsplit(url)
        body = json.loads(data) if data else None
        self.requests.append((method, url, body, headers))
        if method in ("POST", "PATCH") and isinstance(body, dict) and "body" in body:
            FakeGitHub.posted.append(body["body"])
        for key in ((method, f"{parts.path}?{parts.query}"), (method, parts.path)):
            answers = self.routes.get(key)
            if answers:
                status, payload, extra = answers.pop(0) if len(answers) > 1 else answers[0]
                raw = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
                return Response(status, raw if payload is not None else b"", dict(extra))
        if method == "GET":
            return Response(404, json.dumps({"message": "Not Found"}).encode())
        # A write nobody recorded succeeds, the tests check what was sent
        return Response(201, json.dumps({"id": 999, "number": 999, "html_url": f"{API}/created", "sha": "m" * 40}).encode())

    def writes(self) -> List[Tuple[str, str, Optional[dict]]]:
        return [(m, urllib.parse.urlsplit(u).path, b) for m, u, b, _ in self.requests if m != "GET"]

    def comments(self) -> List[str]:
        return [b["body"] for m, path, b in self.writes()
                if (m == "POST" and path.endswith("/comments")) or (m == "PATCH" and "/issues/comments/" in path)]

    def client(self) -> GitHub:
        return GitHub(API, lambda: "installation-token", self)


def user(login: str, kind: str = "User") -> dict:
    return {"login": login, "type": kind}


def comment(cid: int, login: str, at: str, body: str, kind: str = "User") -> dict:
    return {"id": cid, "user": user(login, kind), "created_at": at, "updated_at": at, "body": body,
            "html_url": f"https://github.com/{REPO}/issues/1#issuecomment-{cid}"}


def status(cid: int, run: int, at: str, handled: Optional[str] = None) -> dict:
    marker = f"<!-- claude-agent-status run={run}" + (f" handled-through={handled}" if handled else "") + " -->"
    text = "finished" if handled else "is working"
    return comment(cid, AGENT, at, f"{marker}\nThe Claude agent {text}.", "Bot")


def run(rid: int, status_: str = "completed", conclusion: Optional[str] = "success", title: str = "An issue",
        created: str = "2026-12-22T10:00:00Z", attempt: int = 1, name: str = "Claude agent",
        event: str = "issue_comment", path: str = ".github/workflows/claude.yaml", workflow_id: int = 1) -> dict:
    return {"id": rid, "name": name, "status": status_, "conclusion": conclusion, "display_title": title,
            "created_at": created, "run_attempt": attempt, "event": event, "path": path, "workflow_id": workflow_id,
            "html_url": f"https://github.com/{REPO}/actions/runs/{rid}"}


def issue(number: int, title: str = "An issue", body: str = "", pull: bool = False) -> dict:
    data = {"number": number, "title": title, "body": body, "user": user("human"), "labels": [{"name": "claude"}],
            "html_url": f"https://github.com/{REPO}/issues/{number}", "state": "open"}
    if pull:
        data["pull_request"] = {"url": "x"}
    return data
