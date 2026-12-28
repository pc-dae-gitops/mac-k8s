"""Runs the session store's HTTP server, with the recovery actions when they are turned on and the events API, the
scheduler, in dry-run mode, and the poll loop.

usage: python -m claude_orchestrator [--config <file>] [--once]
Environment: GITHUB_APP_ID and GITHUB_APP_PRIVATE_KEY, the orchestrator GitHub App's, from its Secret. Without them only
the session store runs, the poll loop logs that it can't start. For a dry run from a laptop, --once --dry-run with a
GITHUB_TOKEN that can read the repositories polls once with it, e.g. GITHUB_TOKEN="$(gh auth token)".
"""

import argparse
import logging
import os
import signal
import sys
import threading
import time

from . import config as config_module
from .actions import Actions
from .events import EventQueue, Events, Managed, Scheduler
from .github import AppAuth, GitHub
from .kube import Kube, own_namespace
from .orchestrator import Orchestrator, State
from .sessions import SessionStore, TokenReviewer, serve

log = logging.getLogger("claude_orchestrator")


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(prog="claude_orchestrator")
    parser.add_argument("--config", default=os.environ.get("CLAUDE_ORCHESTRATOR_CONFIG", "/etc/claude-orchestrator/config.json"))
    parser.add_argument("--once", action="store_true", help="poll once, without the session store, and exit")
    parser.add_argument("--dry-run", action="store_true", help="only log what it would do, whatever the config says")
    args = parser.parse_args(argv)
    logging.basicConfig(level=os.environ.get("LOG_LEVEL", "INFO"),
                        format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    config = config_module.load(args.config)
    if args.dry_run:
        config.dry_run = True
    log.info("watching %s, dry run %s", ", ".join(r.repo for r in config.repositories) or "nothing", config.dry_run)

    store = SessionStore(os.path.join(config.data_dir, "sessions"))
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    signal.signal(signal.SIGINT, lambda *_: stop.set())
    app_id = os.environ.get("GITHUB_APP_ID", "").strip()
    key = os.environ.get("GITHUB_APP_PRIVATE_KEY", "").strip()
    token = os.environ.get("GITHUB_TOKEN", "").strip()
    auth = AppAuth(app_id, key, config.github_api) if app_id and key else None

    server = None
    actions = None
    if not args.once:
        if config.actions.enabled and auth:
            # Its own GitHub clients, the HTTP server's threads don't share the poll's
            action_clients = {}

            def action_client(repo: str) -> GitHub:
                if repo.lower() not in action_clients:
                    action_clients[repo.lower()] = GitHub(config.github_api, lambda: auth.token(repo))
                return action_clients[repo.lower()]

            actions = Actions(config, Kube(), action_client, own_namespace())
            log.info("recovery actions on, dry run %s, denied namespaces %s", actions.dry_run,
                     ", ".join(sorted(actions.denied)))
        elif config.actions.enabled:
            log.error("recovery actions are turned on, but there's no GitHub App to check the issues with, so they "
                      "are off")
        # The events API and the scheduler, in dry-run mode, issue #192. Their own GitHub clients, for the threads
        event_clients = {}

        def event_client(repo: str) -> GitHub:
            if repo.lower() not in event_clients:
                event_clients[repo.lower()] = GitHub(config.github_api, lambda: auth.token(repo))
            return event_clients[repo.lower()]

        queue = EventQueue(os.path.join(config.data_dir, "queue.json"))
        scheduler = Scheduler(config, queue, event_client if auth else None)
        events = Events(TokenReviewer(config.events_audience), queue,
                        Managed(config, (lambda repo: GitHub(config.github_api, lambda: auth.token(repo)))
                                if auth else None),
                        scheduler.notify)
        intake = [r.repo for r in config.repositories if r.intake_namespace]
        log.info("events API on for %s, the scheduler in dry-run mode, acknowledgement comments %s",
                 ", ".join(intake) or "no repository, none has an intakeNamespace",
                 "on" if config.acknowledge else "off")
        threading.Thread(target=scheduler.run, args=(stop,), name="scheduler", daemon=True).start()
        server = serve(config, store, TokenReviewer(config.session_audience), actions=actions, events=events)
        threading.Thread(target=server.serve_forever, name="session-store", daemon=True).start()
        log.info("session store listening on :%s", config.listen_port)
    if (not app_id or not key) and token and args.once and config.dry_run:
        log.info("polling once with GITHUB_TOKEN, a dry run")
        orchestrator = Orchestrator(config, lambda repo: GitHub(config.github_api, lambda: token), State(None))
        orchestrator.poll()
        log.info("would have: %s", "; ".join(orchestrator.actions) or "nothing to do")
        return 0
    if not app_id or not key:
        log.error("GITHUB_APP_ID or GITHUB_APP_PRIVATE_KEY isn't set, not polling GitHub, only the session store runs")
        if args.once:
            return 1
        stop.wait()
        server.shutdown()
        return 0

    clients = {}

    def client(repo: str) -> GitHub:
        if repo.lower() not in clients:
            clients[repo.lower()] = GitHub(config.github_api, lambda: auth.token(repo))
        return clients[repo.lower()]

    orchestrator = Orchestrator(config, client, State(os.path.join(config.data_dir, "state.json")))
    state = orchestrator.state
    next_poll = next_clean = next_remind = 0.0
    while not stop.is_set():
        now = time.time()
        try:
            if now >= next_poll:
                orchestrator.poll()
                next_poll = now + config.poll_seconds
            else:
                orchestrator.advance_merges()
            if now >= next_clean and not args.once:
                orchestrator.clean_sessions(store)
                next_clean = now + 86400
            if actions and now >= next_remind:
                reminders = state.data.setdefault("suspendReminders", {})
                before = dict(reminders)
                actions.remind_suspended(reminders)
                if reminders != before:
                    state.save()
                next_remind = now + 3600
        except Exception:  # noqa: BLE001 - keep polling
            log.exception("poll failed")
        if args.once:
            break
        stop.wait(config.merge_poll_seconds)
    if server:
        server.shutdown()
    return 0


if __name__ == "__main__":
    sys.exit(main())
