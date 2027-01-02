"""The daily review, issue #250: once a day the server reduces the last day's agent activity, its own events and an
observability sweep to a digest of a few KB, in code, and hands it to one low-priority agent run, which decides what
is worth acting on.

1. The digest, built here, once a day at dailyReview.time, UTC:
   - the agent's activity in the last 24 hours, from the session store's transcripts: tokens, input, output, cache
     read and cache write, per issue or pull request, per repository and per scheduler class, the most common Bash
     command shapes, normalised, e.g. ``kubectl get hr -n <ns>``, tool-call sequences repeated across sessions, and
     the largest tool outputs by size. Only counts, sizes and command shapes, never a tool's output or a comment
   - the server's own events, from the event log the poll and the recovery actions write: cluster-action calls by
     action, kind and object, nudges, reruns, approve-again comments and merge give-ups
   - with a New Relic key, a fixed set of FACET NRQL queries narrowed to the cluster: error logs by namespace and
     container, never a log line, container restarts and OOMKills, Pending pods, NrAiIncident counts by condition and
     PVC usage
   It is stored on the volume, <dataDir>/daily-review/<date>.json, and compared with the previous one, so the agent
   sees what is new or changed.
2. It opens an issue for the agent, labelled dailyReview.label, or updates the one still open and nudges it. The
   scheduler's daily-review class, below issue, runs it only when there is room.
3. The issue's instructions ask the agent to decide where each pattern belongs, search the open issues, raise at most
   dailyReview.maxIssues issues, then close the daily issue with a summary.

With the server's dryRun, or dailyReview.dryRun, it logs the digest and opens no issue.
"""

import gzip
import json
import logging
import os
import re
import shlex
import tempfile
import threading
import time
import urllib.error
import urllib.request
from collections import Counter, defaultdict
from datetime import datetime, timedelta, timezone
from typing import Callable, Dict, Iterable, List, Optional, Tuple

from .github import GitHub, GitHubError

log = logging.getLogger(__name__)

MARKER = "<!-- claude-daily-review: {date} -->"
NUDGE = "<!-- claude-orchestrator: nudge daily-review"
TOKEN_KINDS = ("input", "output", "cacheRead", "cacheWrite")
USAGE_KEYS = {"input": "input_tokens", "output": "output_tokens", "cacheRead": "cache_read_input_tokens",
              "cacheWrite": "cache_creation_input_tokens"}
# A gap longer than this between two entries of one session starts another run
RUN_GAP_SECONDS = 30 * 60
# The size of each list in the digest, so it stays a few KB
TOP = 10
TOP_COMMANDS = 15
MAX_MARKDOWN = 20_000
MAX_LINE = 8 * 1024 * 1024  # a transcript line longer than this is skipped, not parsed
KEEP_DIGESTS = 30
KEEP_EVENT_DAYS = 8
# A failed issue step is tried again this often, up to MAX_TRIES tries in all on the day
RETRY_MINUTES = 30
MAX_TRIES = 4
# A flag whose value is a namespace, for the programs whose -n is one
NAMESPACE_FLAGS = {"-n", "--namespace"}
NAMESPACED = {"kubectl", "helm", "flux", "oc", "kustomize", "cluster-action"}
# The programs whose first words are subcommands, kept in a shape, e.g. gh pr view or kubectl get hr. Any other
# program's words become placeholders, so an argument, e.g. echo <v>, never reaches the digest, which is posted to an
# issue
SUBCOMMANDS = {"kubectl", "gh", "git", "helm", "flux", "docker", "make", "npm", "npx", "go", "pip", "pip3", "apt-get",
               "apt", "aws", "terraform", "tofu", "kind", "kustomize", "mvn", "cargo", "systemctl", "cluster-action",
               "agent-activities", "repo-gh", "read-repo", "raise-issue", "report-origin", "push-branch",
               "wait-checks", "new-comments", "pr-review-comments"}
WORD = re.compile(r"^[a-z][a-z0-9_-]{0,30}$")
# A redirection and its target, e.g. 2>/dev/null, > out.txt, <<< "$x" or 2>&1
REDIRECTION = re.compile(r"(^|\s)[0-9]*(?:<<<|>>|&>|>&|<|>)&?\s*(?:\"[^\"]*\"|'[^']*'|[^\s;&|]+)")
HEREDOC = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")
ENV_ASSIGNMENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
OPERATORS = {"&&", "||", ";", "|", "&", ";;", "|&", "(", ")", "\n"}
WRAPPERS = {"sudo", "time", "env", "nohup", "timeout", "xargs", "exec", "command"}


def utc(ts: float) -> datetime:
    return datetime.fromtimestamp(ts, timezone.utc)


def parse_timestamp(value) -> Optional[float]:
    """A transcript entry's ISO 8601 timestamp, e.g. 2026-12-22T10:00:00.123Z, as seconds, else None."""
    if not isinstance(value, str) or not value:
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


# --- Bash command shapes


def _tokens(command: str) -> List[str]:
    try:
        lexer = shlex.shlex(command, posix=True, punctuation_chars=True)
        lexer.whitespace_split = True
        lexer.commenters = ""
        return list(lexer)
    except ValueError:  # unbalanced quotes
        return command.split()


def _value(token: str) -> str:
    if re.match(r"^[0-9]+$", token):
        return "<n>"
    if re.match(r"^https?://", token):
        return "<url>"
    if "/" in token or token.startswith(("~", ".")) or re.match(r"^[\w-]+\.[A-Za-z0-9]{1,8}$", token):
        return "<path>"
    return "<v>"


