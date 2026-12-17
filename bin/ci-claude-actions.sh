#!/usr/bin/env bash

# Checks the Claude actions' scripts, .github/actions/*/: shellcheck on every bash script, then tests the Claude
# agent's scripts with a stub gh, which logs its calls and answers from files: raise-issue, which labels the issues it
# raises with the agent's label, watch-merge-runs, which watches a merge's workflow runs and raises an issue when
# one fails, agent-status, the run's status comment, new-comments, the comments humans added while the agent worked,
# activity-log, the hook that logs the agent's tool calls, and pr-trust, which turns off claude-code-action's
# untrusted pull request restriction on the agent's own pull requests, and push-branch, which pushes only the agent's
# own branches, and a branch it rebased on the default branch only with a lease, against a local origin. Tests mcp-config, which writes the agent's MCP configuration, and starts the image's mcp-grafana with it to
# check it lists the query tools and no write tools. Runs action.yml's prompt step for new issues, the agent App's with
# the label or without, and checks which get the new-issue prompt. Tests target-access, the "This run" lines for the
# read-only target cluster and AWS account, with stub kubectl and aws. Needs jq, installs shellcheck and mcp-grafana with bin/ci-tools.sh.
# Usage: bin/ci-claude-actions.sh
# Version: 2.6

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
ACTIONS="${ROOT_DIR}/.github/actions"
AGENT="${ACTIONS}/claude-agent"

"${ROOT_DIR}/bin/ci-tools.sh" shellcheck mcp-grafana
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
# <key>.1, <key>.2, ... answer successive calls, the last one answers the rest
# gh api's --jq applies to the answer
filter=.
if [[ "${key}" == api ]]; then
    args=("$@")
    for i in "${!args[@]}"; do [[ "${args[i]}" == --jq ]] && filter="${args[i + 1]}"; done
fi
next="$(find "${STUB}" -maxdepth 1 -name "${key}.*" -printf '%f\n' | sort -t. -k2 -n | head -1)"
if [[ -n "${next}" ]]; then
    if [[ "${filter}" == . ]]; then cat "${STUB}/${next}"; else jq -r "${filter}" "${STUB}/${next}"; fi
    [[ "$(find "${STUB}" -maxdepth 1 -name "${key}.*" | wc -l)" -gt 1 ]] && rm "${STUB}/${next}"
    exit 0
fi
case "${key}" in
    issue_create) echo "https://github.com/example/repository/issues/42" ;;
    issue_comment | issue_edit | label_create | pr_comment) ;;
    *) if [[ -f "${STUB}/${key}" ]]; then jq -r "${filter}" "${STUB}/${key}" 2> /dev/null || cat "${STUB}/${key}"; fi ;;
esac
STUB
chmod +x "${work}/bin/gh"
export PATH="${work}/bin:${PATH}" STUB="${work}/stub" GITHUB_REPOSITORY=example/repository GITHUB_RUN_ID=7
function reset_stub() {
    rm -rf "${STUB}"
    mkdir -p "${STUB}"
    : > "${STUB}/log"
}
function logged() {
    grep -qF -- "$1" "${STUB}/log"
}

echo "--- raise-issue"
RAISE="${AGENT}/raise-issue"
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

echo "--- watch-merge-runs"
WATCH="${AGENT}/watch-merge-runs"
export POLL_SECONDS=0 SETTLE_POLLS=2 WATCH_MINUTES=5 RAISE_ISSUE="${RAISE}" GH_TOKEN=own-token
merged='{"state": "MERGED", "mergeCommit": {"oid": "abc123"}}'
# runs <status>:<conclusion>:<event>..., named R1, R2, ...
function runs() {
    local i=0 spec status conclusion event
    for spec in "$@"; do
        i=$((i + 1))
        IFS=: read -r status conclusion event <<< "${spec}"
        jq -n --argjson id "${i}" --arg status "${status}" --arg conclusion "${conclusion}" --arg event "${event:-push}" \
            '{databaseId: $id, name: "R\($id)", event: $event, status: $status, conclusion: $conclusion,
              url: "https://example.com/runs/\($id)", attempt: 1}'
    done | jq -s .
}
reset_stub
echo "${merged}" > "${STUB}/pr_view"
runs in_progress: completed:success > "${STUB}/run_list.1"
runs completed:success completed:success completed:failure:issues > "${STUB}/run_list.2"
"${WATCH}" 12 > /dev/null || fail "watch-merge-runs: failed when the merge's runs passed"
logged "gh run list --repo example/repository --commit abc123" || fail "watch-merge-runs: didn't list the merge commit's runs"
logged "gh issue create" && fail "watch-merge-runs: raised an issue when the runs passed, or for an issues run"
logged "gh pr comment" && fail "watch-merge-runs: commented when the runs passed"
reset_stub
echo '{"state": "OPEN", "mergeCommit": null}' > "${STUB}/pr_view.1"
echo "${merged}" > "${STUB}/pr_view.2"
runs completed:success completed:failure completed:cancelled > "${STUB}/run_list"
echo '[]' > "${STUB}/issue_list"
rc=0; "${WATCH}" 12 > /dev/null 2> "${work}/err" || rc=$?
[[ "${rc}" -eq 1 ]] || fail "watch-merge-runs: exit ${rc} when a run failed, not 1"
logged "gh issue create --repo example/repository --title R2 failed after merging #12 --body-file -" ||
    fail "watch-merge-runs: didn't raise an issue named for the failed run, after waiting for the merge"
