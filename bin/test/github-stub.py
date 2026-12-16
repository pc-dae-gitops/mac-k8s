#!/usr/bin/env python3
"""A stub of the parts of the GitHub API the Claude monitor uses, for bin/test/claude-monitor-webhook-test.sh.

It answers the App's installation and token requests, and keeps the issues, comments and labels it is sent in memory.
GET /_state returns them as JSON for the test's checks. It listens on 127.0.0.1, on a free port it writes to the file
given as its argument.

Usage: bin/test/github-stub.py <port file>
"""

import json
import re
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

STATE = {"issues": {}, "comments": {}, "labels": [], "requests": []}
REPO = r"/repos/([^/]+/[^/]+)"


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, body=None):
        data = json.dumps(body if body is not None else {}).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def body(self):
        length = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(length) or b"{}")

    def authorised(self):
        return self.headers.get("Authorization", "") == "token stub-token"

    def handle_request(self, method):
        url = urlparse(self.path)
        path = url.path
        STATE["requests"].append(f"{method} {path}")
        if method == "GET" and path == "/_state":
            return self.reply(200, STATE)
        if method == "GET" and re.fullmatch(REPO + "/installation", path):
            return self.reply(200, {"id": 1})
        if method == "POST" and path == "/app/installations/1/access_tokens":
            return self.reply(201, {"token": "stub-token", "expires_at": "2999-01-01T00:00:00Z"})
        if not self.authorised():
            return self.reply(401, {"message": "Bad credentials"})
        m = re.fullmatch(REPO + r"/labels/(.+)", path)
        if method == "GET" and m:
            return self.reply(404 if m.group(2) not in STATE["labels"] else 200, {})
        if method == "POST" and re.fullmatch(REPO + "/labels", path):
            STATE["labels"].append(self.body()["name"])
            return self.reply(201, {})
        m = re.fullmatch(REPO + "/issues", path)
        if m and method == "GET":
            query = parse_qs(url.query)
            label = query.get("labels", [""])[0]
            if query.get("page", ["1"])[0] != "1":
                return self.reply(200, [])
            issues = [
                i for i in STATE["issues"].values()
                if i["repo"] == m.group(1) and i["state"] == "open" and label in [x["name"] for x in i["labels"]]
            ]
            return self.reply(200, issues)
        if m and method == "POST":
            req = self.body()
            number = len(STATE["issues"]) + 1
            issue = {
                "number": number, "repo": m.group(1), "title": req["title"], "body": req["body"], "state": "open",
                "labels": [{"name": n} for n in req.get("labels") or []], "assignees": req.get("assignees") or [],
                "html_url": f"https://github.com/{m.group(1)}/issues/{number}", "updated_at": "2026-12-16T12:00:00Z",
            }
            STATE["issues"][str(number)] = issue
            return self.reply(201, issue)
        m = re.fullmatch(REPO + r"/issues/(\d+)/comments", path)
        if m and method == "POST":
            STATE["comments"].setdefault(m.group(2), []).append(self.body()["body"])
            return self.reply(201, {})
        m = re.fullmatch(REPO + r"/issues/(\d+)", path)
        if m and method == "PATCH" and m.group(2) in STATE["issues"]:
            STATE["issues"][m.group(2)].update({k: v for k, v in self.body().items() if k in ("state", "state_reason")})
            return self.reply(200, STATE["issues"][m.group(2)])
        return self.reply(404, {"message": "Not Found"})

    def do_GET(self):
        self.handle_request("GET")

    def do_POST(self):
        self.handle_request("POST")

    def do_PATCH(self):
        self.handle_request("PATCH")


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    with open(sys.argv[1], "w", encoding="utf-8") as f:
        f.write(str(server.server_address[1]))
    server.serve_forever()


if __name__ == "__main__":
    main()