def shape_segment(tokens: List[str]) -> Optional[str]:
    """One simple command's shape: its program, up to two subcommand words, its flags, and placeholders for the
    values, e.g. kubectl get hr -n <ns>. None for a cd, an assignment alone, or nothing."""
    tokens = [t for t in tokens if t]
    while tokens and (ENV_ASSIGNMENT.match(tokens[0]) or tokens[0] in WRAPPERS):
        tokens = tokens[1:]
    if not tokens or tokens[0] in ("cd", "pushd", "popd", "true", "set"):
        return None
    program = os.path.basename(tokens[0]) or tokens[0]
    if not re.match(r"^[A-Za-z0-9._+-]{1,40}$", program):
        return None
    out = [program]
    namespace_flags = NAMESPACE_FLAGS if program in NAMESPACED else set()
    words = 0
    placeholders = False
    previous_flag = None
    for token in tokens[1:]:
        if len(out) >= 10:
            out.append("...")
            break
        if re.match(r"^-[0-9]+$", token):  # e.g. head -40
            out.append("-<n>")
            continue
        if token.startswith("-") and len(token) > 1:
            flag, eq, _ = token.partition("=")
            if not re.match(r"^--?[A-Za-z0-9][A-Za-z0-9_-]{0,40}$", flag):
                flag = "-?"
            out.append(f"{flag}=<{'ns' if flag in namespace_flags else 'v'}>" if eq else flag)
            previous_flag = None if eq else flag
            continue
        if previous_flag:
            out.append("<ns>" if previous_flag in namespace_flags else _value(token))
            previous_flag = None
            continue
        if program in SUBCOMMANDS and words < 2 and not placeholders and WORD.match(token):
            out.append(token)
            words += 1
            continue
        placeholders = True
        placeholder = _value(token)
        if out[-1] != placeholder:  # a run of arguments is one placeholder
            out.append(placeholder)
    return " ".join(out)


def strip_heredocs(command: str) -> str:
    """The command without its here-documents' bodies, which are a script's or a file's text, not commands."""
    lines, out, delimiters = command.split("\n"), [], []
    for line in lines:
        if delimiters:
            if line.strip() == delimiters[0]:
                delimiters.pop(0)
            continue
        out.append(line)
        delimiters = [m.group(2) for m in HEREDOC.finditer(line)]
    return "\n".join(out)


def command_shapes(command: str) -> List[str]:
    """Each simple command's shape in a Bash command line, split at &&, ||, ;, | and new lines, without its
    here-documents' bodies."""
    shapes, segment = [], []
    command = REDIRECTION.sub(" ", strip_heredocs(command).replace("\n", " ; "))
    skip = False
    for token in _tokens(command) + [";"]:
        if skip:  # a redirection's target
            skip = False
            continue
        if token and set(token) <= set("<>&") and ("<" in token or ">" in token):
            skip = True
            continue
        if token in OPERATORS or set(token) <= set("&|;()"):
            shape = shape_segment(segment)
            if shape:
                shapes.append(shape)
            segment = []
        else:
            segment.append(token)
    return shapes


def tool_label(name: str, tool_input) -> str:
    """A tool call's name in a sequence: Bash(<program> <subcommand>) for Bash, else the tool's name."""
    if name == "Bash" and isinstance(tool_input, dict):
        shapes = command_shapes(str(tool_input.get("command") or ""))
        if shapes:
            words = [w for w in shapes[0].split() if not w.startswith(("-", "<"))][:2]
            return f"Bash({' '.join(words)})"
    return name if re.match(r"^[A-Za-z0-9_.:-]{1,60}$", name or "") else "?"


def _content_size(content) -> int:
    if isinstance(content, str):
        return len(content.encode("utf-8", "replace"))
    if isinstance(content, list):
        total = 0
        for block in content:
            if isinstance(block, dict):
                if block.get("type") == "text":
                    total += len(str(block.get("text") or "").encode("utf-8", "replace"))
                elif block.get("type") == "image":
                    total += len(str((block.get("source") or {}).get("data") or ""))
        return total
    return 0


# --- the transcripts


class SessionActivity:
    """What one issue's or pull request's transcript shows in the window: token use, tool calls and outputs."""

    def __init__(self, ref: str, repo: str, number: int, cls: str):
        self.ref, self.repo, self.number, self.cls = ref, repo, number, cls
        self.tokens = Counter()
        self.turns = 0
        self.times: List[float] = []
        self.commands = Counter()
        self.sequence: List[str] = []
        self.outputs: List[Tuple[int, str]] = []

    @property
    def total(self) -> int:
        return sum(self.tokens[k] for k in TOKEN_KINDS)

    def runs(self) -> int:
        """The runs in the window, estimated from the gaps between its entries, as a resumed session's runs share one
        transcript."""
        times = sorted(self.times)
        return sum(1 for i, t in enumerate(times) if i == 0 or t - times[i - 1] > RUN_GAP_SECONDS)