logged "--add-label claude" || fail "watch-merge-runs: the issue doesn't have the agent's label"
logged "https://example.com/runs/2" || fail "watch-merge-runs: the issue doesn't link the failed run"
logged "<!-- claude-merge-watch: abc123 -->" || fail "watch-merge-runs: no marker for the merge commit"
logged "gh pr comment 12" || fail "watch-merge-runs: didn't comment on the pull request"
logged "R3 failed" && fail "watch-merge-runs: counted a cancelled run as failed"
reset_stub
echo "${merged}" > "${STUB}/pr_view"
runs completed:success > "${STUB}/run_list.1"
runs completed:success completed:failure:workflow_run > "${STUB}/run_list.2"
echo '[]' > "${STUB}/issue_list"
"${WATCH}" 12 > /dev/null 2>&1 && fail "watch-merge-runs: passed before a run started by a completed one had finished"
logged "gh issue create --repo example/repository --title R2 failed" ||
    fail "watch-merge-runs: didn't raise an issue for a failed workflow_run run"
reset_stub
echo "${merged}" > "${STUB}/pr_view"
runs completed:timed_out > "${STUB}/run_list"
echo '[{"url": "https://github.com/example/repository/issues/9"}]' > "${STUB}/issue_list"
"${WATCH}" 12 > /dev/null 2>&1 && fail "watch-merge-runs: passed when a run timed out"
logged "gh issue create" && fail "watch-merge-runs: raised a second issue for the same merge commit"
logged "issues/9 is for the Claude agent" || fail "watch-merge-runs: didn't link the open issue on the pull request"
reset_stub
echo "${merged}" > "${STUB}/pr_view"
runs in_progress: > "${STUB}/run_list"
rc=0; WATCH_MINUTES=0 "${WATCH}" 12 > /dev/null 2>&1 || rc=$?
[[ "${rc}" -eq 1 ]] || fail "watch-merge-runs: exit ${rc} when runs were still running at the deadline, not 1"
logged "still running" || fail "watch-merge-runs: didn't say on the pull request the runs were still running"
logged "gh issue create" && fail "watch-merge-runs: raised an issue for runs still running"
reset_stub
echo "${merged}" > "${STUB}/pr_view"
echo '[]' > "${STUB}/run_list"
"${WATCH}" 12 > /dev/null || fail "watch-merge-runs: failed when the merge started no runs"
reset_stub
echo '{"state": "OPEN", "mergeCommit": null}' > "${STUB}/pr_view"
"${WATCH}" 12 > /dev/null 2>&1 && fail "watch-merge-runs: passed for a pull request that isn't merged"
logged "gh run list" && fail "watch-merge-runs: watched runs for a pull request that isn't merged"
rc=0; "${WATCH}" 12x 2> /dev/null || rc=$?
[[ "${rc}" -eq 2 ]] || fail "watch-merge-runs: accepted a bad pull request number"
unset POLL_SECONDS SETTLE_POLLS WATCH_MINUTES RAISE_ISSUE GH_TOKEN

echo "--- agent-status"
STATUS="${AGENT}/agent-status"
export GH_TOKEN=own-token GITHUB_RUN_ID=7 CLAUDE_AGENT_NUMBER=60 CLAUDE_AGENT_BOT='agent[bot]' \
    CLAUDE_AGENT_STATE_DIR="${work}/state" GITHUB_EVENT_NAME=issue_comment GITHUB_EVENT_PATH="${work}/event.json"
jq -n '{action: "created", comment: {user: {login: "human"}, html_url: "https://example.com/c/1",
    created_at: "2026-12-17T10:00:00Z"}, issue: {number: 60}, sender: {login: "human"}}' > "${GITHUB_EVENT_PATH}"
reset_stub
echo '{"id": 99}' > "${STUB}/api"
"${STATUS}" start > /dev/null || fail "agent-status: start failed"
logged "gh api -X POST repos/example/repository/issues/60/comments -F body=@" || fail "agent-status: didn't post a comment"
[[ "$(cat "${CLAUDE_AGENT_STATE_DIR}/status-comment-id")" == 99 ]] || fail "agent-status: didn't record the comment's id"
grep -qF "[a comment by @human](https://example.com/c/1)" "${CLAUDE_AGENT_STATE_DIR}/status-start.md" ||
    fail "agent-status: the status comment doesn't link what started the run"
grep -qF "[View job run](https://github.com/example/repository/actions/runs/7)" \
    "${CLAUDE_AGENT_STATE_DIR}/status-start.md" || fail "agent-status: the status comment doesn't link the run"
reset_stub
echo '{"id": 99}' > "${STUB}/api"
jq -n '[{type: "assistant"}, {type: "result", result: "Opened #61 with the fix"}]' > "${work}/execution.json"
echo "2026-12-17T10:05:00Z" > "${CLAUDE_AGENT_STATE_DIR}/checked-at"
"${STATUS}" finish success "${work}/execution.json" > /dev/null || fail "agent-status: finish failed"
logged "gh api -X PATCH repos/example/repository/issues/comments/99 -F body=@" ||
    fail "agent-status: didn't edit the status comment"
