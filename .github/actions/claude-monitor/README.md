**Confidentiality:** Public
**Status:** DRAFT - REVIEWED BY AI

# Claude monitor action

The composite action run by the reusable workflow `.github/workflows/claude-monitor.yaml`, see the Claude monitor
section of the repository's README.

| File | Purpose |
| ---- | ------- |
| `action.yml` | Gets the monitor's limited GitHub tokens, finds the failed runs, installs its policy and tools, runs claude-code-action, and records the runs as handled |
| `monitor-policy.md` | The monitor's rules, installed as `~/.claude/CLAUDE.md` on the runner |
| `find-failed-runs` | Lists the failed runs not yet handled, also used by the workflow's `find` job. `--filter` filters a saved list, for the tests |
| `rerun-run` | Reruns a run's failed jobs with the workflow's `GITHUB_TOKEN`, up to the attempt limit |
| `monitor-issue` | Raises an issue labelled `claude` and `claude-monitor` for the agent, or adds to an open one with the same title, up to the open issue limit |
| `monitor-comment` | Comments on an issue or pull request, `--agent` hands it to the agent, up to the hand-off limit |
| `record-runs` | Records the handled runs on the monitor log issue |

The monitor also uses `mint-issue-tokens.sh`, `raise-issue`, `read-repo` and `repo-gh` from `../claude-agent`.
`bin/ci-claude-actions.sh` tests the scripts.