def read_transcript(path: str, since: float, until: float, activity: SessionActivity) -> None:
    """Adds the gzipped JSONL transcript's entries from since to until to activity. Reads only counts, sizes and
    command shapes, never keeps a message's text."""
    seen_messages = set()
    tools: Dict[str, str] = {}
    with gzip.open(path, "rb") as f:
        for raw in f:
            if len(raw) > MAX_LINE:
                continue
            try:
                entry = json.loads(raw)
            except ValueError:
                continue
            if not isinstance(entry, dict):
                continue
            message = entry.get("message")
            if not isinstance(message, dict):
                continue
            content = message.get("content")
            if entry.get("type") == "assistant" and isinstance(content, list):
                # Each tool call's label, whatever its time, as its result may fall in the window
                for block in content:
                    if isinstance(block, dict) and block.get("type") == "tool_use":
                        tools[str(block.get("id"))] = tool_label(str(block.get("name") or ""), block.get("input"))
            ts = parse_timestamp(entry.get("timestamp"))
            if ts is None or not since <= ts < until:
                continue
            activity.times.append(ts)
            if entry.get("type") == "assistant":
                message_id = message.get("id") or entry.get("uuid")
                usage = message.get("usage")
                # Claude Code writes one entry per content block, each with the message's usage
                if isinstance(usage, dict) and message_id not in seen_messages:
                    seen_messages.add(message_id)
                    activity.turns += 1
                    for kind, key in USAGE_KEYS.items():
                        value = usage.get(key)
                        if isinstance(value, int) and not isinstance(value, bool) and value > 0:
                            activity.tokens[kind] += value
                for block in content if isinstance(content, list) else []:
                    if not isinstance(block, dict) or block.get("type") != "tool_use":
                        continue
                    name = str(block.get("name") or "")
                    activity.sequence.append(tools.get(str(block.get("id")), tool_label(name, block.get("input"))))
                    if name == "Bash" and isinstance(block.get("input"), dict):
                        for shape in command_shapes(str(block["input"].get("command") or "")):
                            activity.commands[shape] += 1
            elif entry.get("type") == "user" and isinstance(content, list):
                for block in content:
                    if isinstance(block, dict) and block.get("type") == "tool_result":
                        size = _content_size(block.get("content"))
                        if size:
                            activity.outputs.append((size, tools.get(str(block.get("tool_use_id")), "?")))


def session_files(directory: str, since: float) -> Iterable[Tuple[str, str, int, str]]:
    """(owner, repo, number, path) for each session saved since, the session store's layout, see sessions.py."""
    if not os.path.isdir(directory):
        return
    for owner in sorted(os.listdir(directory)):
        owner_dir = os.path.join(directory, owner)
        if not os.path.isdir(owner_dir):
            continue
        for repo in sorted(os.listdir(owner_dir)):
            repo_dir = os.path.join(owner_dir, repo)
            if not os.path.isdir(repo_dir):
                continue
            for name in sorted(os.listdir(repo_dir)):
                m = re.match(r"^([1-9][0-9]{0,9})\.[0-9a-f-]{36}\.gz$", name)
                path = os.path.join(repo_dir, name)
                if m and os.path.getmtime(path) >= since:
                    yield owner, repo, int(m.group(1)), path


def agent_activity(directory: str, since: float, until: float,
                   classify: Callable[[str, int], str] = lambda repo, number: "unknown") -> Dict:
    """The agent section of the digest, from the transcripts saved since."""
    sessions: List[SessionActivity] = []
    for owner, repo, number, path in session_files(directory, since):
        full = f"{owner}/{repo}"
        try:
            cls = classify(full, number)
        except Exception:  # noqa: BLE001 - the class is a label, not worth failing for
            cls = "unknown"
        activity = SessionActivity(f"{full}#{number}", full, number, cls)
        try:
            read_transcript(path, since, until, activity)
        except (OSError, EOFError) as e:
            log.warning("couldn't read the session for %s#%s: %s", full, number, e)
            continue
        if activity.times:
            sessions.append(activity)
    totals = Counter()
    by_repo: Dict[str, Counter] = defaultdict(Counter)
    by_class: Dict[str, Counter] = defaultdict(Counter)
    commands, command_sessions = Counter(), Counter()
    grams, gram_sessions = Counter(), Counter()
    outputs: List[Tuple[int, str, str]] = []
    for s in sessions:
        runs = s.runs()
        for group in (totals, by_repo[s.repo], by_class[s.cls]):
            group.update(s.tokens)
            group["runs"] += runs
            group["sessions"] += 1
        commands.update(s.commands)
        command_sessions.update(set(s.commands))
        mine = Counter(tuple(s.sequence[i:i + 3]) for i in range(len(s.sequence) - 2))
        grams.update(mine)
        gram_sessions.update(set(mine))
        outputs.extend((size, label, s.ref) for size, label in s.outputs)

    def tokens(c: Counter) -> Dict:
        return {k: c[k] for k in TOKEN_KINDS} | {"total": sum(c[k] for k in TOKEN_KINDS), "runs": c["runs"],
                                                "sessions": c["sessions"]}

    return {
        "totals": tokens(totals),
        "byRepo": {k: tokens(v) for k, v in sorted(by_repo.items())},
        "byClass": {k: tokens(v) for k, v in sorted(by_class.items())},
        "sessions": [{"ref": s.ref, "class": s.cls, "runs": s.runs(), "turns": s.turns, "toolCalls": len(s.sequence),
                      "total": s.total, **{k: s.tokens[k] for k in TOKEN_KINDS}}
                     for s in sorted(sessions, key=lambda s: (-s.total, s.ref))[:TOP]],
        "commands": [{"shape": shape, "count": n, "sessions": command_sessions[shape]}
                     for shape, n in sorted(commands.items(), key=lambda kv: (-kv[1], kv[0]))[:TOP_COMMANDS]],
        "sequences": [{"tools": list(g), "count": grams[g], "sessions": n}
                      for g, n in sorted(gram_sessions.items(), key=lambda kv: (-kv[1], -grams[kv[0]], kv[0]))
                      if n >= 2][:TOP],
        "largestOutputs": [{"bytes": size, "tool": label, "ref": ref}
                           for size, label, ref in sorted(outputs, key=lambda o: (-o[0], o[2], o[1]))[:TOP]],
    }


