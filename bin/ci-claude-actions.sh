#!/usr/bin/env bash

# Checks the Claude actions' scripts, .github/actions/*/: shellcheck on every bash script, then tests the Claude
# monitor's scripts with a stub gh, which logs its calls and answers from files: find-failed-runs' filtering,
# rerun-run's attempt limit, monitor-comment's hand-off limit and marker, monitor-issue's de-duplication and open issue
# limit, and record-runs' log issue and handled markers, and the Claude agent's raise-issue, which labels the issues it
# raises with the agent's label. Needs jq, installs shellcheck with bin/ci-tools.sh.
# Usage: bin/ci-claude-actions.sh
# Version: 1.0

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
ACTIONS="${ROOT_DIR}/.github/actions"
MONITOR="${ACTIONS}/claude-monitor"

"${ROOT_DIR}/bin/ci-tools.sh" shellcheck
PATH="${HOME}/.local/bin:${PATH}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

echo "--- shellcheck"
mapfile -t scripts < <(grep -rlE '^#!/usr/bin/env bash' "${ACTIONS}")
shellcheck "${scripts[@]}" || fail "shellcheck"

# A stub gh: logs each call and its stdin to $STUB/log, answers from $STUB/<subcommand>_<subcommand> files
mkdir -p "${work}/bin"
cat > "${work}/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
key="${1}_${2:-}"
[[ "$1" == "api" ]] && key=api
{ echo "gh $*"; echo "token ${GH_TOKEN:-none}"; [[ " $* " == *" --body-file - "* ]] && cat; echo "--- end"; } >> "${STUB}/log"
[[ -f "${STUB}/${key}_fails" ]] && exit 1
case "${key}" in
    issue_create) echo "https://github.com/example/repository/issues/42" ;;
    issue_comment | issue_edit | label_create | run_rerun) ;;
    *) if [[ -f "${STUB}/${key}" ]]; then cat "${STUB}/${key}"; fi ;;
esac
STUB
chmod +x "${work}/bin/gh"
for tool in monitor-comment monitor-issue; do
    ln -s "${MONITOR}/${tool}" "${work}/bin/${tool}"
done
export PATH="${work}/bin:${PATH}" STUB="${work}/stub" GITHUB_REPOSITORY=example/repository GITHUB_RUN_ID=7
function reset_stub() {
    rm -rf "${STUB}"
    mkdir -p "${STUB}"
    : > "${STUB}/log"
}
function logged() {
    grep -qF -- "$1" "${STUB}/log"
}

echo "--- find-failed-runs"
# run <id> <run number> <workflow id> <branch> <event> <status> <conclusion> <attempt> <updated> [path] [head repository]
function run() {
    jq -n --argjson id "$1" --argjson number "$2" --argjson workflow "$3" --arg branch "$4" --arg event "$5" \
        --arg status "$6" --arg conclusion "$7" --argjson attempt "$8" --arg updated "$9" \
        --arg path "${10:-.github/workflows/ci.yaml}" --arg head "${11:-example/repository}" \
        '{id: $id, run_number: $number, workflow_id: $workflow, name: "W\($workflow)", path: $path, head_branch: $branch,
          head_sha: "abc", event: $event, status: $status, conclusion: $conclusion, run_attempt: $attempt,
          updated_at: $updated, html_url: "https://example.com/\($id)", display_title: "t", actor: {login: "a"},
          head_repository: {full_name: $head}, pull_requests: []}'
}
{
    run 1 5 10 main push completed failure 1 2026-01-01T01:00:00Z      # superseded by 2
    run 2 6 10 main push completed success 1 2026-01-01T02:00:00Z
    run 3 7 10 feature pull_request completed failure 1 2026-01-01T03:00:00Z
    run 4 1 20 main issues completed failure 2 2026-01-01T04:00:00Z   # attempt 1 handled, not attempt 2
    run 5 2 20 main issues completed failure 1 2026-01-01T00:30:00Z   # handled
    run 6 3 30 main schedule completed failure 1 2026-01-01T05:00:00Z .github/workflows/monitor.yaml
    run 7 8 10 fork-branch pull_request completed failure 1 2026-01-01T06:00:00Z .github/workflows/ci.yaml Someone/repository
    run 8 9 10 other push completed cancelled 1 2026-01-01T07:00:00Z
    run 9 10 10 busy push in_progress "" 1 2026-01-01T08:00:00Z
    run 11 11 10 slow push completed timed_out 1 2026-01-01T00:10:00Z
} | jq -s . > "${work}/runs.json"
printf '4/1\n5/1\n' > "${work}/handled.txt"
export REPO=Example/Repository SELF_PATH=.github/workflows/monitor.yaml
MAX_RUNS=10 "${MONITOR}/find-failed-runs" --filter "${work}/runs.json" "${work}/handled.txt" > "${work}/found.json"
got="$(jq -c '[.[].id]' "${work}/found.json")"
[[ "${got}" == "[11,3,4]" ]] || fail "find-failed-runs: expected runs [11,3,4], oldest first, got ${got}"
got="$(MAX_RUNS=2 "${MONITOR}/find-failed-runs" --filter "${work}/runs.json" "${work}/handled.txt" | jq -c '[.[].id]')"
[[ "${got}" == "[11,3]" ]] || fail "find-failed-runs: MAX_RUNS=2, expected [11,3], got ${got}"
got="$(jq -c '.[] | select(.id == 4) | [.attempt, .workflow, .branch, .event, .conclusion, .url]' "${work}/found.json")"
[[ "${got}" == '[2,"W20","main","issues","failure","https://example.com/4"]' ]] ||
    fail "find-failed-runs: run 4's fields, got ${got}"