finish="${CLAUDE_AGENT_STATE_DIR}/status-finish.md"
grep -qF "handled-through=2026-12-17T10:05:00Z -->" "${finish}" ||
    fail "agent-status: a successful run didn't record handling comments up to its last new-comments check"
grep -qF "Opened #61 with the fix" "${finish}" || fail "agent-status: the finished comment has no summary"
grep -qF ": success**" "${finish}" || fail "agent-status: the finished comment doesn't give the conclusion"
reset_stub
echo '{"id": 99}' > "${STUB}/api"
"${STATUS}" finish failure > /dev/null || fail "agent-status: finish failed for a failed run"
started="$(cat "${CLAUDE_AGENT_STATE_DIR}/started-at")"
grep -qF "handled-through=${started} -->" "${finish}" ||
    fail "agent-status: a failed run recorded handling comments after it started"
grep -qF "didn't finish normally" "${finish}" || fail "agent-status: a failed run's comment doesn't say so"
function status_comments() {
    jq -n --arg h "$1" --arg by "${2:-agent[bot]}" '[{user: {login: $by}, body: "<!-- claude-agent-status run=6 handled-through=\($h) -->\ndone"},
        {user: {login: "human"}, body: "a comment"}]' > "${STUB}/api"
}
reset_stub
status_comments 2026-12-17T10:05:00Z
"${STATUS}" covered > /dev/null || fail "agent-status: covered said a comment an earlier run handled wasn't"
logged "gh api --paginate repos/example/repository/issues/60/comments?per_page=100" ||
    fail "agent-status: covered didn't list the comments"
reset_stub
status_comments 2026-12-17T09:59:59Z
"${STATUS}" covered > /dev/null && fail "agent-status: covered said a comment after the earlier run's check was handled"
reset_stub
status_comments 2026-12-17T10:05:00Z human
"${STATUS}" covered > /dev/null && fail "agent-status: covered trusted a status marker a human wrote"
reset_stub
echo '[]' > "${STUB}/api"
"${STATUS}" covered > /dev/null && fail "agent-status: covered with no earlier run"
reset_stub
status_comments 2026-12-17T10:05:00Z
jq -n '{action: "submitted", review: {user: {login: "human"}, state: "commented", html_url: "https://example.com/r/1",
    submitted_at: "2026-12-17T10:06:00Z"}, pull_request: {number: 60}, sender: {login: "human"}}' > "${work}/review.json"
GITHUB_EVENT_NAME=pull_request_review GITHUB_EVENT_PATH="${work}/review.json" "${STATUS}" covered > /dev/null &&
    fail "agent-status: covered said a review after the earlier run's check was handled"
rc=0; "${STATUS}" bogus 2> /dev/null || rc=$?
[[ "${rc}" -eq 2 ]] || fail "agent-status: exit ${rc} for an unknown command, not 2"

echo "--- new-comments"
NEW="${AGENT}/new-comments"
rm -rf "${CLAUDE_AGENT_STATE_DIR}"
mkdir -p "${CLAUDE_AGENT_STATE_DIR}"
echo "2026-12-17T10:00:00Z" > "${CLAUDE_AGENT_STATE_DIR}/started-at"
reset_stub
jq -n '[{user: {login: "human", type: "User"}, created_at: "2026-12-17T09:00:00Z", html_url: "u0", body: "old"},
    {user: {login: "human", type: "User"}, created_at: "2026-12-17T10:01:00Z", html_url: "u1", body: "Also fix the docs"},
    {user: {login: "agent[bot]", type: "Bot"}, created_at: "2026-12-17T10:02:00Z", html_url: "u2", body: "status"}]' \
    > "${STUB}/api.1"
echo '{"pull_request": null}' > "${STUB}/api.2"
got="$("${NEW}")" || fail "new-comments: failed on an issue"
[[ "${got}" == *"comment by @human at 2026-12-17T10:01:00Z, u1"*"Also fix the docs"* ]] ||
    fail "new-comments: didn't print the new comment: ${got}"
[[ "${got}" == *old* || "${got}" == *status* ]] && fail "new-comments: printed an old comment or the agent's own"
logged "issues/60/comments?since=2026-12-17T10:00:00Z" || fail "new-comments: didn't ask for comments since the run started"
logged "pulls/60" && fail "new-comments: asked for an issue's reviews"
[[ -s "${CLAUDE_AGENT_STATE_DIR}/checked-at" ]] || fail "new-comments: didn't record when it checked"
reset_stub
echo '[]' > "${STUB}/api.1"
echo '{"pull_request": {}}' > "${STUB}/api.2"
jq -n '[{user: {login: "human", type: "User"}, state: "CHANGES_REQUESTED", submitted_at: "2099-01-01T00:00:00Z",
        html_url: "r1", body: "Rename it"},
    {user: {login: "agent[bot]", type: "Bot"}, state: "COMMENTED", submitted_at: "2099-01-01T00:00:01Z",
        html_url: "r2", body: "<!-- claude-reviewer -->\nA bug"}]' > "${STUB}/api.3"
jq -n '[{user: {login: "human", type: "User"}, created_at: "2099-01-01T00:00:02Z", html_url: "i1", path: "a.sh",
    line: 3, body: "Quote this"}]' > "${STUB}/api.4"