# --- the server's own events


class EventLog:
    """The server's events for the review, one JSON object a line in <dataDir>/daily-review/events.jsonl: what it did,
    never a comment's body. The poll and the recovery actions' HTTP threads both write it."""

    def __init__(self, path: str, clock: Callable[[], float] = time.time):
        self.path = path
        self.clock = clock
        self._lock = threading.Lock()

    def record(self, kind: str, **fields) -> None:
        entry = {"time": round(self.clock(), 3), "kind": kind}
        entry.update({k: v for k, v in fields.items() if isinstance(v, (str, int, float, bool))})
        try:
            with self._lock:
                os.makedirs(os.path.dirname(self.path), exist_ok=True)
                with open(self.path, "a", encoding="utf-8") as f:
                    f.write(json.dumps(entry, sort_keys=True) + "\n")
        except OSError as e:
            log.warning("couldn't record the %s event for the daily review: %s", kind, e)

    def read(self, since: float, until: float) -> List[Dict]:
        events = []
        with self._lock:
            try:
                with open(self.path, encoding="utf-8") as f:
                    for line in f:
                        try:
                            e = json.loads(line)
                        except ValueError:
                            continue
                        if isinstance(e, dict) and isinstance(e.get("time"), (int, float)) and \
                                since <= e["time"] < until:
                            events.append(e)
            except FileNotFoundError:
                pass
        return events

    def prune(self, before: float) -> None:
        with self._lock:
            try:
                with open(self.path, encoding="utf-8") as f:
                    keep = [line for line in f if _event_time(line) >= before]
            except FileNotFoundError:
                return
            _write_atomic(self.path, "".join(keep))


def _event_time(line: str) -> float:
    try:
        return float(json.loads(line).get("time") or 0)
    except (ValueError, AttributeError, TypeError):
        return 0.0


def orchestrator_events(events: List[Dict]) -> Dict:
    """The orchestrator section of the digest: counts by kind, and the cluster-action calls by action, kind and
    object."""
    by_kind = Counter(e.get("kind", "?") for e in events)
    actions = Counter()
    for e in events:
        if e.get("kind") == "cluster-action":
            actions[f"{e.get('action', '?')} {e.get('object', '?')} {e.get('status', '?')}"] += 1
    nudges = Counter(e.get("what", "?") for e in events if e.get("kind") == "nudge")
    return {"counts": dict(sorted(by_kind.items())),
            "clusterActions": [{"call": k, "count": n} for k, n in sorted(actions.items(), key=lambda kv: (-kv[1], kv[0]))[:TOP]],
            "nudges": [{"what": k, "count": n} for k, n in sorted(nudges.items(), key=lambda kv: (-kv[1], kv[0]))[:TOP]]}


# --- the observability sweep


# Each (name, NRQL), {cluster} the cluster's name. FACETs and aggregates only: never a log line, which could hold a
# credential or personal data. Logs use cluster_name, the Kubernetes samples clusterName
NRQL = [
    ("errorLogs", "SELECT count(*) FROM Log WHERE cluster_name = '{cluster}' AND level IN ('error', 'ERROR', 'Error', "
                  "'fatal', 'FATAL', 'critical', 'CRITICAL') FACET namespace_name, container_name SINCE 1 day ago "
                  "LIMIT 10"),
    ("containerRestarts", "SELECT max(restartCount) - min(restartCount) AS restarts FROM K8sContainerSample WHERE "
                          "clusterName = '{cluster}' FACET namespaceName, containerName SINCE 1 day ago LIMIT 10"),
    ("oomKills", "SELECT count(*) FROM K8sContainerSample WHERE clusterName = '{cluster}' AND (reason = 'OOMKilled' "
                 "OR lastTerminatedExitReason = 'OOMKilled') FACET namespaceName, containerName SINCE 1 day ago "
                 "LIMIT 10"),
    ("pendingPods", "SELECT uniqueCount(podName) FROM K8sPodSample WHERE clusterName = '{cluster}' AND status = "
                    "'Pending' FACET namespaceName SINCE 1 day ago LIMIT 10"),
    ("incidents", "SELECT count(*) FROM NrAiIncident WHERE event = 'open' FACET conditionName SINCE 1 day ago "
                  "LIMIT 10"),
    ("pvcUsage", "SELECT max(fsUsedPercent) FROM K8sVolumeSample WHERE clusterName = '{cluster}' AND pvcName IS NOT "
                 "NULL FACET namespaceName, pvcName SINCE 1 day ago LIMIT 10"),
]
ENDPOINTS = {"US": "https://api.newrelic.com/graphql", "EU": "https://api.eu.newrelic.com/graphql"}
NERDGRAPH = ("query($account: Int!, $nrql: Nrql!) { actor { account(id: $account) { nrql(query: $nrql, timeout: 30) "
             "{ results } } } }")


def read_key(path: str = "", env: str = "NEW_RELIC_API_KEY") -> str:
    """The New Relic key: the file at path, a mounted Secret the kubelet updates, else the environment variable."""
    if path:
        try:
            with open(path, encoding="utf-8") as f:
                key = f.read().strip()
            if key:
                return key
        except OSError:
            pass
    return os.environ.get(env, "").strip()


def urllib_post(url: str, headers: Dict[str, str], body: bytes) -> Tuple[int, bytes]:
    request = urllib.request.Request(url, data=body, method="POST", headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=60) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read() or b""


