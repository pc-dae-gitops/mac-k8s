**Confidentiality:** Public
**Status:** DRAFT - UNREVIEWED

# Claude agent action

The composite action run by the reusable workflow `.github/workflows/claude-agent.yaml`, see the Claude agent section
of the repository's README.

| File | Purpose |
| ---- | ------- |
| `action.yml` | Gets the agent's GitHub tokens, installs its policy and `raise-issue`, and runs claude-code-action |
| `agent-policy.md` | The agent's rules, installed as `~/.claude/CLAUDE.md` on the runner |
| `mcp-config` | Writes the agent's MCP configuration, Grafana's read-only MCP server when the runner's `CLAUDE_AGENT_GRAFANA_URL` is set, see Metrics, logs and alerts in the repository's README |
| `mint-issue-tokens.sh` | Mints the tokens for the other repositories, contents and pull requests read and issues write, the App's private key stays in this step |
| `pr-review-comments` | Lets the agent read a pull request's reviews and inline comments, read-only, it is denied `gh api` |
| `read-repo` | Lets the agent clone another repository, read-only, into an ignored directory in its workspace |
| `repo-gh` | Lets the agent read another repository's issues and pull requests |
| `push-branch` | Pushes the agent's current branch, if it starts with the branch prefix. `--rebased` pushes a branch the agent rebased on the default branch, only if it contains the default branch, with `--force-with-lease` so it never drops a commit pushed since the agent fetched |
| `agent-status` | Posts the run's status comment when it starts, edits it when it finishes, and tells a queued run whether an earlier run already handled what started it |
| `new-comments` | Lets the agent see the comments, reviews and inline comments humans added while it worked, it runs it before it finishes |
| `activity-log` | Claude Code `PreToolUse` hook that writes each tool call, and what the agent said before it, to the run's log as it happens |
| `pr-trust` | Sets claude-code-action's `restrict_untrusted_prs` to `false` only on the agent's own pull requests, opened by its bot from a branch in the repository with the branch prefix, so it can build and test the changes a review asks for. Every other pull request keeps the restriction |
| `watch-merge-runs` | Used by the merge job, not the agent: watches the workflow runs a merge starts and raises an issue for the agent when one fails |
| `raise-issue` | Lets the agent raise an issue on another repository, for that repository's agent, or on this one, labelled with the agent's label so the agent acts on every later comment |