got="$("${NEW}" 61)" || fail "new-comments: failed on a pull request"
[[ "${got}" == *"review, CHANGES_REQUESTED by @human"*"Rename it"* ]] || fail "new-comments: didn't print the review"
[[ "${got}" == *"A bug"* ]] || fail "new-comments: didn't print the Claude reviewer's review"
[[ "${got}" == *"inline comment on a.sh:3 by @human"*"Quote this"* ]] || fail "new-comments: didn't print the inline comment"
logged "issues/60" && fail "new-comments: ignored the number it was given"
reset_stub
echo '[]' > "${STUB}/api.1"
echo '{"pull_request": null}' > "${STUB}/api.2"
got="$("${NEW}")" || fail "new-comments: failed with no new comments"
[[ "${got}" == "No new comments on #60 since "* ]] || fail "new-comments: printed ${got} with no new comments"
rc=0; "${NEW}" x 2> /dev/null || rc=$?
[[ "${rc}" -eq 2 ]] || fail "new-comments: exit ${rc} for a bad number, not 2"
unset GH_TOKEN CLAUDE_AGENT_NUMBER CLAUDE_AGENT_BOT CLAUDE_AGENT_STATE_DIR GITHUB_EVENT_NAME GITHUB_EVENT_PATH

echo "--- pr-trust"
TRUST="${AGENT}/pr-trust"
export GH_TOKEN=own-token CLAUDE_AGENT_BOT='agent[bot]' CLAUDE_AGENT_BRANCH_PREFIX=claude/ GITHUB_EVENT_NAME=issue_comment \
    GITHUB_EVENT_PATH="${work}/trust-event.json"
# trust <author> <head repository> <head branch>: pr-trust's answer for a comment on pull request 5 like that
function trust() {
    jq -n --arg a "$1" --arg r "$2" --arg h "$3" '{user: {login: $a}, head: {repo: (if $r == "" then null else {full_name: $r} end), ref: $h}}' \
        > "${STUB}/api"
    "${TRUST}" 2> /dev/null
}
jq -n '{issue: {number: 5, pull_request: {url: "x"}}}' > "${GITHUB_EVENT_PATH}"
reset_stub
[[ "$(trust 'agent[bot]' example/repository claude/issue-4-fix)" == false ]] ||
    fail "pr-trust: restricted the agent's own pull request, it couldn't test its changes"
logged "gh api repos/example/repository/pulls/5" || fail "pr-trust: didn't look up the pull request the comment is on"
[[ "$(trust 'agent[bot]' Example/Repository claude/x)" == false ]] || fail "pr-trust: compared repositories' case"
[[ "$(trust human example/repository claude/x)" == true ]] || fail "pr-trust: trusted a pull request a human opened"
[[ "$(trust 'dependabot[bot]' example/repository claude/x)" == true ]] || fail "pr-trust: trusted another bot"
[[ "$(trust 'agent[bot]' fork/repository claude/x)" == true ]] || fail "pr-trust: trusted a branch in a fork"
[[ "$(trust 'agent[bot]' "" claude/x)" == true ]] || fail "pr-trust: trusted a branch in a deleted repository"
[[ "$(trust 'agent[bot]' example/repository feature/x)" == true ]] ||
    fail "pr-trust: trusted a branch without the branch prefix"
reset_stub
touch "${STUB}/api_fails"
[[ "$("${TRUST}" 2> /dev/null)" == true ]] || fail "pr-trust: trusted a pull request it couldn't look up"
reset_stub
jq -n '{pull_request: {number: 6}}' > "${GITHUB_EVENT_PATH}"
GITHUB_EVENT_NAME=pull_request_review trust 'agent[bot]' example/repository claude/x > /dev/null
logged "gh api repos/example/repository/pulls/6" || fail "pr-trust: didn't look up a review's pull request"
reset_stub
jq -n '{issue: {number: 7}}' > "${GITHUB_EVENT_PATH}"
[[ "$("${TRUST}" 2> /dev/null)" == true ]] || fail "pr-trust: didn't print true for an issue"
logged "gh api" && fail "pr-trust: looked up a pull request for an issue"
jq -n '{issue: {number: 5, pull_request: {}}}' > "${GITHUB_EVENT_PATH}"
[[ "$(CLAUDE_AGENT_BOT='' "${TRUST}" 2> /dev/null)" == true ]] || fail "pr-trust: trusted without CLAUDE_AGENT_BOT"
rc=0; "${TRUST}" x > /dev/null 2>&1 || rc=$?
[[ "${rc}" -eq 2 ]] || fail "pr-trust: exit ${rc} with an argument, not 2"
unset GH_TOKEN CLAUDE_AGENT_BOT CLAUDE_AGENT_BRANCH_PREFIX GITHUB_EVENT_NAME GITHUB_EVENT_PATH

echo "--- activity-log"
HOOK="${AGENT}/activity-log"
export CLAUDE_AGENT_ACTIVITY_LOG="${work}/activity/activity.log" CLAUDE_AGENT_ACTIVITY_OUT="${work}/activity-out"
transcript="${work}/transcript.jsonl"
printf '%s\n' '{"type":"user","message":{"content":"secret tool output"}}' \
    '{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"hmm"},{"type":"text","text":"Checking\n::error::the workflows"}]}}' \
    > "${transcript}"