class NewRelic:
    """NerdGraph's NRQL query, as nr-query calls it. The key is sent in the API-Key header and never logged."""

    def __init__(self, account: int, region: str, key: str,
                 transport: Callable[[str, Dict[str, str], bytes], Tuple[int, bytes]] = urllib_post):
        self.account = int(account)
        self.url = ENDPOINTS.get(region.upper(), ENDPOINTS["US"])
        self.key = key
        self.transport = transport

    def query(self, nrql: str) -> List[Dict]:
        body = json.dumps({"query": NERDGRAPH, "variables": {"account": self.account, "nrql": nrql}}).encode()
        status, raw = self.transport(self.url, {"API-Key": self.key, "Content-Type": "application/json"}, body)
        text = raw.decode("utf-8", "replace").replace(self.key, "[redacted]") if self.key else raw.decode("utf-8", "replace")
        if status >= 300:
            raise RuntimeError(f"NerdGraph answered {status}")
        data = json.loads(text)
        if data.get("errors"):
            raise RuntimeError(str((data["errors"][0] or {}).get("message", "an error"))[:200])
        return ((((data.get("data") or {}).get("actor") or {}).get("account") or {}).get("nrql") or {}) \
            .get("results") or []


def _row(result: Dict) -> Optional[Tuple[str, float]]:
    facet = result.get("facet")
    key = " / ".join(str(x) for x in facet) if isinstance(facet, list) else str(facet if facet is not None else "all")
    for k, v in result.items():
        if k in ("facet",) or (isinstance(facet, list) and v in facet):
            continue
        if isinstance(v, dict):  # e.g. uniqueCount's or a percentile's {"...": value}
            v = next((x for x in v.values() if isinstance(x, (int, float))), None)
        if isinstance(v, (int, float)) and not isinstance(v, bool):
            return key[:120], round(float(v), 2)
    return None


def observability(client: Optional[NewRelic], cluster: str) -> Dict:
    """The observability section of the digest: each query's rows, facet and value, or its error."""
    if client is None:
        return {}
    section = {}
    for name, nrql in NRQL:
        try:
            rows = [r for r in (_row(x) for x in client.query(nrql.format(cluster=cluster.replace("'", "")))
                                if isinstance(x, dict)) if r and r[1]]
            section[name] = {"rows": [list(r) for r in rows[:TOP]]}
        except Exception as e:  # noqa: BLE001 - one query failing mustn't stop the others
            section[name] = {"error": str(e)[:200]}
    return section


# --- comparing with the previous digest


def compare(today: Dict, previous: Optional[Dict]) -> Dict:
    """What changed since the previous digest: token and run deltas, new command shapes and sequences, and each
    observability row that is new or whose value changed."""
    if not previous:
        return {"previous": None}
    t, p = today.get("agent") or {}, previous.get("agent") or {}
    delta = {k: (t.get("totals") or {}).get(k, 0) - (p.get("totals") or {}).get(k, 0)
             for k in (*TOKEN_KINDS, "total", "runs", "sessions")}
    old_commands = {c["shape"]: c["count"] for c in p.get("commands") or []}
    new_commands = [c["shape"] for c in t.get("commands") or [] if c["shape"] not in old_commands]
    changed_commands = {c["shape"]: c["count"] - old_commands[c["shape"]] for c in t.get("commands") or []
                        if c["shape"] in old_commands and c["count"] != old_commands[c["shape"]]}
    old_sequences = {tuple(s["tools"]) for s in p.get("sequences") or []}
    new_sequences = [s["tools"] for s in t.get("sequences") or [] if tuple(s["tools"]) not in old_sequences]
    obs = {}
    for name, section in (today.get("observability") or {}).items():
        before = {r[0]: r[1] for r in ((previous.get("observability") or {}).get(name) or {}).get("rows") or []}
        new, changed = [], {}
        for key, value in section.get("rows") or []:
            if key not in before:
                new.append(key)
            elif value != before[key]:
                changed[key] = round(value - before[key], 2)
        gone = [k for k in before if k not in {r[0] for r in section.get("rows") or []}]
        if new or changed or gone:
            obs[name] = {"new": new, "changed": changed, "gone": gone}
    old_counts = (previous.get("orchestrator") or {}).get("counts") or {}
    counts = (today.get("orchestrator") or {}).get("counts") or {}
    return {"previous": previous.get("date"), "tokens": delta, "newCommands": new_commands,
            "changedCommands": changed_commands, "newSequences": new_sequences, "observability": obs,
            "orchestrator": {k: counts.get(k, 0) - old_counts.get(k, 0)
                             for k in sorted(set(counts) | set(old_counts)) if counts.get(k, 0) != old_counts.get(k, 0)}}


# --- the Markdown


def _n(value) -> str:
    return f"{value:,}" if isinstance(value, int) else str(value)


def _signed(value) -> str:
    return f"+{_n(value)}" if value > 0 else _n(value)


def _code(text: str) -> str:
    return "`" + str(text).replace("`", "'").replace("|", "\\|") + "`"


def _cell(text) -> str:
    return str(text).replace("|", "\\|").replace("\n", " ")