unset REPO SELF_PATH

echo "--- rerun-run"
printf 'secret' > "${work}/token"
export CLAUDE_MONITOR_RERUN_TOKEN_FILE="${work}/token" CLAUDE_MONITOR_MAX_ATTEMPTS=3
reset_stub
echo "1 completed" > "${STUB}/run_view"
"${MONITOR}/rerun-run" 123 > /dev/null || fail "rerun-run: refused attempt 1"
logged "gh run rerun 123 --repo example/repository --failed" || fail "rerun-run: didn't rerun the failed jobs"
reset_stub
echo "1 completed" > "${STUB}/run_view"
"${MONITOR}/rerun-run" 123 --all > /dev/null || fail "rerun-run --all: refused"
if ! logged "gh run rerun 123 --repo example/repository" || logged "--failed"; then
    fail "rerun-run --all: didn't rerun every job"
fi
reset_stub
echo "3 completed" > "${STUB}/run_view"
"${MONITOR}/rerun-run" 123 2> /dev/null && fail "rerun-run: reran a run with 3 attempts"
logged "gh run rerun" && fail "rerun-run: called rerun at the attempt limit"
echo "1 in_progress" > "${STUB}/run_view"
"${MONITOR}/rerun-run" 123 2> /dev/null && fail "rerun-run: reran a run in progress"
rc=0; "${MONITOR}/rerun-run" abc 2> /dev/null || rc=$?
[[ "${rc}" -eq 2 ]] || fail "rerun-run: accepted a run id that isn't a number"
rc=0; "${MONITOR}/rerun-run" 123 --everything 2> /dev/null || rc=$?
[[ "${rc}" -eq 2 ]] || fail "rerun-run: accepted an unknown option"

echo "--- monitor-comment"
export CLAUDE_MONITOR_MAX_HANDOFFS=3
reset_stub
printf 'x <!-- claude-monitor -->\ny\n' > "${STUB}/api"
echo "The cause" | monitor-comment 12 - --agent > /dev/null || fail "monitor-comment --agent: refused at 1 hand-off"
logged "<!-- claude-monitor -->" || fail "monitor-comment --agent: no marker"
reset_stub
printf '<!-- claude-monitor -->\n<!-- claude-monitor -->\n<!-- claude-monitor -->\n' > "${STUB}/api"
echo "The cause" | monitor-comment 12 - --agent 2> /dev/null && fail "monitor-comment --agent: handed off past the limit"
logged "gh issue comment" && fail "monitor-comment --agent: commented past the limit"
reset_stub
echo "For a human <!-- claude-monitor -->" | monitor-comment 12 - > /dev/null || fail "monitor-comment: refused"
logged "gh issue comment 12" || fail "monitor-comment: didn't comment"
logged "<!-- claude-monitor -->" && fail "monitor-comment without --agent: kept the marker, it would start the agent"
rc=0; monitor-comment 12x - < /dev/null 2> /dev/null || rc=$?
[[ "${rc}" -eq 2 ]] || fail "monitor-comment: accepted a bad number"

echo "--- monitor-issue"
export CLAUDE_MONITOR_MAX_OPEN_ISSUES=2
reset_stub
echo '[{"number": 5, "title": "CI: other"}]' > "${STUB}/issue_list"
echo "Body" | monitor-issue "CI: fails" - > /dev/null || fail "monitor-issue: refused a new issue"
logged "gh issue create --repo example/repository --title CI: fails --label claude-monitor --body-file -" ||
    fail "monitor-issue: didn't open the issue with only the claude-monitor label"
logged "gh issue edit https://github.com/example/repository/issues/42 --repo example/repository --add-label claude" ||
    fail "monitor-issue: didn't add the agent's label after"