function hook() {
    jq -n --arg t "${transcript}" --arg tool "$1" --argjson in "$2" '{transcript_path: $t, tool_name: $tool, tool_input: $in}' |
        GITHUB_WORKSPACE=/ws "${HOOK}"
}
got="$(hook Bash '{"command": "cat secret", "description": "Show the workflow"}')" || fail "activity-log: failed"
[[ -z "${got}" ]] || fail "activity-log: printed to its standard output, Claude Code reads that"
hook Read '{"file_path": "/ws/README.md"}'
printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"text","text":"Next"}]}}' >> "${transcript}"
hook mcp__grafana__query_prometheus '{"expr": "up"}'
echo 'not json' | "${HOOK}" || fail "activity-log: failed on bad input, it must never fail"
out="$(sed 's/^\[agent [0-9:]*\] //' "${CLAUDE_AGENT_ACTIVITY_OUT}")"
expected="says: Checking ::error::the workflows
Bash: Show the workflow
Read: README.md
says: Next
mcp grafana__query_prometheus"
[[ "${out}" == "${expected}" ]] || fail "activity-log: logged
${out}
not
${expected}"
grep -q "hmm\|secret\|cat " "${CLAUDE_AGENT_ACTIVITY_OUT}" && fail "activity-log: logged thinking, a tool's output or a described command"
grep -q '^::' "${CLAUDE_AGENT_ACTIVITY_OUT}" && fail "activity-log: a line can start a workflow command"
cmp -s "${CLAUDE_AGENT_ACTIVITY_OUT}" "${CLAUDE_AGENT_ACTIVITY_LOG}" || fail "activity-log: the log file doesn't match"
[[ -e "${CLAUDE_AGENT_ACTIVITY_LOG}.live" ]] || fail "activity-log: didn't record it logged live"
rm -rf "${work}/activity"
CLAUDE_AGENT_ACTIVITY_OUT=/nonexistent/out hook Glob '{"pattern": "*.sh"}' || fail "activity-log: failed with no output"
grep -q "Glob: \*.sh" "${CLAUDE_AGENT_ACTIVITY_LOG}" || fail "activity-log: didn't write the log file without an output"
[[ -e "${CLAUDE_AGENT_ACTIVITY_LOG}.live" ]] && fail "activity-log: recorded logging live when it couldn't"
unset CLAUDE_AGENT_ACTIVITY_LOG CLAUDE_AGENT_ACTIVITY_OUT

echo "--- push-branch"
PUSH="${AGENT}/push-branch"
export CLAUDE_AGENT_BRANCH_PREFIX=claude/ CLAUDE_AGENT_DEFAULT_BRANCH=main
export GIT_AUTHOR_NAME=ci GIT_AUTHOR_EMAIL=ci@example.com GIT_COMMITTER_NAME=ci GIT_COMMITTER_EMAIL=ci@example.com
# origin, a bare repository with main, and the agent's clone of it
git init -q --bare -b main "${work}/origin.git"
git clone -q "${work}/origin.git" "${work}/clone" 2> /dev/null
function in_clone() { (cd "${work}/clone" && "$@"); }
function commit() { in_clone sh -c "echo '$1' > '$1' && git add '$1' && git commit -qm '$1'"; }
function remote_head() { git --git-dir="${work}/origin.git" rev-parse "refs/heads/$1"; }
commit base
in_clone git push -q origin main 2> /dev/null
in_clone git checkout -qb main-2 && in_clone "${PUSH}" > /dev/null 2>&1 &&
    fail "push-branch: pushed a branch without the branch prefix"
in_clone git checkout -q main && in_clone "${PUSH}" > /dev/null 2>&1 && fail "push-branch: pushed the default branch"
rc=0; in_clone "${PUSH}" --force > /dev/null 2>&1 || rc=$?
[[ "${rc}" -eq 2 ]] || fail "push-branch: accepted an unknown option, exit ${rc}"
in_clone git checkout -qb claude/one
commit one
in_clone "${PUSH}" > /dev/null 2>&1 || fail "push-branch: didn't push a new branch"
[[ "$(remote_head claude/one)" == "$(in_clone git rev-parse HEAD)" ]] || fail "push-branch: origin doesn't have the branch"
# main moves on, the agent rebases its branch on it
in_clone git checkout -q main
commit two
in_clone git push -q origin main 2> /dev/null
in_clone git checkout -q claude/one
in_clone git rebase -q main
in_clone "${PUSH}" > /dev/null 2>&1 && fail "push-branch: force pushed without --rebased"
in_clone "${PUSH}" --rebased > /dev/null 2>&1 || fail "push-branch: didn't push a rebased branch"
[[ "$(remote_head claude/one)" == "$(in_clone git rev-parse HEAD)" ]] || fail "push-branch: origin doesn't have the rebased branch"
# --rebased refuses a branch that doesn't contain origin's main
in_clone git checkout -q main
commit three
in_clone git push -q origin main 2> /dev/null
in_clone git checkout -q claude/one
commit four
in_clone "${PUSH}" --rebased > /dev/null 2>&1 && fail "push-branch: pushed --rebased a branch not rebased on origin/main"
# --rebased never drops a commit someone else pushed since the agent last fetched
in_clone git rebase -q main
git clone -q -b claude/one "${work}/origin.git" "${work}/other" 2> /dev/null
(cd "${work}/other" && echo other > other && git add other && git commit -qm other && git push -q origin claude/one 2> /dev/null)
other="$(remote_head claude/one)"
in_clone "${PUSH}" --rebased > /dev/null 2>&1 && fail "push-branch: --rebased overwrote a commit pushed since the last fetch"
[[ "$(remote_head claude/one)" == "${other}" ]] || fail "push-branch: lost the commit pushed since the last fetch"
# a rebased branch not on origin yet
in_clone git checkout -qb claude/two
in_clone "${PUSH}" --rebased > /dev/null 2>&1 || fail "push-branch: --rebased didn't push a new branch"
in_clone git checkout -q --detach && in_clone "${PUSH}" > /dev/null 2>&1 && fail "push-branch: pushed a detached HEAD"
unset CLAUDE_AGENT_BRANCH_PREFIX CLAUDE_AGENT_DEFAULT_BRANCH GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME \
    GIT_COMMITTER_EMAIL