def markdown(digest: Dict) -> str:
    """The digest and its comparison as Markdown, at most MAX_MARKDOWN characters."""
    agent, changes = digest.get("agent") or {}, digest.get("changes") or {}
    totals = agent.get("totals") or {}
    lines = [f"## Digest for the 24 hours to {digest.get('until', '')}", ""]
    if changes.get("previous"):
        lines.append(f"Compared with the previous digest, {changes['previous']}: 🆕 marks what is new, (±n) what changed.")
    else:
        lines.append("There is no previous digest to compare with, so everything is new.")
    lines += ["", "### Agent activity, from the session store's transcripts", ""]
    d = changes.get("tokens") or {}

    def with_delta(key):
        return _n(totals.get(key, 0)) + (f" ({_signed(d[key])})" if d.get(key) else "")

    lines += ["| Sessions | Runs, estimated | Input | Output | Cache read | Cache write | Total tokens |",
              "| ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
              f"| {with_delta('sessions')} | {with_delta('runs')} | {with_delta('input')} | {with_delta('output')} | "
              f"{with_delta('cacheRead')} | {with_delta('cacheWrite')} | {with_delta('total')} |", ""]
    for title, key in (("By repository", "byRepo"), ("By class", "byClass")):
        if agent.get(key):
            lines += [f"**{title}**", "", "| | Sessions | Runs | Output | Total tokens |", "| --- | ---: | ---: | ---: | ---: |"]
            lines += [f"| {_cell(k)} | {v['sessions']} | {v['runs']} | {_n(v['output'])} | {_n(v['total'])} |"
                      for k, v in agent[key].items()]
            lines.append("")
    if agent.get("sessions"):
        lines += ["**The issues and pull requests that used the most tokens**", "",
                  "| | Class | Runs | Turns | Tool calls | Total tokens |", "| --- | --- | ---: | ---: | ---: | ---: |"]
        lines += [f"| {_cell(s['ref'])} | {_cell(s['class'])} | {s['runs']} | {s['turns']} | {s['toolCalls']} | "
                  f"{_n(s['total'])} |" for s in agent["sessions"]]
        lines.append("")
    if agent.get("commands"):
        new, changed = set(changes.get("newCommands") or []), changes.get("changedCommands") or {}
        lines += ["**The most common Bash command shapes**", "", "| Shape | Times | Sessions |", "| --- | ---: | ---: |"]
        for c in agent["commands"]:
            shape = c["shape"]
            delta = f" ({_signed(changed[shape])})" if shape in changed else ""
            lines.append(f"| {'🆕 ' if shape in new else ''}{_code(shape)} | {c['count']}{delta} | {c['sessions']} |")
        lines.append("")
    if agent.get("sequences"):
        new = {tuple(s) for s in changes.get("newSequences") or []}
        lines += ["**Tool-call sequences repeated across sessions**", "", "| Sequence | Times | Sessions |",
                  "| --- | ---: | ---: |"]
        lines += [f"| {'🆕 ' if tuple(s['tools']) in new else ''}{_code(' → '.join(s['tools']))} | {s['count']} | "
                  f"{s['sessions']} |" for s in agent["sequences"]]
        lines.append("")
    if agent.get("largestOutputs"):
        lines += ["**The largest tool outputs**, where the input tokens go", "", "| Bytes | Tool | Where |",
                  "| ---: | --- | --- |"]
        lines += [f"| {_n(o['bytes'])} | {_code(o['tool'])} | {_cell(o['ref'])} |" for o in agent["largestOutputs"]]
        lines.append("")
    orch = digest.get("orchestrator") or {}
    lines += ["### The orchestration server's events", ""]
    if orch.get("counts"):
        od = changes.get("orchestrator") or {}
        lines += ["| Event | Times |", "| --- | ---: |"]
        lines += [f"| {_cell(k)} | {v}{f' ({_signed(od[k])})' if od.get(k) else ''} |" for k, v in orch["counts"].items()]
        lines.append("")
        if orch.get("clusterActions"):
            lines += ["cluster-action calls, action, object and status: " +
                      ", ".join(f"{_code(a['call'])} ×{a['count']}" for a in orch["clusterActions"]), ""]
        if orch.get("nudges"):
            lines += ["Nudges: " + ", ".join(f"{_code(a['what'])} ×{a['count']}" for a in orch["nudges"]), ""]
    else:
        lines += ["None.", ""]
    obs = digest.get("observability")
    lines += ["### Observability sweep, New Relic", ""]
    if not obs:
        lines += ["Not run: no New Relic key or account is configured.", ""]
    else:
        oc = changes.get("observability") or {}
        for name, _ in NRQL:
            section = obs.get(name) or {}
            change = oc.get(name) or {}
            if section.get("error"):
                lines.append(f"- **{name}**: the query failed, {_cell(section['error'])}")
                continue
            rows = section.get("rows") or []
            parts = []
            for key, value in rows:
                mark = "🆕 " if key in (change.get("new") or []) else ""
                delta = (change.get("changed") or {}).get(key)
                parts.append(f"{mark}{_code(key)} {value:g}{f' ({_signed(delta)})' if delta else ''}")
            gone = change.get("gone") or []
            lines.append(f"- **{name}**: " + (", ".join(parts) if parts else "none") +
                         (f"; gone since: {', '.join(_code(g) for g in gone)}" if gone else ""))
        lines += ["", "The queries are in `images/claude-orchestrator/claude_orchestrator/review.py`, `NRQL`.", ""]
    text = "\n".join(lines)
    if len(text) > MAX_MARKDOWN:
        text = text[:MAX_MARKDOWN].rsplit("\n", 1)[0] + "\n\n(cut short, the digest was too long)\n"
    return text


