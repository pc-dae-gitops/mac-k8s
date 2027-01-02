"""The orchestration server's MCP server for the Claude agent, issue #259: tools.py's tools over MCP's streamable HTTP
transport, with the Python mcp SDK, on the same process and port as the other APIs, behind the same TokenReview and
NetworkPolicy.

  POST /mcp   a JSON-RPC message, with a runner's projected ServiceAccount token for the session store's audience,
              authorised as the recovery actions are: sessions.py checks it before the request reaches the SDK, and the
              tools act for the one repository the runner's namespace and ServiceAccount map to

The SDK's server is an ASGI application, and the HTTP server is the standard library's, so the server runs the SDK's
stateless session manager, with JSON responses rather than SSE streams, on an asyncio loop in a thread of its own, and
hands each authorised request to it as one ASGI call. Stateless, as no tool sends the client requests or progress, so a
request needs no session, and any of the server's threads can serve the next.
"""

import asyncio
import json
import logging
import threading
from typing import Dict, List, Optional, Tuple

import mcp_types as types
from mcp.server.lowlevel import Server
from mcp.server.streamable_http_manager import StreamableHTTPSessionManager
from mcp.server.transport_security import TransportSecuritySettings

from .tools import Tools, ToolError

log = logging.getLogger(__name__)

PATH = "/mcp"
IDENTITY = "claude_orchestrator.repository"
MAX_BYTES = 64 * 1024
TIMEOUT = 120
INSTRUCTIONS = ("The orchestration server that schedules the Claude agent's runs: take recovery actions in the "
                "cluster, see what other agents are doing, start the agent on an issue that waits on what you followed, "
                "and read the alert context bundle and the daily digest. "
                "Every tool acts for this run's repository.")


class McpServer:
    """The MCP server, started by start() and stopped by stop(). handle() serves one authorised HTTP request."""

    def __init__(self, tools: Tools, version: str = ""):
        self.tools = tools
        self.app = Server("claude-orchestrator", version=version, instructions=INSTRUCTIONS,
                          on_list_tools=self._list_tools, on_call_tool=self._call_tool)
        # The NetworkPolicy and the token decide who reaches it, the Host header a client sends is the Service's name
        self.manager = StreamableHTTPSessionManager(
            self.app, json_response=True, stateless=True, max_request_body_size=MAX_BYTES,
            security_settings=TransportSecuritySettings(enable_dns_rebinding_protection=False))
        self.loop: Optional[asyncio.AbstractEventLoop] = None
        self._ready = threading.Event()
        self._stopped: Optional[asyncio.Event] = None
        self._thread: Optional[threading.Thread] = None

    # --- the SDK's handlers

    async def _list_tools(self, ctx, params) -> types.ListToolsResult:
        return types.ListToolsResult(tools=[
            types.Tool(name=t["name"], description=t["description"], input_schema=t["inputSchema"])
            for t in self.tools.definitions()])

    async def _call_tool(self, ctx, params) -> types.CallToolResult:
        repository = ctx.request.scope.get(IDENTITY) if ctx.request is not None else None
        if repository is None:
            # sessions.py authorises every request before it gets here, so this is a bug, refused all the same
            return self._result(ToolError(403, "the request wasn't authorised").as_dict(), True)
        name = params.name
        try:
            # The tools block, on GitHub and the Kubernetes API, so on a thread, not the loop
            answer = await asyncio.get_running_loop().run_in_executor(
                None, self.tools.call, name, params.arguments, repository)
            error = False
        except ToolError as e:
            answer, error = e.as_dict(), True
        except Exception:  # noqa: BLE001 - a structured error, never the traceback
            log.exception("MCP tool %s failed for %s", name, repository.repo)
            answer, error = ToolError(500, f"{name} failed, the server logged why").as_dict(), True
        log.info("MCP tool %s for %s: %s", name, repository.repo,
                 answer["error"]["status"] if error else "ok", extra={"event": "mcp_tool"})
        return self._result(answer, error)

    @staticmethod
    def _result(answer: Dict, error: bool) -> types.CallToolResult:
        return types.CallToolResult(content=[types.TextContent(type="text", text=json.dumps(answer, indent=1))],
                                    structured_content=answer, is_error=error)

    # --- its loop

    def start(self) -> "McpServer":
        self.loop = asyncio.new_event_loop()
        self._thread = threading.Thread(target=self.loop.run_until_complete, args=(self._run(),), name="mcp",
                                        daemon=True)
        self._thread.start()
        if not self._ready.wait(30):
            raise RuntimeError("the MCP server didn't start")
        return self

    async def _run(self) -> None:
        self._stopped = asyncio.Event()
        async with self.manager.run():
            self._ready.set()
            await self._stopped.wait()

    def stop(self) -> None:
        if self.loop and self._stopped:
            self.loop.call_soon_threadsafe(self._stopped.set)
            if self._thread:
                self._thread.join(10)

    # --- one request

    def handle(self, method: str, path: str, headers: List[Tuple[str, str]], body: bytes,
               repository) -> Tuple[int, List[Tuple[str, str]], bytes]:
        """Serves an HTTP request the caller has authorised for repository: its status, headers and body."""
        future = asyncio.run_coroutine_threadsafe(self._asgi(method, path, headers, body, repository), self.loop)
        return future.result(TIMEOUT)

    async def _asgi(self, method: str, path: str, headers: List[Tuple[str, str]], body: bytes, repository):
        target, _, query = path.partition("?")
        scope = {
            "type": "http", "asgi": {"version": "3.0"}, "http_version": "1.1", "method": method, "scheme": "http",
            "path": target, "raw_path": target.encode(), "query_string": query.encode(), "root_path": "",
            "headers": [(k.lower().encode("latin-1"), v.encode("latin-1")) for k, v in headers],
            "client": ("127.0.0.1", 0), "server": ("127.0.0.1", 80), IDENTITY: repository,
        }
        sent = False

        async def receive():
            nonlocal sent
            if not sent:
                sent = True
                return {"type": "http.request", "body": body, "more_body": False}
            # The request has no more body: wait, as a client that stays connected does, until the response is sent
            await asyncio.Event().wait()

        status, out_headers, chunks = 500, [], []

        async def send(message):
            nonlocal status, out_headers
            if message["type"] == "http.response.start":
                status = message["status"]
                out_headers = [(k.decode("latin-1"), v.decode("latin-1")) for k, v in message.get("headers", [])]
            elif message["type"] == "http.response.body":
                chunks.append(message.get("body", b""))

        await self.manager.handle_request(scope, receive, send)
        skip = {"content-length", "transfer-encoding", "connection"}
        return status, [(k, v) for k, v in out_headers if k.lower() not in skip], b"".join(chunks)