echo "--- action.yml: the steps a covered run skips"
# After the covered check, every step runs only when the run isn't covered, so a covered run starts nothing, posts
# nothing and doesn't edit another run's status comment
if ! command -v yq > /dev/null; then
    fail "action.yml: yq isn't installed, can't check the steps"
else
    yq -o=json . "${AGENT}/action.yml" > "${work}/action.json" || fail "action.yml: isn't YAML"
    mapfile -t unguarded < <(jq -r '.runs.steps as $s | ($s | map(.id == "covered") | index(true)) as $c |
        $s[$c + 1:][] | select((.if // "") | test("steps\\.covered\\.outputs\\.skip != .true.|steps\\.status\\.outcome == .success.|steps\\.claude\\.outputs\\.execution_file") | not) | .name' \
        "${work}/action.json")
    jq -e '.runs.steps | map(.id) | index("covered") != null' "${work}/action.json" > /dev/null ||
        fail "action.yml: no covered step"
    [[ "${#unguarded[@]}" -eq 0 ]] || fail "action.yml: steps run on a covered run: ${unguarded[*]}"
    [[ "$(jq -r '.runs.steps[] | select(.id == "claude") | .with.settings' "${work}/action.json")" == \
        *"steps.args.outputs.settings"* ]] ||
        fail "action.yml: Run Claude doesn't get the activity-log hook's settings"
    [[ "$(jq -r '.runs.steps[] | select(.id == "claude") | .with.restrict_untrusted_prs' "${work}/action.json")" == \
        *"steps.trust.outputs.restrict-untrusted-prs || 'true'"* ]] ||
        fail "action.yml: Run Claude doesn't get restrict_untrusted_prs from pr-trust, defaulting to true"
fi

echo "--- action.yml: the prompt for a new issue"
# The prompt step runs with each case's event and labels: an issue the agent's App opens gets the new-issue prompt,
# with the label or without, as authorise refuses the App's labeled event, so the label trigger never runs for it. A
# human's issue opened with the label gets none, the labeled event's run handles it, and so does one that mentions
# the trigger phrase, the action's tag mode handles it
if command -v yq > /dev/null; then
    yq '.runs.steps[] | select(.id == "args") | .run' "${AGENT}/action.yml" > "${work}/args.sh"
    echo '{"action": "opened"}' > "${work}/opened.json"
    echo '{"action": "labeled"}' > "${work}/labeled.json"
    function prompt_for() { # <event> <sender> <labels> <body> <auto-respond>
        : > "${work}/args.out"
        env -i PATH="${PATH}" HOME="${work}" GITHUB_EVENT_NAME=issues GITHUB_EVENT_PATH="${work}/${1}.json" \
            GITHUB_OUTPUT="${work}/args.out" GITHUB_REPOSITORY=example/repository AUTO_RESPOND="${5}" \
            TRIGGER=@claude LABEL=claude BRANCH_PREFIX=claude/ MAX_TURNS=10 ISSUE_NUMBER=7 ISSUE_TITLE="Alert" \
            ISSUE_BODY="${4}" ISSUE_LABELS="${3}" SENDER="${2}" AGENT_BOT="agent[bot]" \
            bash "${work}/args.sh" > /dev/null || return 1
        sed -n '/^prompt<<CLAUDE_AGENT_EOF$/,/^CLAUDE_AGENT_EOF$/p' "${work}/args.out" | sed '1d;$d'
    }
    while IFS='|' read -r event sender labels body auto want; do
        got="$(prompt_for "${event}" "${sender}" "${labels}" "${body}" "${auto}")" ||
            { fail "action.yml: the prompt step failed for ${event} by ${sender} with labels ${labels}"; continue; }
        if [[ "${want}" == prompt && "${got}" != "A new issue, #7, has been opened"* ]]; then
            fail "action.yml: no new-issue prompt for ${event} by ${sender} with labels '${labels}', auto-respond ${auto}"
        elif [[ "${want}" == none && -n "${got}" ]]; then
            fail "action.yml: a prompt for ${event} by ${sender} with labels '${labels}', auto-respond ${auto}: ${got}"
        fi
    done <<'CASES'
opened|agent[bot]|alert,claude|An alert is firing|false|prompt
opened|agent[bot]|claude|Raised by the agent|false|prompt
opened|agent[bot]|alert|An alert is firing|false|prompt
opened|agent[bot]||Raised by the agent|false|prompt
opened|agent[bot]|claude|Ask @claude|false|none
opened|someone|claude|A request|true|none
opened|someone||A request|true|prompt
opened|someone||A request|false|none
labeled|agent[bot]|claude|An alert is firing|false|none
CASES
fi

echo "--- mcp-config"
MCP="${AGENT}/mcp-config"
cfg="${work}/mcp/mcp.json"
unset CLAUDE_AGENT_GRAFANA_URL GRAFANA_SERVICE_ACCOUNT_TOKEN CLAUDE_AGENT_GRAFANA_CA_FILE MCP_GRAFANA
mkdir -p "${work}/mcp"
echo '{}' > "${cfg}"
got="$("${MCP}" "${cfg}" 2> "${work}/err")" || fail "mcp-config: failed without CLAUDE_AGENT_GRAFANA_URL"
[[ -z "${got}" ]] || fail "mcp-config: printed ${got} without CLAUDE_AGENT_GRAFANA_URL, the agent would get a server"
[[ -e "${cfg}" ]] && fail "mcp-config: left an old configuration without CLAUDE_AGENT_GRAFANA_URL"
[[ -s "${work}/err" ]] && fail "mcp-config: warned without CLAUDE_AGENT_GRAFANA_URL, it is optional"
export CLAUDE_AGENT_GRAFANA_URL=https://grafana.example.com/ GRAFANA_SERVICE_ACCOUNT_TOKEN=glsa_not-a-real-token
printf 'ca' > "${work}/ca.crt"
got="$(CLAUDE_AGENT_GRAFANA_CA_FILE="${work}/ca.crt" "${MCP}" "${cfg}" 2> "${work}/err")" ||
    fail "mcp-config: failed with a URL and token"
[[ "${got}" == "${cfg}" ]] || fail "mcp-config: printed ${got}, not the configuration's path"
[[ -s "${work}/err" ]] && fail "mcp-config: warned with a URL, token and CA: $(cat "${work}/err")"
jq -e --arg bin "$(command -v mcp-grafana)" --arg ca "${work}/ca.crt" '
    (.mcpServers | keys) == ["grafana"] and
    .mcpServers.grafana.type == "stdio" and
    .mcpServers.grafana.command == $bin and
    .mcpServers.grafana.args == ["--disable-write", "--disable-api", "--tls-ca-file", $ca] and
    .mcpServers.grafana.env == {GRAFANA_URL: "https://grafana.example.com"}' "${cfg}" > /dev/null ||
    fail "mcp-config: unexpected configuration: $(cat "${cfg}")"
grep -qF "not-a-real-token" "${cfg}" && fail "mcp-config: wrote the token to the configuration"
got="$(GRAFANA_SERVICE_ACCOUNT_TOKEN='' "${MCP}" "${cfg}" 2> "${work}/err")" || fail "mcp-config: failed without a token"
[[ "${got}" == "${cfg}" ]] || fail "mcp-config: no configuration without a token, Grafana may allow anonymous viewers"
grep -q "GRAFANA_SERVICE_ACCOUNT_TOKEN isn't set" "${work}/err" || fail "mcp-config: didn't warn the token isn't set"
CLAUDE_AGENT_GRAFANA_CA_FILE="${work}/missing.crt" "${MCP}" "${cfg}" > /dev/null 2> "${work}/err" ||
    fail "mcp-config: failed with a missing CA file"
grep -q "isn't readable" "${work}/err" || fail "mcp-config: didn't warn the CA file isn't readable"
jq -e '.mcpServers.grafana.args == ["--disable-write", "--disable-api"]' "${cfg}" > /dev/null ||
    fail "mcp-config: passed a missing CA file to mcp-grafana"
for bad in grafana.example.com "ftp://grafana.example.com" "https://grafana example.com"; do
    got="$(CLAUDE_AGENT_GRAFANA_URL="${bad}" "${MCP}" "${cfg}" 2> "${work}/err")" || fail "mcp-config: failed with ${bad}"
    [[ -z "${got}" && ! -e "${cfg}" ]] || fail "mcp-config: configured Grafana at ${bad}, not an http(s) URL"
    grep -q "isn't an http(s) URL" "${work}/err" || fail "mcp-config: didn't warn ${bad} isn't an http(s) URL"
done
got="$(MCP_GRAFANA=no-such-mcp-grafana "${MCP}" "${cfg}" 2> "${work}/err")" || fail "mcp-config: failed without mcp-grafana"
[[ -z "${got}" && ! -e "${cfg}" ]] || fail "mcp-config: configured a server that isn't installed"
grep -q "isn't installed" "${work}/err" || fail "mcp-config: didn't warn mcp-grafana isn't installed"
rc=0; "${MCP}" 2> /dev/null || rc=$?
[[ "${rc}" -eq 2 ]] || fail "mcp-config: exit ${rc} without an output file, not 2"

echo "--- mcp-grafana's tools, started as the configuration says"
"${MCP}" "${cfg}" > /dev/null
# Lists the tools of the server in $cfg, with the args given, or the configuration's. It needs no Grafana to list them
function mcp_tools() {
    local command
    command="$(jq -r .mcpServers.grafana.command "${cfg}")"
    local -a args
    if [[ $# -gt 0 ]]; then args=("$@"); else mapfile -t args < <(jq -r '.mcpServers.grafana.args[]' "${cfg}"); fi
    {
        printf '%s\n' \
            '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"ci","version":"1"}}}' \
            '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
            '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
        sleep 5
    } | GRAFANA_URL="$(jq -r .mcpServers.grafana.env.GRAFANA_URL "${cfg}")" timeout 30 "${command}" "${args[@]}" 2> /dev/null |
        jq -r 'select(.id == 2) | .result.tools[].name' | sort
}
writes='^(create|update|delete|add|install|save)_|_write$|^grafana_api_request$'
mcp_tools --disable-api=false > "${work}/all-tools"
grep -Eq "${writes}" "${work}/all-tools" ||
    fail "mcp-grafana: no write tools without --disable-write, the check below can't tell, update its pattern"
mcp_tools > "${work}/tools"
for tool in list_datasources query_prometheus list_prometheus_metric_names query_loki_logs list_loki_label_values \
    alerting_rules_read search_dashboards; do
    grep -qx "${tool}" "${work}/tools" || fail "mcp-grafana: the agent's server doesn't list ${tool}"
done
if grep -E "${writes}" "${work}/tools"; then
    fail "mcp-grafana: the agent's server lists the write tools above"
fi
echo "ok $(wc -l < "${work}/tools") read-only tools, of $(wc -l < "${work}/all-tools")"
unset CLAUDE_AGENT_GRAFANA_URL GRAFANA_SERVICE_ACCOUNT_TOKEN

echo "--- target-access"
# The read-only target cluster and AWS account's "This run" lines, issue #81, with stub kubectl and aws: the stub aws
# answers sts get-caller-identity as the role, or fails when STUB_AWS_FAIL is set
TA="${AGENT}/target-access"
mkdir -p "${work}/ta-bin" "${work}/ta"
cat > "${work}/ta-bin/kubectl" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == "--kubeconfig "*" config current-context" ]] && echo voters
STUB
cat > "${work}/ta-bin/aws" <<'STUB'
#!/usr/bin/env bash
case "$*" in
    "sts get-caller-identity"*) [[ -z "${STUB_AWS_FAIL:-}" ]] && printf '123456789012\tarn:aws:sts::123456789012:assumed-role/voters-claude-agent-read/claude-agent\n' ;;
    "configure get region") echo eu-west-1 ;;
    *) exit 1 ;;