def instructions(date: str, max_issues: int, label: str) -> str:
    """The agent's instructions, the daily issue's first part."""
    cap = ("Raise no issues today, dailyReview.maxIssues is 0: only comment with what you would have raised."
           if max_issues == 0 else
           f"Raise **at most {max_issues} issue{'s' if max_issues != 1 else ''}** from this review, the most valuable "
           f"first, with `raise-issue <owner/repo> \"<title>\" <body file>`.")
    return f"""The orchestration server's daily review for {date}, issue #250. It built the digest below in code, from \
the last 24 hours of the agent's transcripts, its own events and an observability sweep, compared with the previous \
day's. You decide what is worth acting on.

**Agent, for this issue:**

1. For each pattern in the digest worth acting on, e.g. a command shape many runs repeat, a tool-call sequence a \
tool could replace, a large tool output, a recovery action that keeps recurring, or an error, restart, OOMKill, \
Pending or PVC trend, decide where it belongs: the orchestration server's code, `images/claude-orchestrator`, a tool \
in the runner image, `images/arc-runner`, a CI check, the policy's text, `.github/actions/claude-agent/agent-policy.md`, \
or an investigation of an error pattern, in the repository it belongs to. Look at the evidence yourself, e.g. with \
`nr-query`, `kubectl` or `agent-activities`, before deciding.
2. Search the open issues first, `gh issue list --search "<words>"` and `repo-gh <owner/repo> issue list --search \
"<words>"`. Don't raise one an open issue already covers: comment on that one instead, if the digest adds to it.
3. {cap} Each must state the pattern, how often it happened, its token cost, the evidence, the query or the digest's \
figures, and the change you propose.
4. Make no change and open no pull request from this issue: the issues you raise do that, and a human reviews each.
5. Comment here with a summary: what you raised, with links, and what you left and why. Then close this issue with \
`gh issue close`. The next review opens a new issue labelled `{label}`.
"""


# --- the review


