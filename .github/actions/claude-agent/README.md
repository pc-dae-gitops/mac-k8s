**Confidentiality:** Public
**Status:** DRAFT - UNREVIEWED

# Claude agent action

The composite action run by the reusable workflow `.github/workflows/claude-agent.yaml`, see the Claude agent section
of the repository's README.

| File | Purpose |
| ---- | ------- |
| `action.yml` | Gets the agent's GitHub tokens, installs its policy and `raise-issue`, and runs claude-code-action |
| `agent-policy.md` | The agent's rules, installed as `~/.claude/CLAUDE.md` on the runner |
| `mint-issue-tokens.sh` | Mints the issue-only tokens for the other repositories, the App's private key stays in this step |
| `pr-review-comments` | Lets the agent read a pull request's reviews and inline comments, read-only, it is denied `gh api` |
| `raise-issue` | Lets the agent raise an issue on another repository, for that repository's agent |