esac
STUB
chmod +x "${work}/ta-bin/kubectl" "${work}/ta-bin/aws"
printf 'kind: Config\n' > "${work}/ta/kubeconfig"
printf '[default]\n' > "${work}/ta/credentials"
# ta <VAR=value>...: target-access's output, with only the given variables and the stubs or none
function ta() {
    env -i HOME="${work}" PATH="${TA_PATH:-${work}/ta-bin:/usr/bin:/bin}" "$@" bash "${TA}"
}
got="$(ta)"
[[ "${got}" == "- Target cluster: none, TARGET_KUBECONFIG isn't set for this runner scale set"$'\n'"- AWS: none, this runner scale set has no AWS credentials" ]] ||
    fail "target-access: without the target's environment: ${got}"
got="$(ta TARGET_KUBECONFIG="${work}/ta/kubeconfig" AWS_SHARED_CREDENTIALS_FILE="${work}/ta/credentials")"
# shellcheck disable=SC2016 # the literal text target-access prints
[[ "${got}" == *'- Target cluster: voters, read only, with `kubectl --kubeconfig "$TARGET_KUBECONFIG"`'* ]] ||
    fail "target-access: the target cluster line: ${got}"
[[ "${got}" == *"- AWS: account 123456789012, region eu-west-1, read only, as arn:aws:sts::123456789012:assumed-role/voters-claude-agent-read/claude-agent, from the read-only role's credentials"* ]] ||
    fail "target-access: the AWS line with credentials: ${got}"
