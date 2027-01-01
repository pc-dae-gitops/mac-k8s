"""The server's log format, issue #252: text, the default, or JSON, one object per line, with LOG_FORMAT=json.

A JSON line has time, UTC ISO 8601 with milliseconds, level, logger and message, and, on warnings and errors, a stable
event: the one the log call passes, logging's extra={"event": ...}, e.g. merge_give_up or poll_exception, else
github_error or kube_error when an argument or the exception is a GitHubError or KubeError, else <module>_<level>, e.g.
scheduler_warning. An exception's traceback is in exception, in the same line, so New Relic, which parses a JSON line
into attributes, has level, event and exception to alert on, and a traceback isn't split over many lines.
"""

import json
import logging
import os
from datetime import datetime, timezone
from typing import Optional

TEXT_FORMAT = "%(asctime)s %(levelname)s %(name)s: %(message)s"
FORMATS = ("text", "json")


def event_of(record: logging.LogRecord) -> Optional[str]:
    """The record's stable event, None below WARNING unless the call passed one."""
    explicit = getattr(record, "event", None)
    if explicit:
        return str(explicit)
    if record.levelno < logging.WARNING:
        return None
    # Imported here, so this module loads without the server's dependencies
    from .github import GitHubError
    from .kube import KubeError
    args = record.args if isinstance(record.args, tuple) else (record.args,) if record.args else ()
    errors = list(args) + ([record.exc_info[1]] if record.exc_info and record.exc_info[1] else [])
    if any(isinstance(e, GitHubError) for e in errors):
        return "github_error"
    if any(isinstance(e, KubeError) for e in errors):
        return "kube_error"
    module = record.name.rsplit(".", 1)[-1]
    return f"{module}_{record.levelname.lower()}"


class JsonFormatter(logging.Formatter):
    def format(self, record: logging.LogRecord) -> str:
        line = {
            "time": datetime.fromtimestamp(record.created, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.")
            + f"{int(record.msecs):03d}Z",
            "level": record.levelname,
            "logger": record.name,
            "message": record.getMessage(),
        }
        event = event_of(record)
        if event:
            line["event"] = event
        if record.exc_info:
            line["exception"] = self.formatException(record.exc_info)
        elif record.exc_text:
            line["exception"] = record.exc_text
        if record.stack_info:
            line["stack"] = self.formatStack(record.stack_info)
        return json.dumps(line, ensure_ascii=False, default=str)


def log_format(value: Optional[str] = None) -> str:
    """LOG_FORMAT, text or json, in any case, text when unset. Raises ValueError for anything else."""
    fmt = (value if value is not None else os.environ.get("LOG_FORMAT", "")).strip().lower() or "text"
    if fmt not in FORMATS:
        raise ValueError(f"LOG_FORMAT {fmt!r} isn't text or json")
    return fmt


def setup(level: str = "INFO", fmt: str = "text") -> None:
    """Configures the root logger's one handler, on stderr, in the format."""
    handler = logging.StreamHandler()
    handler.setFormatter(JsonFormatter() if fmt == "json" else logging.Formatter(TEXT_FORMAT))
    logging.basicConfig(level=level, handlers=[handler], force=True)
