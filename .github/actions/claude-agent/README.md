**Confidentiality:** Public
**Status:** DRAFT - UNREVIEWED

# Claude agent action

The composite action run by the reusable workflow `.github/workflows/claude-agent.yaml`, see the Claude agent section
of the repository's README.

| File | Purpose |
| ---- | ------- |
| `action.yml` | Gets the agent's GitHub tokens, installs its policy, `raise-issue` and `report-origin`, sets the prompt, e.g. for the agents' issues and reports, and runs claude-code-action |
| `agent-policy.md` | The agent's rules, installed as `~/.claude/CLAUDE.md` on the runner |
| `select-model` | Chooses the run's model: a `/model <name>` line in the human's comment, review or new issue that started the run, a `model:<name>` label on the issue or pull request, or the `model` input, only from the `models` allowlist |
| `model-trailer` | A `prepare-commit-msg` hook installed in the agent's checkout, adds a `Claude-Agent-Model:` trailer with the run's model to each commit, for the Claude reviewer's `reviewer-model` |
| `mcp-config` | Writes the agent's MCP configuration: Grafana's read-only MCP server when the runner's `CLAUDE_AGENT_GRAFANA_URL` is set, and New Relic's remote MCP server, limited to its read tools, when `CLAUDE_AGENT_NEWRELIC_ACCOUNT_ID` and `NEW_RELIC_API_KEY` are and `CLAUDE_AGENT_NEWRELIC_MCP` is `true`, issue #226, see Metrics, logs and alerts in the repository's README, and the orchestration server's own, `orchestrator`, when the runner has its URL and token and the server answers `/mcp`, issue #259, unless `CLAUDE_AGENT_ORCHESTRATOR_MCP` is `false`, see the orchestrator's README, "The MCP server for the agent" |
| `orchestrator-mcp-headers` | The orchestration server's MCP server's `headersHelper`: prints the `Authorization` header from the runner's projected token, `CLAUDE_AGENT_SESSION_TOKEN_FILE`, so the token is never in the MCP configuration |
| `newrelic-mcp-headers` | New Relic's MCP server's `headersHelper`: prints the `api-key` header from `NEW_RELIC_API_KEY`, so the key is never in the MCP configuration |
| `nr-query` | Lets the agent run NRQL on the runner scale set's New Relic account through NerdGraph and prints the results as JSON. It never prints the key |
| `observability-line` | Prints "This run"'s Observability line from the MCP configuration: which of Grafana and New Relic the agent can read |
| `mint-issue-tokens.sh` | Mints the tokens for the other repositories, contents and pull requests read and issues write, the App's private key stays in this step |
| `pr-review-comments` | Lets the agent read a pull request's reviews and inline comments, read-only, it is denied `gh api` |
| `read-repo` | Lets the agent clone another repository, read-only, into an ignored directory in its workspace |
| `repo-gh` | Lets the agent read another repository's issues and pull requests |
| `push-branch` | Pushes the agent's current branch, if it starts with the branch prefix. `--rebased` pushes a branch the agent rebased on the default branch, only if it contains the default branch, with `--force-with-lease` so it never drops a commit pushed since the agent fetched, then requests a review again from the human reviewers of the branch's open pull request, issue #202 |
| `agent-session` | Keeps the agent's Claude Code session for each issue or pull request between runs, in the cluster's session store: sends the session to it after a run, and before the next fetches it, a pull request falling back to the issues it closes, checks it and puts it in place, so the run resumes it with `--resume`. Its header describes the store's API |
| `agent-status` | Posts the run's status comment when it starts, edits it when it finishes, and tells a queued run whether an earlier run already handled what started it |
| `cluster-action` | Lets the agent ask the orchestration server to restart a workload, delete something Flux or a controller recreates, reconcile a Flux object, force a HelmRelease, suspend and resume a Kustomization or HelmRelease, issue #136, or clear a HelmRelease stuck deleting, deleting its own custom resources, issue #163, then uninstalling it without its hooks, issue #161, never to change a live object's settings. It uses the session store's URL and token, and prints the server's answer. See the orchestrator's README, "The recovery actions API" |
| `dispatched-event` | Used by `authorise` and the agent's run when the orchestration server started it with `workflow_dispatch`, issue #204: reads the event the dispatch's inputs name back from GitHub, checks it is on that issue or pull request and by that sender, and writes it as the event the rest of the run reads |
| `agent-activities` | Lets the agent read the orchestration server's status API, issue #204: the activities other agents are running, waiting or paused on, their priority and why they wait, so it can comment on their issues. See the orchestrator's README, "Starting the agent" |
| `start-issue` | Lets the agent ask the orchestration server to start the agent on another open issue of its repository, with the agent's label, that waited on what it followed, e.g. once the pull request it waited for has merged, issue #267: `start-issue <number> <issue> --reason "<why>"`. The server checks and rate-limits it, posts a notice on the issue and queues a `start` event, which `dispatched-event` reads back and `authorise` takes only from the server's App. The MCP tool `start_issue` does the same. See the orchestrator's README, "Starting the agent on another issue" |
| `new-comments` | Lets the agent see the comments, reviews and inline comments humans, and the agents' reports, added while it worked, it runs it before it finishes |
| `wait-checks` | Lets the agent wait for its pull request's checks, and between polls runs `new-comments`, so it stops waiting to answer a human who comments while CI runs |
| `activity-log` | Claude Code `PreToolUse` hook that writes each tool call, and what the agent said before it, to the run's log as it happens |
| `pr-trust` | Sets claude-code-action's `restrict_untrusted_prs` to `false` only on the agent's own pull requests, opened by its bot from a branch in the repository with the branch prefix, so it can build and test the changes a review asks for. Every other pull request keeps the restriction |
| `watch-merge-runs` | Used by the merge job, not the agent: watches the workflow runs a merge starts and raises an issue for the agent when one fails |
| `raise-issue` | Lets the agent raise an issue on another repository, for that repository's agent, or on this one, labelled with the agent's label so the agent acts on every later comment, and recording the issue it was raised from with a `<!-- claude-origin -->` marker |
| `report-origin` | Lets the agent report an issue's outcome on the issue it was raised from, as a comment starting with a `<!-- claude-agent-report -->` marker, which starts that issue's agent. The merge job uses it to report merges |
| `wait-pr-checks` | Used by the merge job, not the agent: waits for every workflow run on the approved commit to pass before merging, reruns failures that look transient, and reports failures on the pull request and its issues |
| `wait-agent-runs` | Used by the merge job, not the agent: before merging, waits for the agent's runs still going on the pull request or the issues it closes, so a merge doesn't close an issue while the agent is answering on it |
