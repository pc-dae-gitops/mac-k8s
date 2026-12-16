#!/usr/bin/env bash

# Tests the Claude agent workflow's authorise check, the "Check the triggering user can write to the repository" step of
# .github/workflows/claude-agent.yaml: runs the step's script, taken from the workflow with yq, with a stub gh, for the
# agent's bot, a trusted bot such as the Claude monitor's, and people with and without write access, and checks who it
# allows. Needs yq.
# Usage: bin/ci-claude-agent-authorise.sh
# Version: 1.0

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
WORKFLOW="${ROOT_DIR}/.github/workflows/claude-agent.yaml"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

yq '.jobs.authorise.steps[] | select(.id == "check") | .run' "${WORKFLOW}" > "${work}/check.sh"
if [[ ! -s "${work}/check.sh" ]]; then
    echo "FAIL: no authorise check step in ${WORKFLOW}" >&2
    exit 1
fi
trusted="$(yq '.on.workflow_call.inputs.trusted-issue-bots.default' "${WORKFLOW}")"
[[ "${trusted}" == *"pc-dae-claude-monitor[bot]"* ]] || {
    echo "FAIL: the Claude monitor's bot isn't a trusted issue bot by default: ${trusted}" >&2
    exit 1
}

# A stub gh: the collaborator permission API, writer can write, reader can read, a bot is not a collaborator
mkdir -p "${work}/bin"
cat > "${work}/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$*" in
  *collaborators/writer/permission*) echo write ;;
  *collaborators/reader/permission*) echo read ;;
  *) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
esac
GH
chmod 755 "${work}/bin/gh"

failures=0
# expect <true|false> <actor> <event> <action> [<labelled> [<review body>]]
function expect() {
    local want="$1" got
    : > "${work}/output"
    env -i PATH="${work}/bin:${PATH}" GITHUB_OUTPUT="${work}/output" GITHUB_REPOSITORY=o/r GH_TOKEN=x \
        ACTOR="$2" AGENT_BOT="pc-dae-claude-agent[bot]" TRUSTED_BOTS="${trusted}" EVENT="$3" ACTION="$4" \
        LABELLED="${5:-false}" REVIEW_BODY="${6:-}" bash -e "${work}/check.sh" >/dev/null 2>&1 || true
    got="$(sed -n 's/^allowed=//p' "${work}/output")"
    if [[ "${got}" != "${want}" ]]; then
        echo "FAIL: $2 $3 $4 labelled=${5:-false}: expected allowed=${want}, got ${got:-nothing}" >&2
        failures=$((failures + 1))
    fi
}

expect true "pc-dae-claude-agent[bot]" issues opened
expect false "pc-dae-claude-agent[bot]" issue_comment created true
expect true "pc-dae-claude-agent[bot]" pull_request_review submitted false "<!-- claude-reviewer --> ok"
# The monitor opens an issue with the agent's label: one run, for the opened event, not for its labelled event
expect true "pc-dae-claude-monitor[bot]" issues opened true
expect false "pc-dae-claude-monitor[bot]" issues labeled true
expect false "pc-dae-claude-monitor[bot]" issues opened false
expect false "pc-dae-claude-monitor[bot]" issue_comment created true
# A bot that isn't trusted, and a person named like a trusted bot without [bot]
expect false "someone-else[bot]" issues opened true
expect false "pc-dae-claude-monitor" issues opened true
expect true writer issues labeled true
expect true writer issue_comment created true
expect false reader issues opened true

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} test(s) failed" >&2
    exit 1
fi
echo "the Claude agent's authorise check tests passed"