def _write_atomic(path: str, text: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".review-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass
        raise


class DailyReview:
    """Builds the digest once a day, stores it, and opens or updates the daily issue, see the module's docstring."""

    def __init__(self, config, client: Optional[Callable[[str], GitHub]], sessions_dir: str,
                 classify: Callable[[str, int], str] = lambda repo, number: "unknown",
                 newrelic=None, clock: Callable[[], float] = time.time,
                 events: Optional[EventLog] = None):
        self.config = config
        self.settings = config.daily_review
        self.client = client
        self.sessions_dir = sessions_dir
        self.classify = classify
        # A NewRelic client, or a function that makes one, or None, at each review, so a key that arrives after the
        # server started, e.g. a Secret synced later into its mounted file, is used without a restart
        self.newrelic = newrelic
        self.clock = clock
        self.directory = os.path.join(config.data_dir, "daily-review")
        self.events = events or EventLog(os.path.join(self.directory, "events.jsonl"), clock)
        self.actions: List[str] = []  # what it did, for the tests and the log

    @property
    def dry_run(self) -> bool:
        return bool(self.settings.dry_run or self.config.dry_run)

    def newrelic_client(self) -> Optional[NewRelic]:
        if self.newrelic is None or isinstance(self.newrelic, NewRelic):
            return self.newrelic
        try:
            client = self.newrelic()
        except Exception as e:  # noqa: BLE001 - the sweep is optional, the rest of the review still runs
            log.warning("daily review: couldn't set up the New Relic client, no observability sweep: %s", e)
            return None
        if client is None:
            log.info("daily review: no New Relic key or account, no observability sweep")
        return client

    # --- when

    def _state(self) -> Dict:
        try:
            with open(os.path.join(self.directory, "state.json"), encoding="utf-8") as f:
                return json.load(f) or {}
        except (OSError, ValueError):
            return {}

    def _save_state(self, state: Dict) -> None:
        _write_atomic(os.path.join(self.directory, "state.json"), json.dumps(state))

    def due(self) -> Optional[str]:
        """Today's date, when today's review is due and hasn't run, or its issue step failed and its retry is due,
        else None."""
        now = utc(self.clock())
        hour, minute = (int(x) for x in self.settings.time.split(":"))
        if (now.hour, now.minute) < (hour, minute):
            return None
        today = now.strftime("%Y-%m-%d")
        state = self._state()
        if state.get("last") != today:
            return today
        if state.get("pending") and int(state.get("tries") or 0) < MAX_TRIES and \
                self.clock() >= float(state.get("retryAt") or 0):
            return today
        return None

    def run_if_due(self) -> Optional[Dict]:
        """Builds, stores and publishes today's digest when it is due. When opening its issue fails, e.g. GitHub
        answers 502, it tries again with the stored digest every RETRY_MINUTES, up to MAX_TRIES times in all."""
        date = self.due()
        if not date:
            return None
        state = self._state()
        retry = state.get("last") == date
        tries = int(state.get("tries") or 0) + 1 if retry else 1
        # Recorded first, so a review that raises isn't run again every minute: it logs why and runs again tomorrow
        self._save_state({"last": date, "pending": False, "tries": tries})
        digest = self.load(date) if retry else None
        if digest is None:
            digest = self.build(date)
            self.store(digest)
        if self.publish(date, digest) is False:
            if tries < MAX_TRIES:
                retry_at = self.clock() + RETRY_MINUTES * 60
                self._save_state({"last": date, "pending": True, "tries": tries, "retryAt": retry_at})
                log.error("daily review %s: its issue wasn't opened, try %d of %d, trying again at %s", date, tries,
                          MAX_TRIES, utc(retry_at).strftime("%H:%MZ"))
            else:
                log.error("daily review %s: its issue wasn't opened after %d tries, skipped until tomorrow. The "
                          "digest is in %s", date, tries, os.path.join(self.directory, f"{date}.json"))
        return digest

    # --- the digest

    def previous(self, date: str) -> Optional[Dict]:
        """The latest digest stored before date."""
        try:
            names = sorted(n for n in os.listdir(self.directory) if re.match(r"^\d{4}-\d{2}-\d{2}\.json$", n) and n < f"{date}.json")
        except FileNotFoundError:
            return None
        for name in reversed(names):
            try:
                with open(os.path.join(self.directory, name), encoding="utf-8") as f:
                    return json.load(f)
            except (OSError, ValueError):
                continue
        return None

    def build(self, date: str) -> Dict:
        until = self.clock()
        since = until - 86400
        digest = {
            "date": date, "since": utc(since).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "until": utc(until).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "agent": agent_activity(self.sessions_dir, since, until, self.classify),
            "orchestrator": orchestrator_events(self.events.read(since, until)),
            "observability": observability(self.newrelic_client(), self.settings.newrelic_cluster),
        }
        digest["changes"] = compare(digest, self.previous(date))
        return digest

    def store(self, digest: Dict) -> None:
        _write_atomic(os.path.join(self.directory, f"{digest['date']}.json"), json.dumps(digest, indent=1, sort_keys=True))
        names = sorted(n for n in os.listdir(self.directory) if re.match(r"^\d{4}-\d{2}-\d{2}\.json$", n))
        for name in names[:-KEEP_DIGESTS]:
            os.unlink(os.path.join(self.directory, name))
        self.events.prune(self.clock() - KEEP_EVENT_DAYS * 86400)

    def load(self, date: str) -> Optional[Dict]:
        try:
            with open(os.path.join(self.directory, f"{date}.json"), encoding="utf-8") as f:
                return json.load(f)
        except (OSError, ValueError):
            return None

    def run(self, date: str) -> Dict:
        digest = self.build(date)
        self.store(digest)
        self.publish(date, digest)
        return digest

    def publish(self, date: str, digest: Dict) -> Optional[bool]:
        """Logs the digest in a dry run, else opens or updates the daily issue. True when done, False when the issue
        step failed and may work on a retry, None when it can't work, as there is no GitHub App."""
        text = markdown(digest)
        if self.dry_run:
            log.info("daily review %s, a dry run, opening no issue. The digest:\n%s", date, text)
            self.actions.append(f"dry run {date}")
            return True
        if self.client is None:
            log.error("daily review %s: there's no GitHub App to open its issue with, skipped", date)
            return None
        return self.open_issue(date, text) is not None

    # --- the issue

    def safe(self, text: str) -> str:
        phrase = self.config.trigger_phrase
        return text.replace(phrase, phrase[0] + "\u200b" + phrase[1:])

    def open_issue(self, date: str, digest_text: str) -> Optional[Dict]:
        repo = self.settings.repo or self.config.repositories[0].repo
        gh = self.client(repo)
        label = self.settings.label
        title = f"Orchestrator daily review, {date}"
        body = self.safe(f"{instructions(date, self.settings.max_issues, label)}\n{digest_text}\n---\nRaised by the "
                         f"Claude orchestration server's daily review.\n{MARKER.format(date=date)}\n")
        try:
            existing = [i for i in gh.paginate(f"/repos/{repo}/issues", {"state": "open", "labels": label})
                        if not i.get("pull_request") and (i.get("user") or {}).get("login") == self.config.orchestrator_bot]
        except GitHubError as e:
            log.error("daily review %s: couldn't list %s's open %s issues: %s", date, repo, label, e)
            return None
        try:
            if existing:
                issue = existing[0]
                gh.send("PATCH", f"/repos/{repo}/issues/{issue['number']}", {"title": title, "body": body})
                # The agent may have run on it already, a nudge starts it again for the new digest
                gh.send("POST", f"/repos/{repo}/issues/{issue['number']}/comments", {"body": (
                    f"{NUDGE} {date} -->\n{self.config.trigger_phrase}, the orchestration server has replaced this "
                    f"issue's digest with the review for {date}. Follow the instructions in the issue's description, "
                    f"for the new digest.")})
                self.actions.append(f"update {repo}#{issue['number']} {date}")
                log.info("daily review %s: updated %s", date, issue.get("html_url"))
                return issue
            labels = [label] + ([f"model:{self.settings.model}"] if self.settings.model else [])
            issue = gh.send("POST", f"/repos/{repo}/issues", {"title": title, "body": body, "labels": labels})
            # After it is opened, so the agent starts once, on the issue being opened, as verify_rollout does
            gh.send("POST", f"/repos/{repo}/issues/{issue['number']}/labels", {"labels": [self.config.label]})
            self.actions.append(f"open {repo}#{issue['number']} {date}")
            log.info("daily review %s: opened %s", date, issue.get("html_url"))
            return issue
        except GitHubError as e:
            log.error("daily review %s: couldn't open or update its issue on %s: %s", date, repo, e)
            return None

    # --- the loop

    def loop(self, stop: threading.Event, interval: float = 60) -> None:
        while not stop.is_set():
            try:
                self.run_if_due()
            except Exception:  # noqa: BLE001 - keep checking, it runs again tomorrow
                log.exception("the daily review failed")
            stop.wait(interval)


def next_time(now: float, hhmm: str) -> str:
    """When the review next runs, for the startup log line."""
    hour, minute = (int(x) for x in hhmm.split(":"))
    at = utc(now).replace(hour=hour, minute=minute, second=0, microsecond=0)
    if at.timestamp() <= now:
        at += timedelta(days=1)
    return at.strftime("%Y-%m-%dT%H:%MZ")
