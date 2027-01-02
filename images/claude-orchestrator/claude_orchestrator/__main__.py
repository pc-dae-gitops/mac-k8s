"""Runs the session store's HTTP server, with the recovery actions when they are turned on, the events and status
APIs and the scheduler that starts the agent's runs, issue #204, and the poll loop.

usage: python -m claude_orchestrator [--config <file>] [--once]
Environment: GITHUB_APP_ID and GITHUB_APP_PRIVATE_KEY, the orchestrator GitHub App's, from its Secret, and, for the
daily review's observability sweep, issue #250, NEW_RELIC_API_KEY_FILE, the path of a file holding a read-only user's
key, read at each review, or NEW_RELIC_API_KEY, optional. Without the App's credentials only the session store runs, the
poll loop logs that it can't start. For a dry run from a laptop, --once --dry-run with a GITHUB_TOKEN that can read the
repositories polls once with it, e.g. GITHUB_TOKEN="$(gh auth token)".
"""

import argparse
import logging
import os
import signal
import sys
import threading
import time

from . import config as config_module
from . import logs
from .actions import Actions
from .activities import Activities, Events, Managed
from .github import AppAuth, GitHub
from .kube import Kube, own_namespace
from .mcp_server import McpServer
from .orchestrator import Orchestrator, State, own_version
from .review import DailyReview, EventLog, NewRelic, next_time, read_key
from .scheduler import Scheduler, classify
from .sessions import SessionStore, TokenReviewer, serve
from .starts import Starter
from .tools import Tools