logged "<!-- claude-monitor -->" || fail "monitor-issue: no marker in the issue"
reset_stub
echo '[{"number": 5, "title": "CI: fails"}]' > "${STUB}/issue_list"
echo "Body" | monitor-issue "CI: fails" - > /dev/null || fail "monitor-issue: refused a repeat"
logged "gh issue comment 5" || fail "monitor-issue: a repeat didn't comment on the open issue"
logged "gh issue create" && fail "monitor-issue: a repeat opened another issue"
reset_stub
echo '[{"number": 5, "title": "a"}, {"number": 6, "title": "b"}]' > "${STUB}/issue_list"
echo "Body" | monitor-issue "CI: fails" - 2> /dev/null && fail "monitor-issue: opened past the open issue limit"
logged "gh issue create" && fail "monitor-issue: called create past the limit"

echo "--- raise-issue"
RAISE="${ROOT_DIR}/.github/actions/claude-agent/raise-issue"
mkdir -p "${work}/tokens/other"
printf 'other-token' > "${work}/tokens/other/repository"
export CLAUDE_AGENT_ISSUE_TOKEN_DIR="${work}/tokens" CLAUDE_AGENT_ISSUE_TARGETS=other/repository GH_TOKEN=own-token
reset_stub
got="$(echo "Body" | "${RAISE}" other/repository "Fix it" -)" || fail "raise-issue: refused another repository"
[[ "${got}" == "https://github.com/example/repository/issues/42" ]] || fail "raise-issue: printed ${got}, not the url"
logged "gh issue create --repo other/repository --title Fix it --body-file -" ||
    fail "raise-issue: didn't open the issue, without a label"
logged "--label" && fail "raise-issue: opened the issue with a label, the agent would start twice"
logged "Raised by the Claude agent in example/repository" || fail "raise-issue: no footer saying who raised it"
logged "gh issue edit https://github.com/example/repository/issues/42 --repo other/repository --add-label claude" ||
    fail "raise-issue: didn't add the agent's label"
logged "gh label create claude --repo other/repository" || fail "raise-issue: didn't make sure the label exists"
logged "token own-token" && fail "raise-issue: used the agent's own token on another repository"
logged "token other-token" || fail "raise-issue: didn't use the other repository's token"
reset_stub
echo "Body" | CLAUDE_AGENT_LABEL=agent "${RAISE}" Example/Repository "Follow up" - > /dev/null ||
    fail "raise-issue: refused this repository"
logged "gh issue create --repo Example/Repository --title Follow up --body-file -" ||
    fail "raise-issue: didn't open the issue on this repository"
logged "--add-label agent" || fail "raise-issue: didn't add CLAUDE_AGENT_LABEL"
logged "token other-token" && fail "raise-issue: used another repository's token on this one"
logged "token own-token" || fail "raise-issue: didn't use the agent's own token on this repository"
reset_stub
touch "${STUB}/issue_edit_fails"
got="$(echo "Body" | "${RAISE}" other/repository "Fix it" - 2> "${work}/err")" ||
    fail "raise-issue: failed when only the label couldn't be added, the issue is raised"
[[ "${got}" == "https://github.com/example/repository/issues/42" ]] || fail "raise-issue: no url when labelling failed"
grep -q "couldn't add the claude label" "${work}/err" || fail "raise-issue: didn't warn the label wasn't added"
reset_stub
rc=0; echo "Body" | "${RAISE}" unknown/repository "Fix it" - 2> /dev/null || rc=$?
[[ "${rc}" -eq 1 ]] || fail "raise-issue: didn't refuse a repository it has no token for"
logged "gh issue create" && fail "raise-issue: raised an issue on a repository it has no token for"
rc=0; echo "Body" | "${RAISE}" not-a-repo "Fix it" - 2> /dev/null || rc=$?
[[ "${rc}" -eq 2 ]] || fail "raise-issue: accepted a target that isn't owner/repo"
unset CLAUDE_AGENT_ISSUE_TOKEN_DIR CLAUDE_AGENT_ISSUE_TARGETS GH_TOKEN

echo "--- record-runs"
reset_stub
echo "Handled 3" > "${work}/outcomes.md"
"${MONITOR}/record-runs" "${work}/found.json" "${work}/outcomes.md" success > /dev/null || fail "record-runs: failed"
logged "gh label create claude-monitor-log" || fail "record-runs: didn't create the log label"
logged "gh issue create --repo example/repository --title Claude monitor log" || fail "record-runs: didn't open the log issue"
logged "gh issue comment 42" || fail "record-runs: didn't comment on the new log issue"
logged "<!-- claude-monitor-handled: 4/2 -->" || fail "record-runs: no handled marker for run 4 attempt 2"
logged "Handled 3" || fail "record-runs: the outcomes aren't in the comment"
reset_stub
echo "9" > "${STUB}/issue_list"
"${MONITOR}/record-runs" "${work}/found.json" /nonexistent failure > /dev/null || fail "record-runs: failed with no outcomes"
logged "gh issue comment 9" || fail "record-runs: didn't comment on the open log issue"
logged "gh issue create" && fail "record-runs: opened a log issue when one is open"
logged "The monitor wrote no outcomes" || fail "record-runs: didn't say there were no outcomes"

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "Claude actions checks passed"