got="$(ta AWS_CONTAINER_CREDENTIALS_FULL_URI=http://169.254.170.23/v1/credentials AWS_REGION=eu-west-2)"
[[ "${got}" == *"- AWS: account 123456789012, region eu-west-2, read only, as "*"through EKS Pod Identity"* ]] ||
    fail "target-access: the AWS line with Pod Identity: ${got}"
got="$(ta TARGET_KUBECONFIG="${work}/ta/missing" AWS_SHARED_CREDENTIALS_FILE="${work}/ta/credentials" STUB_AWS_FAIL=1)"
[[ "${got}" == *"- Target cluster: none, TARGET_KUBECONFIG is set but ${work}/ta/missing is missing or empty"* ]] ||
    fail "target-access: a missing kubeconfig: ${got}"
[[ "${got}" == *"- AWS: none, the read-only role's credentials in \$AWS_SHARED_CREDENTIALS_FILE didn't work"* ]] ||
    fail "target-access: expired credentials: ${got}"
got="$(TA_PATH="${work}/no-bin:/usr/bin:/bin" ta AWS_SHARED_CREDENTIALS_FILE="${work}/ta/credentials")"
# Only when the system directories have no aws, the image installs it in /usr/local/bin
if [[ ! -x /usr/bin/aws && ! -x /bin/aws ]]; then
    [[ "${got}" == *"- AWS: none, the runner image has no AWS CLI"* ]] || fail "target-access: without the AWS CLI: ${got}"
fi
rc=0; bash "${TA}" extra > /dev/null 2>&1 || rc=$?
[[ "${rc}" -eq 2 ]] || fail "target-access: exit ${rc} with an argument, not 2"
# shellcheck disable=SC2016 # the line in action.yml
grep -q 'echo "${target_access}"' "${AGENT}/action.yml" || fail "action.yml: This run doesn't have target-access's lines"

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "Claude actions checks passed"