log = logging.getLogger("claude_orchestrator")


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(prog="claude_orchestrator")
    parser.add_argument("--config", default=os.environ.get("CLAUDE_ORCHESTRATOR_CONFIG", "/etc/claude-orchestrator/config.json"))
    parser.add_argument("--once", action="store_true", help="poll once, without the session store, and exit")
    parser.add_argument("--dry-run", action="store_true", help="only log what it would do, whatever the config says")
    args = parser.parse_args(argv)
    # LOG_FORMAT=json logs one JSON object per line, issue #252. A value it doesn't know logs text, with a warning,
    # rather than stopping the server
    try:
        fmt, bad_format = logs.log_format(), None
    except ValueError as e:
        fmt, bad_format = "text", e
    logs.setup(os.environ.get("LOG_LEVEL", "INFO"), fmt)
    if bad_format:
        log.warning("%s, logging text", bad_format, extra={"event": "config_error"})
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
    # The activities and the scheduler that starts the agent's runs, issue #204, with their own GitHub clients, as they
    # run in their own thread. The merges in progress come from the poll's state, once it exists
    activities = Activities(os.path.join(config.data_dir, "activities.json"))
    scheduler_clients = {}

    def scheduler_client(repo: str) -> GitHub:
        if repo.lower() not in scheduler_clients:
            scheduler_clients[repo.lower()] = GitHub(config.github_api, lambda: auth.token(repo))
        return scheduler_clients[repo.lower()]

    holder = {}
    managed = Managed(config, scheduler_client if auth else None)
    kube = Kube() if os.environ.get("KUBERNETES_SERVICE_HOST") else None
    scheduler = Scheduler(config, activities, scheduler_client if auth else None, kube=kube,
                          merges=lambda: list(holder["state"].merges.values()) if "state" in holder else [],
                          managed=managed)
    events = Events(TokenReviewer(config.events_audience), activities, managed, scheduler)
    # The daily review, issue #250: the poll and the recovery actions record their events for it
    review_settings = config.daily_review
    recorder = EventLog(os.path.join(config.data_dir, "daily-review", "events.jsonl")) \
        if review_settings.enabled and not args.once else None
    if not args.once:
        if config.actions.enabled and auth:
            # Its own GitHub clients, the HTTP server's threads don't share the poll's
            action_clients = {}

            def action_client(repo: str) -> GitHub:
                if repo.lower() not in action_clients:
                    action_clients[repo.lower()] = GitHub(config.github_api, lambda: auth.token(repo))
                return action_clients[repo.lower()]

            actions = Actions(config, Kube(), action_client, own_namespace())
            actions.recorder = recorder
            log.info("recovery actions on, dry run %s, denied namespaces %s", actions.dry_run,
                     ", ".join(sorted(actions.denied)))
        elif config.actions.enabled:
            log.error("recovery actions are turned on, but there's no GitHub App to check the issues with, so they "
                      "are off")
        # The MCP server for the agent, issue #259: the tools over the same port and token check. Its own GitHub
        # clients, as the HTTP server's threads don't share the poll's
        mcp_clients = {}

        def mcp_client(repo: str) -> GitHub:
            if repo.lower() not in mcp_clients:
                mcp_clients[repo.lower()] = GitHub(config.github_api, lambda: auth.token(repo))
            return mcp_clients[repo.lower()]

        # Starting the agent on another issue for an agent, issue #267, with its own GitHub clients too
        starter = None
        if auth:
            start_clients = {}

            def start_client(repo: str) -> GitHub:
                if repo.lower() not in start_clients:
                    start_clients[repo.lower()] = GitHub(config.github_api, lambda: auth.token(repo))
                return start_clients[repo.lower()]

            starter = Starter(config, events, start_client)
            starter.recorder = recorder
        try:
            mcp = McpServer(Tools(config, actions=actions, events=events, scheduler=scheduler,
                                  client=mcp_client if auth else None, starter=starter),
                            version=own_version()).start()
        except Exception:  # noqa: BLE001 - the other APIs still run without it
            log.exception("the MCP server couldn't start, the agent has the scripts", extra={"event": "mcp_failed"})
            mcp = None
        server = serve(config, store, TokenReviewer(config.session_audience), actions=actions, events=events, mcp=mcp,
                       starter=starter)
        threading.Thread(target=server.serve_forever, name="session-store", daemon=True).start()
        log.info("session store listening on :%s", config.listen_port)
    if (not app_id or not key) and token and args.once and config.dry_run:
        log.info("polling once with GITHUB_TOKEN, a dry run")
        orchestrator = Orchestrator(config, lambda repo: GitHub(config.github_api, lambda: token), State(None))
        orchestrator.poll()
        log.info("would have: %s", "; ".join(orchestrator.actions) or "nothing to do")
        return 0
    if not app_id or not key:
        log.error("GITHUB_APP_ID or GITHUB_APP_PRIVATE_KEY isn't set, not polling GitHub, only the session store runs",
                  extra={"event": "no_github_app"})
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

    # kube and the namespace read its own HelmRelease, for the self rollout check after a self-merge, issue #253
    orchestrator = Orchestrator(config, client, State(os.path.join(config.data_dir, "state.json")),
                                activities=activities, kube=kube, namespace=own_namespace())
    orchestrator.recorder = recorder
    log.info("version %s, checking its own rollout after a self-merge with %s", orchestrator.version or "unknown",
             "an agent" if config.rollout_check == "agent" else "itself")
    state = orchestrator.state
    holder["state"] = state
    if recorder is not None:
        def activity_class(repo: str, number: int) -> str:
            a = activities.get(repo, number)
            return classify(scheduler.rules, a)["name"] if a and a.get("enriched") else "unknown"

        key_file = os.environ.get("NEW_RELIC_API_KEY_FILE", "").strip()

        def newrelic():
            # Read at each review, so a Secret synced after the server started is used, issue #250
            key = read_key(key_file)
            return NewRelic(int(review_settings.newrelic_account), review_settings.newrelic_region, key) \
                if key and review_settings.newrelic_account and review_settings.newrelic_cluster else None
        # Its own GitHub clients, it runs in its own thread
        review_clients = {}

        def review_client(repo: str) -> GitHub:
            if repo.lower() not in review_clients:
                review_clients[repo.lower()] = GitHub(config.github_api, lambda: auth.token(repo))
            return review_clients[repo.lower()]

        # auth is always set here, main returns earlier without the App, but the review checks for no client
        review = DailyReview(config, review_client if auth else None, store.directory, activity_class, newrelic,
                             events=recorder)
        log.info("daily review on, next at %s, %s, observability sweep %s", next_time(time.time(), review_settings.time),
                 "a dry run" if review.dry_run else f"opening its issue on "
                 f"{review_settings.repo or config.repositories[0].repo}",
                 "on" if newrelic() else "off for now, it needs a key, in NEW_RELIC_API_KEY_FILE's file or "
                 "NEW_RELIC_API_KEY, and dailyReview.newRelic's accountId and cluster, and checks again at each review")
        threading.Thread(target=review.loop, args=(stop,), name="daily-review", daemon=True).start()
    if not args.once:
        log.info("scheduler %s, events API on for %s", "starting the agent's runs" if scheduler.dispatching() else
                 "off, the agent runs directly: dryRun, rules.enabled false or no GitHub App",
                 ", ".join(r.repo for r in config.repositories if r.events_namespace) or
                 "no repository, none has an eventsNamespace")
        threading.Thread(target=scheduler.run, args=(stop,), name="scheduler", daemon=True).start()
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
            log.exception("poll failed", extra={"event": "poll_exception"})
        if args.once:
            break
        stop.wait(config.merge_poll_seconds)
    if server:
        server.shutdown()
    return 0


if __name__ == "__main__":
    sys.exit(main())
