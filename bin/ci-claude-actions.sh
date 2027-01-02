#!/usr/bin/env bash

# Checks the Claude actions' scripts, .github/actions/*/: shellcheck on every bash script and on every bash step inline
# in their action.yml files, at warning severity, e.g. a variable a step reads that nothing sets, then tests the Claude
# agent's scripts with a stub gh, which logs its calls and answers from files: raise-issue, which labels the issues it
# raises with the agent's label and records the issue they were raised from, report-origin, which reports an issue's
# outcome there, wait-pr-checks, which waits for the approved commit's workflow runs before the merge job merges, and
# reruns transient failures, wait-agent-runs, which waits for the agent's runs on the pull request and its issues before
# the merge job merges, wait-checks, which the agent waits for its checks with and stops when a human comments, watch-merge-runs, which watches a merge's workflow runs and raises an issue when
# one fails, agent-status, the run's status comment, new-comments, the comments humans added while the agent worked,
# activity-log, the hook that logs the agent's tool calls, and pr-trust, which turns off claude-code-action's
# untrusted pull request restriction on the agent's own pull requests, and push-branch, which pushes only the agent's
# own branches, and a branch it rebased on the default branch only with a lease, against a local origin, then requests
# the pull request's human reviewers' reviews again, issue #202. Tests mcp-config, which writes the agent's MCP configuration, and starts the image's mcp-grafana with it to
# check it lists the query tools and no write tools, and that action.yml passes it to Claude Code inline, issue #216.
# Tests mcp-config's orchestrator server, issue #259: only when the server answers /mcp, the token never in the file,
# its headersHelper, orchestrator-mcp-headers. Tests mcp-config's New Relic server, issue #226: only with CLAUDE_AGENT_NEWRELIC_MCP=true, the key never in the file, its headersHelper, newrelic-mcp-headers,
# and only the read tools' tags, observability-line, "This run"'s Observability line, and nr-query, which runs NRQL,
# against a stub NerdGraph, never printing the key or putting it on curl's command line. Runs action.yml's prompt step for new issues, the agent App's with
# the label or without, and checks which get the new-issue prompt, that the agents' issues are implemented without
# asking, and that the agents' reports get the report prompt. Runs claude-agent.yaml's authorise step, which lets the
# agents' App's reports start the agent but not its other comments. Tests target-access, the "This run" lines for the
# read-only target cluster and AWS account, with stub kubectl and aws. Tests select-model, which picks the agent's model
# from a /model line or model: label, model-trailer, which records it on the agent's commits, and the reviewer's
# reviewer-model, which picks a model that wrote none of them, and agent-session, which sends the agent's session to
# the cluster's session store and fetches it for the next run, issue #116, against a stub store, Python's http.server.
# Checks agent-policy.md keeps its self healing rules, issue #143: the agent recovers alerts with cluster-action and
# pull requests, doesn't hand a rate limited action to a human, and raises an issue to automate any step it hands over.
# Needs jq, curl, python3 and yq, installs shellcheck and mcp-grafana with bin/ci-tools.sh.
# Checks claude-agent.yaml's alert queue jobs, issue #173: authorise lets the agents' App's alert-start label through,
# not its other labels, the dequeued issue gets the new-issue prompt, and the agent job waits for alert-slot.
# Tests the Claude reviewer, issue #235: review-request, which decides whether a pull request event or a /claude-review
# comment gets a review and with which model, reviewer-model's requested model, submit-review's record that it posted,
# action.yml's review file permission, and claude-reviewer.yaml's cancel on approval, and that the merge job's
# wait-pr-checks, new-comments and the agent's authorise leave the reviewer's runs and requests alone. Checks
# agent-policy.md lets the agent close and reopen issues and pull requests, but never merge or approve, and that its
# alert triage starts from the orchestrator's alert context bundle, issue #251.
# Usage: bin/ci-claude-actions.sh
# Version: 2.19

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

# The bash steps inline in the actions' action.yml files, which actionlint doesn't check, as it only reads workflows.
# Each step's run is written to its own script, with ${{ ... }} expressions replaced by a placeholder, and shellchecked
# at warning severity, so e.g. a variable the step reads but nothing sets, SC2154, fails here rather than in a run: a
# step read ${event_name}, which nothing set, so runs the orchestration server dispatched lost their issue number
echo "--- shellcheck the actions' bash steps"
# action_steps <actions dir> <output dir>: writes each bash step of <actions dir>/*/action.yml to
# <output dir>/<action>--<index>-<id>.sh and shellchecks them, 1 when shellcheck warns, 2 when it found no steps
function action_steps() {
    local actions="$1" out="$2" action name count i run step
    local -a found
    mkdir -p "${out}"
    for action in "${actions}"/*/action.yml; do
        [[ -f "${action}" ]] || continue
        name="$(basename "$(dirname "${action}")")"
        count="$(yq '.runs.steps | length' "${action}")"
        for ((i = 0; i < count; i++)); do
            [[ "$(yq ".runs.steps[${i}].shell // \"\"" "${action}")" == "bash" ]] || continue
            run="$(yq ".runs.steps[${i}].run // \"\"" "${action}")"
            [[ -n "${run}" ]] || continue
            step="$(yq ".runs.steps[${i}].id // .runs.steps[${i}].name // \"step-${i}\"" "${action}" |
                tr -c 'A-Za-z0-9\n' '-')"
            { echo '#!/usr/bin/env bash'; sed -E 's/\$\{\{[^}]*\}\}/EXPR/g' <<< "${run}"; } \
                > "${out}/${name}--${i}-${step}.sh"
        done
    done
    mapfile -t found < <(find "${out}" -name '*.sh' | sort)
    [[ "${#found[@]}" -gt 0 ]] || return 2
    shellcheck -S warning "${found[@]}"
}
if ! command -v yq > /dev/null; then
    fail "action steps: yq isn't installed, can't check them"
else
    status=0
    action_steps "${ACTIONS}" "${work}/steps" || status=$?
    case "${status}" in
        0) ;;
        2) fail "action steps: found no bash steps in ${ACTIONS}/*/action.yml" ;;
        *) fail "shellcheck of the actions' bash steps, named <action>--<index>-<id>" ;;
    esac
    # The check itself: a step reading a variable nothing sets, as the event step's ${event_name} did, fails it, with
    # its ${{ }} expressions replaced, and the same step setting it first passes
    mkdir -p "${work}/bad-actions/sample" "${work}/good-actions/sample"
    cat > "${work}/bad-actions/sample/action.yml" <<'ACTION'
runs:
  using: composite
  steps:
    - id: event
      shell: bash
      env:
        GH_TOKEN: ${{ github.token }}
      run: |
        if [[ "${event_name}" == "workflow_dispatch" ]]; then
          echo "dispatched ${{ github.run_id }}"
        fi
ACTION
    # shellcheck disable=SC2016 # the ${GITHUB_EVENT_NAME} is the fixture's text, not this script's
    sed 's/^        if \[\[/        event_name="${GITHUB_EVENT_NAME}"\n&/' "${work}/bad-actions/sample/action.yml" \
        > "${work}/good-actions/sample/action.yml"
    if action_steps "${work}/bad-actions" "${work}/bad-steps" > "${work}/bad-steps.out" 2>&1; then
        fail "action steps: a step reading an unset \${event_name} passed"
    elif ! grep -q 'SC2154' "${work}/bad-steps.out"; then
        fail "action steps: a step reading an unset \${event_name} didn't fail with SC2154: $(head -5 "${work}/bad-steps.out")"
    fi
    action_steps "${work}/good-actions" "${work}/good-steps" > "${work}/good-steps.out" 2>&1 ||
        fail "action steps: a step setting event_name first failed: $(head -5 "${work}/good-steps.out")"
    status=0
    action_steps "${work}/no-actions" "${work}/no-steps" > /dev/null 2>&1 || status=$?
    [[ "${status}" -eq 2 ]] || fail "action steps: no action.yml files didn't report that it found no steps, ${status}"
fi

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
# --jq applies to the answer
filter=.
args=("$@")
for i in "${!args[@]}"; do [[ "${args[i]}" == --jq ]] && filter="${args[i + 1]}"; done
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
reset_stub
echo "Body" | env -u CLAUDE_AGENT_NUMBER "${RAISE}" other/repository "Fix it" - > /dev/null
logged "claude-origin" && fail "raise-issue: recorded an originating issue without CLAUDE_AGENT_NUMBER"
reset_stub
echo "Body" | CLAUDE_AGENT_NUMBER=5 "${RAISE}" other/repository "Fix it" - > /dev/null
logged "<!-- claude-origin: example/repository#5 -->" || fail "raise-issue: didn't record the issue it was raised from"
logged "Raised for example/repository#5" || fail "raise-issue: didn't say which issue it was raised for"

echo "--- report-origin"
REPORT="${AGENT}/report-origin"
# issue <body>: the issue report-origin reads
function issue() {
    jq -n --arg b "$1" '{body: $b}' > "${STUB}/issue_view"
}
reset_stub
issue $'Fix it\n\n---\nRaised by the Claude agent in other/repository\n<!-- claude-origin: other/repository#3 -->'
echo "Merged, set FOO" | "${REPORT}" 8 - > /dev/null || fail "report-origin: failed for an issue raised from another"
logged "gh issue view 8 --repo example/repository --json body" || fail "report-origin: didn't read the issue"
logged "gh issue comment 3 --repo other/repository --body-file -" ||
    fail "report-origin: didn't comment on the originating issue"
logged "<!-- claude-agent-report: example/repository#8 -->" || fail "report-origin: no report marker"
[[ "$(sed -n '/^gh issue comment/,/^--- end/p' "${STUB}/log" | sed -n 3p)" == "<!-- claude-agent-report: example/repository#8 -->" ]] ||
    fail "report-origin: the report doesn't start with its marker, the originating agent wouldn't start"
logged "Merged, set FOO" || fail "report-origin: the report doesn't have the body"
logged "token other-token" || fail "report-origin: didn't use the originating repository's token"
reset_stub
issue $'Raised from other/repository#4 by that repository\'s agent.'
echo "Done" | "${REPORT}" 8 - > /dev/null || fail "report-origin: failed for an older issue that says Raised from"
logged "gh issue comment 4 --repo other/repository" || fail "report-origin: didn't read an older issue's Raised from"
reset_stub
issue $'Follow up\n<!-- claude-origin: example/repository#2 -->'
echo "Done" | "${REPORT}" 8 - > /dev/null || fail "report-origin: failed for an issue raised from this repository"
logged "gh issue comment 2 --repo example/repository" || fail "report-origin: didn't report on this repository"
logged "token own-token" || fail "report-origin: didn't use the agent's own token on this repository"
reset_stub
issue "A human's issue"
rc=0; echo "Done" | "${REPORT}" 8 - 2> /dev/null || rc=$?
[[ "${rc}" -eq 3 ]] || fail "report-origin: exit ${rc} for an issue not raised from another, not 3"
logged "gh issue comment" && fail "report-origin: reported for an issue not raised from another"
reset_stub
issue $'<!-- claude-origin: unknown/repository#1 -->'
rc=0; echo "Done" | "${REPORT}" 8 - 2> /dev/null || rc=$?
[[ "${rc}" -eq 1 ]] || fail "report-origin: exit ${rc} for a repository it has no token for, not 1"
reset_stub
issue $'<!-- claude-origin: other/repository#3 -->'
touch "${STUB}/issue_comment_fails"
rc=0; echo "Done" | "${REPORT}" 8 - 2> /dev/null || rc=$?
[[ "${rc}" -eq 1 ]] || fail "report-origin: exit ${rc} when it couldn't comment, not 1"
rc=0; "${REPORT}" x - 2> /dev/null || rc=$?
[[ "${rc}" -eq 2 ]] || fail "report-origin: accepted a bad issue number"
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

echo "--- wait-pr-checks"
WAITC="${AGENT}/wait-pr-checks"
export POLL_SECONDS=0 SETTLE_POLLS=2 WAIT_MINUTES=5 GH_TOKEN=own-token GITHUB_WORKFLOW="Claude agent" APPROVER=human
# pr_open [head]: the pull request, open at abc1234 or head, closing issue 83
function pr_open() {
    jq -n --arg h "${1:-abc1234}" '{state: "OPEN", headRefOid: $h, closingIssuesReferences: [{number: 83}]}' > "${STUB}/pr_view"
}
# pr_runs <status>:<conclusion>:<workflow>:<event>:<attempt>:<id>...
function pr_runs() {
    local spec status conclusion workflow event attempt id
    for spec in "$@"; do
        IFS=: read -r status conclusion workflow event attempt id <<< "${spec}"
        jq -n --argjson id "${id:-1}" --arg status "${status}" --arg conclusion "${conclusion}" \
            --arg workflow "${workflow:-CD}" --arg event "${event:-pull_request}" --argjson attempt "${attempt:-1}" \
            '{databaseId: $id, name: $workflow, workflowName: $workflow, event: $event, status: $status,
              conclusion: $conclusion, url: "https://example.com/runs/\($id)", attempt: $attempt}'
    done | jq -s .
}
reset_stub
pr_open
pr_runs in_progress::CD > "${STUB}/run_list.1"
pr_runs completed:success:CD:pull_request:1:2 completed:failure:CD:pull_request:1:1 \
    "completed:failure:Claude agent:pull_request_review:1:3" completed:failure:Other:issue_comment:1:4 \
    completed:skipped:Review:pull_request:1:5 > "${STUB}/run_list.2"
"${WAITC}" 12 abc1234 > /dev/null || fail "wait-pr-checks: failed when the approved commit's runs passed"
logged "gh run list --repo example/repository --commit abc1234" || fail "wait-pr-checks: didn't list the commit's runs"
logged "gh pr comment" && fail "wait-pr-checks: commented when the runs passed, or for the agent's own or an older run"
logged "gh run rerun" && fail "wait-pr-checks: reran a run when the runs passed"
# Issue #235: an approval cancels the Claude reviewer's run in progress, the merge neither waits for it nor reruns it
reset_stub
pr_open
pr_runs completed:success:CD:pull_request:1:1 "completed:cancelled:Claude reviewer:pull_request:1:2" \
    "queued::Claude reviewer:pull_request:1:3" > "${STUB}/run_list"
"${WAITC}" 12 abc1234 > /dev/null || fail "wait-pr-checks: waited for, or failed on, the Claude reviewer's run"
logged "gh run rerun" && fail "wait-pr-checks: reran the Claude reviewer's cancelled run"
reset_stub
pr_open
pr_runs "completed:cancelled:Claude reviewer:pull_request:1:2" > "${STUB}/run_list"
echo '{"jobs": []}' > "${STUB}/api"
rc=0; IGNORE_WORKFLOWS="" MAX_RERUNS=0 "${WAITC}" 12 abc1234 > /dev/null 2>&1 || rc=$?
[[ "${rc}" -eq 1 ]] || fail "wait-pr-checks: IGNORE_WORKFLOWS=\"\" didn't wait for the Claude reviewer, exit ${rc}"
reset_stub
pr_open
pr_runs completed:failure:CD > "${STUB}/run_list"
echo "Error: test failed, expected 1 got 2" > "${STUB}/run_view"
echo '{"jobs": []}' > "${STUB}/api"
rc=0; "${WAITC}" 12 abc1234 > /dev/null 2>&1 || rc=$?
[[ "${rc}" -eq 1 ]] || fail "wait-pr-checks: exit ${rc} when a run failed, not 1"
logged "gh run rerun" && fail "wait-pr-checks: reran a failure that doesn't look transient"
logged "gh pr comment 12 --repo example/repository --body-file -" || fail "wait-pr-checks: didn't comment on the pull request"
[[ "$(sed -n '/^gh pr comment/,/^--- end/p' "${STUB}/log" | sed -n 3p)" == "<!-- claude-agent-report: merge checks abc1234 -->" ]] ||
    fail "wait-pr-checks: the failure report doesn't start with the report marker, the agent wouldn't start"
logged "https://example.com/runs/1" || fail "wait-pr-checks: the report doesn't link the failed run"
logged "gh issue comment 83 --repo example/repository --body-file -" ||
    fail "wait-pr-checks: didn't report the failure on the pull request's issue"
reset_stub
pr_open
pr_runs completed:failure:CD:pull_request:1 > "${STUB}/run_list.1"
pr_runs in_progress::CD:pull_request:2 > "${STUB}/run_list.2"
pr_runs completed:success:CD:pull_request:2 > "${STUB}/run_list.3"
echo "dial tcp: lookup registry: i/o timeout" > "${STUB}/run_view"
echo '{"jobs": []}' > "${STUB}/api"
"${WAITC}" 12 abc1234 > /dev/null || fail "wait-pr-checks: failed after a transient failure's rerun passed"
logged "gh run rerun 1 --repo example/repository --failed" || fail "wait-pr-checks: didn't rerun a transient failure"
[[ "$(grep -c '^gh run rerun' "${STUB}/log")" -eq 1 ]] || fail "wait-pr-checks: reran a run more than once for one attempt"
reset_stub
pr_open
pr_runs completed:failure:CD:pull_request:1 > "${STUB}/run_list.1"
pr_runs completed:success:CD:pull_request:2 > "${STUB}/run_list.2"
echo "Error: build failed" > "${STUB}/run_view"
jq -n '{jobs: [{id: 50, conclusion: "failure"}, {id: 51, conclusion: "success"}]}' > "${STUB}/api.1"
jq -n '[{message: "The runner has received a shutdown signal."}]' > "${STUB}/api.2"
"${WAITC}" 12 abc1234 > /dev/null || fail "wait-pr-checks: failed after rerunning a run whose runner was lost"
logged "repos/example/repository/check-runs/50/annotations" || fail "wait-pr-checks: didn't read the failed job's annotations"
logged "check-runs/51/" && fail "wait-pr-checks: read a successful job's annotations"
logged "gh run rerun 1" || fail "wait-pr-checks: didn't rerun a run whose runner was lost"
reset_stub
pr_open
pr_runs completed:failure:CD:pull_request:3 > "${STUB}/run_list"
echo "i/o timeout" > "${STUB}/run_view"
echo '{"jobs": []}' > "${STUB}/api"
"${WAITC}" 12 abc1234 > /dev/null 2>&1 && fail "wait-pr-checks: passed when a run failed after its reruns"
logged "gh run rerun" && fail "wait-pr-checks: reran a run more than MAX_RERUNS times"
reset_stub
pr_open
pr_runs completed:cancelled:CD > "${STUB}/run_list"
touch "${STUB}/run_rerun_fails"
"${WAITC}" 12 abc1234 > /dev/null 2>&1 && fail "wait-pr-checks: passed when a rerun was refused"
logged "Couldn't rerun CD" || fail "wait-pr-checks: didn't say the rerun was refused"
reset_stub
pr_open def5678
"${WAITC}" 12 abc1234 > /dev/null 2>&1 && fail "wait-pr-checks: passed when the head isn't the approved commit"
logged "gh run list" && fail "wait-pr-checks: waited for the runs of a commit that isn't the head"
logged "gh pr comment 12" || fail "wait-pr-checks: didn't say on the pull request the head moved"
reset_stub
pr_open
pr_runs in_progress::CD > "${STUB}/run_list"
rc=0; WAIT_MINUTES=0 "${WAITC}" 12 abc1234 > /dev/null 2>&1 || rc=$?
[[ "${rc}" -eq 1 ]] || fail "wait-pr-checks: exit ${rc} when runs were still going at the deadline, not 1"
logged "still going" || fail "wait-pr-checks: didn't say the runs were still going"
logged "claude-agent-report" && fail "wait-pr-checks: started the agent for runs still going"
reset_stub
pr_open
echo '[]' > "${STUB}/run_list"
"${WAITC}" 12 abc1234 > /dev/null || fail "wait-pr-checks: failed when the commit has no runs"
rc=0; "${WAITC}" 12 2> /dev/null || rc=$?
[[ "${rc}" -eq 2 ]] || fail "wait-pr-checks: exit ${rc} without a commit, not 2"
rc=0; "${WAITC}" 12 'abc;x' 2> /dev/null || rc=$?
[[ "${rc}" -eq 2 ]] || fail "wait-pr-checks: accepted a commit that isn't a sha"
unset POLL_SECONDS SETTLE_POLLS WAIT_MINUTES GH_TOKEN GITHUB_WORKFLOW APPROVER

echo "--- wait-agent-runs"
WAITA="${AGENT}/wait-agent-runs"
export POLL_SECONDS=0 GH_TOKEN=own-token CLAUDE_AGENT_BOT='agent[bot]' APPROVER=human
# status <run id> [handled-through] [author]: an agent status comment, finished when handled-through is set
function status() {
    jq -n --arg id "$1" --arg h "${2:-}" --arg by "${3:-agent[bot]}" \
        '{user: {login: $by}, body: "<!-- claude-agent-status run=\($id)\(if $h == "" then "" else " handled-through=\($h)" end) -->\nworking"}'
}
reset_stub
pr_open
status 5 2026-12-18T12:00:00Z | jq -s . > "${STUB}/api.1"
echo '[]' > "${STUB}/api.2"
"${WAITA}" 12 > /dev/null || fail "wait-agent-runs: failed with no agent run going"
logged "repos/example/repository/issues/12/comments" || fail "wait-agent-runs: didn't read the pull request's comments"
logged "repos/example/repository/issues/83/comments" || fail "wait-agent-runs: didn't read the closed issue's comments"
logged "actions/runs/" && fail "wait-agent-runs: looked up a run whose status comment says it finished"
reset_stub
pr_open
echo '[]' > "${STUB}/api.1"
status 6 | jq -s . > "${STUB}/api.2"
echo '{"status": "in_progress"}' > "${STUB}/api.3"
echo '[]' > "${STUB}/api.4"
status 6 2026-12-18T12:36:30Z | jq -s . > "${STUB}/api.5"
"${WAITA}" 12 > /dev/null || fail "wait-agent-runs: failed once the agent's run on the issue finished"
logged "repos/example/repository/actions/runs/6" || fail "wait-agent-runs: didn't check the agent's run on the issue"
[[ "$(grep -c 'repos/example/repository/issues/83/comments' "${STUB}/log")" -eq 2 ]] ||
    fail "wait-agent-runs: didn't wait for the agent's run on the issue to finish"
logged "gh pr comment" && fail "wait-agent-runs: commented when the agent's run finished in time"
reset_stub
pr_open
{ status 7; status 8 "" human; } | jq -s . > "${STUB}/api.1"
echo '[]' > "${STUB}/api.2"
"${WAITA}" 12 > /dev/null || fail "wait-agent-runs: waited for its own run or a status marker a human wrote"
logged "actions/runs/" && fail "wait-agent-runs: looked up its own run or a run a human's comment names"
reset_stub
pr_open
echo '[]' > "${STUB}/api.1"
status 6 | jq -s . > "${STUB}/api.2"
echo '{"status": "in_progress"}' > "${STUB}/api.3"
rc=0; DEADLINE=0 "${WAITA}" 12 > /dev/null 2>&1 || rc=$?
[[ "${rc}" -eq 1 ]] || fail "wait-agent-runs: exit ${rc} when the agent was still working at the deadline, not 1"
logged "gh pr comment 12 --repo example/repository --body-file -" || fail "wait-agent-runs: didn't say why it wasn't merged"
logged "actions/runs/6" || fail "wait-agent-runs: the comment doesn't link the agent's run"
logged "claude-agent-report" && fail "wait-agent-runs: started the agent while it was still working"
rc=0; "${WAITA}" x 2> /dev/null || rc=$?
[[ "${rc}" -eq 2 ]] || fail "wait-agent-runs: exit ${rc} for a bad number, not 2"
unset POLL_SECONDS GH_TOKEN CLAUDE_AGENT_BOT APPROVER

echo "--- wait-checks"
WAITK="${AGENT}/wait-checks"
export POLL_SECONDS=0 SETTLE_POLLS=2 GH_TOKEN=own-token GITHUB_WORKFLOW="Claude agent" NEW_COMMENTS="${work}/bin/new-comments"
# A stub new-comments, prints $STUB/comments, or that there are none
cat > "${NEW_COMMENTS}" <<'STUB'
#!/usr/bin/env bash
echo "new-comments" >> "${STUB}/log"
if [[ -s "${STUB}/comments" ]]; then cat "${STUB}/comments"; else echo "No new comments on #60 since 2026-12-18T12:00:00Z"; fi
STUB
chmod +x "${NEW_COMMENTS}"
# checks <bucket>:<workflow>:<event>...
function checks() {
    local spec bucket workflow event
    for spec in "$@"; do
        IFS=: read -r bucket workflow event <<< "${spec}"
        jq -n --arg b "${bucket}" --arg w "${workflow:-CD}" --arg e "${event:-pull_request}" \
            '{name: "ci", workflow: $w, event: $e, state: $b, bucket: $b, link: "https://example.com/runs/\($w)"}'
    done | jq -s .
}
reset_stub
checks pending > "${STUB}/pr_checks.1"
checks pass skipping:Review "pending:Claude agent:pull_request_review" > "${STUB}/pr_checks.2"
"${WAITK}" 12 > /dev/null || fail "wait-checks: failed when the checks passed"
logged "gh pr checks 12 --repo example/repository" || fail "wait-checks: didn't read the pull request's checks"
logged "new-comments" || fail "wait-checks: didn't check for new comments while the checks ran"
reset_stub
checks pass fail:CI > "${STUB}/pr_checks"
rc=0; got="$("${WAITK}" 12)" || rc=$?
[[ "${rc}" -eq 1 ]] || fail "wait-checks: exit ${rc} when a check failed, not 1"
[[ "${got}" == *"https://example.com/runs/CI"* ]] || fail "wait-checks: didn't print the failed check's link: ${got}"
reset_stub
checks pending > "${STUB}/pr_checks"
printf -- '--- comment by @human at 2026-12-18T12:30:06Z, u1\nWhat policy said that?\n' > "${STUB}/comments"
rc=0; got="$("${WAITK}" 12)" || rc=$?
[[ "${rc}" -eq 4 ]] || fail "wait-checks: exit ${rc} when a human commented, not 4"
[[ "${got}" == *"What policy said that?"* ]] || fail "wait-checks: didn't print the human's comment: ${got}"
reset_stub
checks pending > "${STUB}/pr_checks"
rc=0; WAIT_MINUTES=0 "${WAITK}" 12 > /dev/null || rc=$?
[[ "${rc}" -eq 3 ]] || fail "wait-checks: exit ${rc} when checks were still running at the time limit, not 3"
reset_stub
checks "pending:Claude agent:pull_request" > "${STUB}/pr_checks"
"${WAITK}" 12 > /dev/null || fail "wait-checks: waited for the agent's own workflow"
reset_stub
"${WAITK}" 12 > /dev/null || fail "wait-checks: failed on a pull request with no checks"
rc=0; "${WAITK}" 2> /dev/null || rc=$?
[[ "${rc}" -eq 2 ]] || fail "wait-checks: exit ${rc} without a pull request number, not 2"
unset POLL_SECONDS SETTLE_POLLS GH_TOKEN GITHUB_WORKFLOW NEW_COMMENTS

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
# Issue #267: a run the server started at another agent's request links the server's notice, and counts from its time
jq -n '{action: "", sender: {login: "orch[bot]"}, issue: {number: 60}, start: {id: 104,
    html_url: "https://example.com/notice/104", created_at: "2026-12-17T10:06:00Z"}}' > "${work}/start.json"
reset_stub
echo '{"id": 99}' > "${STUB}/api"
CLAUDE_AGENT_EVENT_NAME=start CLAUDE_AGENT_EVENT_PATH="${work}/start.json" "${STATUS}" start > /dev/null ||
    fail "agent-status: start failed for a start event"
grep -qF "another agent's request](https://example.com/notice/104)" "${CLAUDE_AGENT_STATE_DIR}/status-start.md" ||
    fail "agent-status: a started run's status comment doesn't link the server's notice"
reset_stub
status_comments 2026-12-17T10:05:00Z
CLAUDE_AGENT_EVENT_NAME=start CLAUDE_AGENT_EVENT_PATH="${work}/start.json" "${STATUS}" covered > /dev/null &&
    fail "agent-status: covered said a start after the earlier run's check was handled"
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
    {user: {login: "human", type: "User"}, created_at: "2026-12-17T10:01:30Z", html_url: "u4", body: "/claude-review opus"},
    {user: {login: "agent[bot]", type: "Bot"}, created_at: "2026-12-17T10:02:00Z", html_url: "u2", body: "status"},
    {user: {login: "agent[bot]", type: "Bot"}, created_at: "2026-12-17T10:03:00Z", html_url: "u3",
        body: "<!-- claude-agent-report: other/repository#3 -->\nMerged"}]' \
    > "${STUB}/api.1"
echo '{"pull_request": null}' > "${STUB}/api.2"
got="$("${NEW}")" || fail "new-comments: failed on an issue"
[[ "${got}" == *"comment by @human at 2026-12-17T10:01:00Z, u1"*"Also fix the docs"* ]] ||
    fail "new-comments: didn't print the new comment: ${got}"
[[ "${got}" == *old* || "${got}" == *status* ]] && fail "new-comments: printed an old comment or the agent's own"
[[ "${got}" == *"/claude-review"* ]] && fail "new-comments: printed a /claude-review request, it's the reviewer's"
[[ "${got}" == *"comment by @agent[bot] at 2026-12-17T10:03:00Z, u3"*Merged* ]] ||
    fail "new-comments: didn't print an agent's report: ${got}"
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
reset_stub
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
logged "requested_reviewers" && fail "push-branch: requested reviews for a branch without a pull request"
# Issue #202: after a --rebased push to a branch with an open pull request, its human reviewers are asked again
reset_stub
echo '[{"number": 5}]' > "${STUB}/pr_list"
cat > "${STUB}/api.1" <<'JSON'
[{"user": {"login": "bob", "type": "User"}, "state": "APPROVED"},
 {"user": {"login": "alice", "type": "User"}, "state": "CHANGES_REQUESTED"},
 {"user": {"login": "bob", "type": "User"}, "state": "COMMENTED"},
 {"user": {"login": "carol", "type": "User"}, "state": "PENDING"},
 {"user": {"login": "reviewer[bot]", "type": "Bot"}, "state": "APPROVED"}]
JSON
echo '{}' > "${STUB}/api.2"
commit five
got="$(in_clone "${PUSH}" --rebased 2> /dev/null)" || fail "push-branch: --rebased failed with a pull request"
logged "gh pr list --repo example/repository --head claude/two --state open" ||
    fail "push-branch: didn't look up the branch's pull request"
logged "gh api --paginate repos/example/repository/pulls/5/reviews" || fail "push-branch: didn't read the reviews"
grep -qxF -- "gh api --method POST repos/example/repository/pulls/5/requested_reviewers -f reviewers[]=alice -f reviewers[]=bob" \
    "${STUB}/log" || fail "push-branch: didn't request alice's and bob's reviews again, and only theirs: $(grep requested_reviewers "${STUB}/log")"
[[ "${got}" == *"requested alice, bob's review of #5 again"* ]] || fail "push-branch: didn't say whom it asked: ${got}"
# Without --rebased, nothing
reset_stub
echo '[{"number": 5}]' > "${STUB}/pr_list"
commit six
in_clone "${PUSH}" > /dev/null 2>&1 || fail "push-branch: didn't push a new commit"
[[ -s "${STUB}/log" ]] && fail "push-branch: called gh without --rebased"
# A pull request nobody has reviewed yet, nothing to ask
reset_stub
echo '[{"number": 5}]' > "${STUB}/pr_list"
echo '[]' > "${STUB}/api"
in_clone "${PUSH}" --rebased > /dev/null 2>&1 || fail "push-branch: --rebased failed without reviews"
logged "requested_reviewers" && fail "push-branch: requested reviews nobody gave"
# When GitHub refuses, it warns and still succeeds, the push is done
reset_stub
echo '[{"number": 5}]' > "${STUB}/pr_list"
touch "${STUB}/api_fails"
commit seven
in_clone "${PUSH}" --rebased > /dev/null 2> "${work}/err" || fail "push-branch: failed when it couldn't read the reviews"
grep -q "request its reviewers' reviews again yourself" "${work}/err" || fail "push-branch: didn't warn it couldn't ask"
[[ "$(remote_head claude/two)" == "$(in_clone git rev-parse HEAD)" ]] || fail "push-branch: didn't push before asking"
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

echo "--- agent-policy.md: self healing, issues #143 and #163, and the alert context bundle, issue #251"
# Humans only approve pull requests: the policy must keep telling the agent to heal alerts itself and hand over last
policy="$(tr -s ' \n' ' ' < "${AGENT}/agent-policy.md")"
for rule in \
    "handing an alert to a human is the last resort" \
    "recover it with \`cluster-action\`" \
    "Do this even when \`cluster-action\` has cleared the symptom" \
    "A rate limit's refusal, 429, has a time to try again after: don't hand the problem to a human for that" \
    "its MCP tool \`cluster_action\`" \
    "does the same" \
    "Before you ask a human to change the cluster, look for a way to make the same change through Git" \
    "raise an issue, with \`raise-issue\`, on the repository that could automate that kind of step" \
    "\`push-branch --rebased\` then requests a review again from each human who reviewed it" \
    "from the orchestration server's alert context bundle" \
    "Don't gather those again: fetch more only where the bundle isn't enough"; do
    grep -qF -- "${rule}" <<< "${policy}" || fail "agent-policy.md no longer says: ${rule}"
done

echo "--- the orchestration server's cluster_action description, issue #259"
# The recovery actions' guidance moved from the policy to the MCP tool's description, released with the server
description="$(sed -n '/^CLUSTER_ACTION = """/,/"""$/p' "${ROOT_DIR}/images/claude-orchestrator/claude_orchestrator/tools.py" |
    sed 's/\\$//' | tr -s ' \n' ' ')"
for rule in \
    "don't hand the problem to a human for that" \
    "has retryAfter" \
    "if any remain, run delete-custom-resources first" \
    "Repeat a minute apart until each is \"already gone\", then uninstall-without-hooks" \
    "delete-orphaned: a PushSecret or Job a HelmRelease or Kustomization that no longer exists left behind" \
    "Never suspend to silence an alert" \
    "Don't repeat an action that didn't fix it"; do
    grep -qF -- "${rule}" <<< "${description}" || fail "cluster_action's description no longer says: ${rule}"
done

echo "--- agent-policy.md: the issue and pull request life cycle, issue #235"
# The agent may close and reopen issues and pull requests, only the merge and the approval it needs are a human's
for rule in \
    "close and reopen issues and pull requests" \
    "never merge or approve a pull request, never enable auto-merge" \
    "comment on the pull request with \`/claude-review\` as the first line"; do
    grep -qF -- "${rule}" <<< "${policy}" || fail "agent-policy.md no longer says: ${rule}"
done
grep -qF -- "Never merge, approve or close a pull request" <<< "${policy}" &&
    fail "agent-policy.md still forbids closing pull requests"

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
            ISSUE_BODY="${4}" ISSUE_LABELS="${3}" SENDER="${2}" AGENT_BOT="agent[bot]" ORCHESTRATOR_BOT="orch[bot]" \
            LABEL_NAME="${6:-}" START_LABEL="${START-alert-start}" bash "${work}/args.sh" > /dev/null || return 1
        sed -n '/^prompt<<CLAUDE_AGENT_EOF$/,/^CLAUDE_AGENT_EOF$/p' "${work}/args.out" | sed '1d;$d'
    }
    while IFS='|' read -r event sender labels body auto want label; do
        got="$(prompt_for "${event}" "${sender}" "${labels}" "${body}" "${auto}" "${label}")" ||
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
opened|orch[bot]||CD failed after merging #5|false|prompt
opened|orch[bot]|claude|CD failed after merging #5|false|prompt
labeled|orch[bot]|claude|CD failed after merging #5|false|none
labeled|agent[bot]|alert,claude,alert-queued,alert-start|An alert is firing|false|prompt|alert-start
labeled|agent[bot]|alert,claude,alert-running|An alert is firing|false|none|alert-running
labeled|someone|alert,claude,alert-start|An alert is firing|false|none|alert-start
CASES
    # A queued alert issue started from the queue is an agent's issue, implemented without asking, issue #173
    [[ "$(prompt_for labeled 'agent[bot]' alert,claude,alert-start 'An alert is firing' false alert-start)" == *"without asking first"* ]] ||
        fail "action.yml: a queued alert issue started from the queue isn't to be acted on without asking"
    [[ -z "$(START='' prompt_for labeled 'agent[bot]' alert,claude,alert-start 'An alert is firing' false alert-start)" ]] ||
        fail "action.yml: the start label gets a prompt when alert issues aren't queued"
    [[ "$(prompt_for opened 'orch[bot]' claude 'CD failed after merging #5' false)" == *"without asking first"* ]] ||
        fail "action.yml: the orchestration server's issue isn't to be implemented without asking"
    [[ "$(prompt_for opened 'agent[bot]' claude 'Raised by the agent' false)" == *"without asking first"*"report-origin 7"* ]] ||
        fail "action.yml: an agent's issue isn't to be implemented without asking, and reported with report-origin"
    [[ "$(prompt_for opened someone '' 'A request' true)" == *"without asking first"* ]] &&
        fail "action.yml: a human's issue is to be implemented without asking"
    # comment_prompt <sender> <labels> <comment body>: the prompt for a comment on issue 7
    function comment_prompt() {
        : > "${work}/args.out"
        env -i PATH="${PATH}" HOME="${work}" GITHUB_EVENT_NAME=issue_comment GITHUB_EVENT_PATH="${work}/opened.json" \
            GITHUB_OUTPUT="${work}/args.out" GITHUB_REPOSITORY=example/repository AUTO_RESPOND=false \
            TRIGGER=@claude LABEL=claude BRANCH_PREFIX=claude/ MAX_TURNS=10 ISSUE_NUMBER=7 ISSUE_TITLE="Alert" \
            ISSUE_LABELS="${2}" COMMENT_BODY="${3}" SENDER="${1}" AGENT_BOT="agent[bot]" ISSUE_IS_PR=false \
            ORCHESTRATOR_BOT="${ORCH-orch[bot]}" bash "${work}/args.sh" > /dev/null || return 1
        sed -n '/^prompt<<CLAUDE_AGENT_EOF$/,/^CLAUDE_AGENT_EOF$/p' "${work}/args.out" | sed '1d;$d'
    }
    report=$'<!-- claude-agent-report: other/repository#3 -->\nMerged'
    [[ "$(comment_prompt 'agent[bot]' '' "${report}")" == "A report has been posted on #7"* ]] ||
        fail "action.yml: no report prompt for an agent's report on an issue without the label"
    [[ "$(comment_prompt 'agent[bot]' claude "${report}")" == "A report has been posted on #7"* ]] ||
        fail "action.yml: no report prompt for an agent's report on a labelled issue"
    [[ "$(comment_prompt human claude "${report}")" == "A report has been posted"* ]] &&
        fail "action.yml: a report prompt for a human's comment with the marker"
    [[ "$(comment_prompt 'agent[bot]' claude "Quoting <!-- claude-agent-report: x/y#1 -->")" == "A report has been posted"* ]] &&
        fail "action.yml: a report prompt for an agent's comment that doesn't start with the marker"
    # The orchestration server's nudges, issue #118
    nudge=$'<!-- claude-orchestrator: nudge comment-1 -->\n@claude, this comment has had no reply'
    [[ "$(comment_prompt 'orch[bot]' '' "${nudge}")" == "The orchestration server, which watches"* ]] ||
        fail "action.yml: no orchestrator prompt for its nudge"
    [[ "$(comment_prompt human claude "${nudge}")" == "The orchestration server"* ]] &&
        fail "action.yml: an orchestrator prompt for a human's comment"
    [[ "$(ORCH='' comment_prompt 'orch[bot]' claude "${nudge}")" == "The orchestration server"* ]] &&
        fail "action.yml: an orchestrator prompt without an orchestrator App"
    # shellcheck disable=SC2016 # the literal expression in action.yml
    grep -qF "format('{0},{1}[bot]', steps.bot.outputs.login, inputs.orchestrator-app-slug)" "${AGENT}/action.yml" ||
        fail "action.yml: claude-code-action's allowed_bots doesn't include the orchestrator's App"
fi

echo "--- claude-agent.yaml: authorise"
# The authorise step with each case's actor, event and body, and a stub gh answering the actor's permission: the agents'
# App's issues, its reviewer's reviews and its reports, comments starting with the report marker, start the agent, its
# other comments don't
WORKFLOW="${ROOT_DIR}/.github/workflows/claude-agent.yaml"
if command -v yq > /dev/null; then
    yq '.jobs.authorise.steps[] | select(.id == "check") | .run' "${WORKFLOW}" > "${work}/authorise.sh"
    while IFS='|' read -r actor event action permission body want label; do
        reset_stub
        jq -n --arg p "${permission}" '{permission: $p}' > "${STUB}/api"
        : > "${work}/authorise.out"
        env -i PATH="${PATH}" STUB="${STUB}" GH_TOKEN=t GITHUB_REPOSITORY=example/repository \
            GITHUB_OUTPUT="${work}/authorise.out" ACTOR="${actor}" AGENT_BOT='agent[bot]' ORCHESTRATOR_BOT='orch[bot]' \
            TRIGGER=@claude EVENT="${event}" LABEL_NAME="${label}" START_LABEL=alert-start \
            ACTION="${action}" REVIEW_BODY="" COMMENT_BODY="${body//\\n/$'\n'}" bash "${work}/authorise.sh" > /dev/null 2>&1 ||
            { fail "authorise: failed for ${actor} ${event}"; continue; }
        got="$(sed -n 's/^allowed=//p' "${work}/authorise.out")"
        [[ "${got}" == "${want}" ]] || fail "authorise: ${actor} ${event} ${action} '${body}': allowed=${got}, not ${want}"
    done <<'CASES'
agent[bot]|issue_comment|created||<!-- claude-agent-report: other/repository#3 -->\nMerged|true
agent[bot]|issue_comment|created||Quoting <!-- claude-agent-report: x/y#1 -->|false
agent[bot]|issue_comment|created||<!-- claude-agent-status run=1 -->|false
agent[bot]|issues|opened||Raised by the agent|true
agent[bot]|issues|labeled||Raised by the agent|false
human|issue_comment|created|write|@claude fix it|true
human|issue_comment|created|read|<!-- claude-agent-report: x/y#1 -->|false
orch[bot]|issue_comment|created||<!-- claude-orchestrator: nudge comment-1 -->\n@claude, this comment has had no reply|true
orch[bot]|issue_comment|created||<!-- claude-orchestrator: notice -->\nThe Claude agent has a run queued|false
orch[bot]|issue_comment|created||<!-- claude-orchestrator: merge -->\nMerged after @human's approval|false
orch[bot]|issue_comment|created||<!-- claude-agent-report: x/y#1 -->\nMerged|false
orch[bot]|issues|opened||CD failed after merging #5|true
orch[bot]|issues|labeled||CD failed after merging #5|false
agent[bot]|issues|labeled||An alert is firing|true|alert-start
agent[bot]|issues|labeled||An alert is firing|false|alert-running
agent[bot]|issues|labeled||An alert is firing|false|alert-queued
agent[bot]|issues|labeled||An alert is firing|false|claude
orch[bot]|issues|labeled||An alert is firing|false|alert-start
CASES
    # A run the orchestration server dispatched, issue #204: the dispatch must be the server's, or by someone who can
    # write, and the event it names is authorised as the event itself would be, from the payload dispatched-event wrote
    function dispatched_case() { # <dispatcher> <event> <action> <sender> <permission> <body> [label]
        reset_stub
        jq -n --arg p "$5" '{permission: $p}' > "${STUB}/api"
        local file="${work}/dispatched.json"
        if [[ "$2" == missing ]]; then
            file=""
        else
            jq -n --arg e "$2" --arg a "$3" --arg s "$4" --arg b "${6//\\n/$'\n'}" --arg l "${7:-}" \
                '{action: $a, sender: {login: $s}, claude_orchestrator: {event: $e}, comment: {body: $b},
                  label: (if $l == "" then null else {name: $l} end)}' > "${file}"
        fi
        : > "${work}/authorise.out"
        env -i PATH="${PATH}" STUB="${STUB}" GH_TOKEN=t GITHUB_REPOSITORY=example/repository \
            GITHUB_OUTPUT="${work}/authorise.out" ACTOR="$1" AGENT_BOT='agent[bot]' ORCHESTRATOR_BOT='orch[bot]' \
            TRIGGER=@claude EVENT=workflow_dispatch START_LABEL=alert-start DISPATCHED=true DISPATCH_FILE="${file}" \
            bash "${work}/authorise.sh" > /dev/null 2>&1 || { echo failed; return; }
        sed -n 's/^allowed=//p' "${work}/authorise.out"
    }
    while IFS='|' read -r dispatcher event action sender permission body want label; do
        got="$(dispatched_case "${dispatcher}" "${event}" "${action}" "${sender}" "${permission}" "${body}" "${label}")"
        [[ "${got}" == "${want}" ]] ||
            fail "authorise: dispatched by ${dispatcher}, ${event} ${action} by ${sender} (${permission}) '${body}': allowed=${got}, not ${want}"
    done <<'CASES'
orch[bot]|issue_comment|created|human|write|@claude fix it|true
orch[bot]|issue_comment|created|human|read|@claude fix it|false
human|issue_comment|created|human|write|@claude fix it|true
human|issue_comment|created|human|read|@claude fix it|false
orch[bot]|issue_comment|created|agent[bot]||<!-- claude-agent-report: o/r#3 -->\nMerged|true
orch[bot]|issue_comment|created|agent[bot]||<!-- claude-agent-status run=1 -->|false
orch[bot]|issue_comment|created|orch[bot]||<!-- claude-orchestrator: nudge c-1 -->\n@claude, no reply|true
orch[bot]|issue_comment|created|orch[bot]||<!-- claude-orchestrator: queue -->\nqueued|false
orch[bot]|issues|opened|agent[bot]||Raised by the agent|true
orch[bot]|issues|labeled|agent[bot]||An alert|true|alert-start
orch[bot]|issues|labeled|agent[bot]||An alert|false|claude
orch[bot]|resume||orch[bot]|||true
orch[bot]|resume||agent[bot]|||false
orch[bot]|resume||human|write||false
orch[bot]|start||orch[bot]|||true
orch[bot]|start||agent[bot]|||false
orch[bot]|start||human|write||false
human|start||orch[bot]|write||true
orch[bot]|missing||human|write||false
CASES
    # The alert queue, issue #173: alert-slot runs on the general runners before the agent job takes a Claude runner,
    # the agent job doesn't run for a queued issue, alert-release frees the slot however the agent job finished, and
    # authorise's if lets the start label through only on alert issues, while alerts are queued
    [[ "$(yq '.jobs.alert-slot.needs | join(",")' "${WORKFLOW}")" == authorise,notify &&
        "$(yq '.jobs.alert-slot.steps[0].with.command' "${WORKFLOW}")" == queue-take &&
        "$(yq '.jobs.alert-slot.runs-on' "${WORKFLOW}")" == "$(yq '.jobs.merge.runs-on' "${WORKFLOW}")" ]] ||
        fail "claude-agent.yaml: alert-slot doesn't take a slot after authorise, on the merge job's general runners"
    slot_if="$(yq '.jobs.alert-slot.if' "${WORKFLOW}")"
    for condition in "inputs.alert-concurrency > 0" "github.event_name == 'issues'" \
        "contains(github.event.issue.labels.*.name, inputs.alert-label)" "github.event.action == 'opened'" \
        "github.event.label.name == inputs.alert-start-label"; do
        [[ "${slot_if}" == *"${condition}"* ]] || fail "claude-agent.yaml: alert-slot's if doesn't have ${condition}"
    done
    agent_if="$(yq '.jobs.agent.if' "${WORKFLOW}")"
    [[ "$(yq '.jobs.agent.needs | join(",")' "${WORKFLOW}")" == authorise,notify,alert-slot &&
        "${agent_if}" == *"!cancelled()"* &&
        "${agent_if}" == *"(needs.alert-slot.result != 'success' || needs.alert-slot.outputs.run == 'true')"* ]] ||
        fail "claude-agent.yaml: the agent job doesn't wait for alert-slot, or runs for a queued alert issue, or not when alert-slot was skipped or failed"
    # The orchestration server's queue, issue #204: notify runs after authorise on the general runners, and when the
    # server took the event neither alert-slot nor the agent job runs. When notify was skipped or failed, they run
    notify_if="$(yq '.jobs.notify.if' "${WORKFLOW}")"
    [[ "$(yq '.jobs.notify.needs' "${WORKFLOW}")" == authorise &&
        "${notify_if}" == *"inputs.notify-orchestrator"* &&
        "${notify_if}" == *"needs.authorise.outputs.allowed == 'true'"* &&
        "${notify_if}" == *"github.event_name != 'workflow_dispatch'"* &&
        "$(yq '.jobs.notify.runs-on' "${WORKFLOW}")" == *"-runners"* &&
        "$(yq '.jobs.notify.runs-on' "${WORKFLOW}")" != *"claude-"* &&
        "$(yq -o=json -I=0 '.jobs.notify.permissions' "${WORKFLOW}")" == "{}" &&
        "$(yq '.jobs.notify.outputs.queued' "${WORKFLOW}")" == "\${{ steps.send.outputs.outcome == 'queued' }}" ]] ||
        fail "claude-agent.yaml: notify doesn't send the authorised event from the general runners with no GitHub permissions, or says queued for another outcome"
    for job in agent alert-slot; do
        [[ "$(yq ".jobs.${job}.if" "${WORKFLOW}")" == *"needs.notify.outputs.queued != 'true'"* &&
            "$(yq ".jobs.${job}.if" "${WORKFLOW}")" == *"!cancelled()"* ]] ||
            fail "claude-agent.yaml: ${job} runs when the orchestration server took the event, or not when notify was skipped"
    done
    [[ "$(yq '.jobs.agent.concurrency.group' "${WORKFLOW}")" == *"github.event.inputs.number"* ]] ||
        fail "claude-agent.yaml: a dispatched run isn't in its issue's concurrency group"
    authorise_if="$(yq '.jobs.authorise.if' "${WORKFLOW}")"
    [[ "${authorise_if}" == *"github.event_name == 'workflow_dispatch' && github.event.inputs.event != ''"* ]] ||
        fail "claude-agent.yaml: authorise doesn't check a dispatched run"
    CALLER="${ROOT_DIR}/.github/workflows/claude.yaml"
    [[ "$(yq '.jobs.claude.with.notify-orchestrator' "${CALLER}")" == true &&
        "$(yq '.on.workflow_dispatch.inputs | keys | join(",")' "${CALLER}")" == "event,action,number,object-id,sender,activity" ]] ||
        fail "claude.yaml: doesn't notify the orchestration server, or can't be dispatched with the event's reference"
    [[ "$(yq '.jobs.alert-release.needs | join(",")' "${WORKFLOW}")" == alert-slot,agent &&
        "$(yq '.jobs.alert-release.if' "${WORKFLOW}")" == "always() && needs.alert-slot.outputs.run == 'true'" &&
        "$(yq '.jobs.alert-release.steps[0].with.command' "${WORKFLOW}")" == queue-release ]] ||
        fail "claude-agent.yaml: alert-release doesn't free the slot whenever the agent job held one"
    grep -qF "github.event.label.name == inputs.alert-start-label &&
            contains(github.event.issue.labels.*.name, inputs.alert-label))" <<< "$(yq '.jobs.authorise.if' "${WORKFLOW}")" ||
        fail "claude-agent.yaml: authorise's if doesn't let the alert queue's start label through on alert issues"
    # The orchestration server's notices don't even start a runner: authorise's if only lets its comments through when
    # they mention the trigger phrase, issue #118
    authorise_if="$(yq '.jobs.authorise.if' "${WORKFLOW}")"
    grep -qF "github.event.comment.user.login != format('{0}[bot]', inputs.orchestrator-app-slug) ||
          contains(github.event.comment.body, inputs.trigger-phrase))" <<< "${authorise_if}" ||
        fail "claude-agent.yaml: authorise's if lets the orchestration server's notices start a runner"
    grep -qF "github.event.sender.login == format('{0}[bot]', inputs.orchestrator-app-slug)" <<< "${authorise_if}" ||
        fail "claude-agent.yaml: authorise's if doesn't let the orchestration server's issues through"
    # shellcheck disable=SC2016 # the literal expression in claude-agent.yaml
    grep -qF 'orchestrator-app-slug: ${{ inputs.orchestrator-app-slug }}' "${WORKFLOW}" ||
        fail "claude-agent.yaml: doesn't pass orchestrator-app-slug to the action"
    grep -qF "startsWith(github.event.comment.body, '<!-- claude-agent-report')" <<< "$(yq '.jobs.authorise.if' "${WORKFLOW}")" ||
        fail "claude-agent.yaml: authorise's if doesn't let the agents' reports through, only when they start with the marker"
    # shellcheck disable=SC2016 # the literal command in the workflow
    grep -qF 'wait-pr-checks "${PR}" "${HEAD_SHA}"' <<< "$(yq '.jobs.merge.steps[].run' "${WORKFLOW}")" ||
        fail "claude-agent.yaml: the merge job doesn't wait for the approved commit's runs"
    [[ "$(yq '[.jobs.merge.steps[].name] | (to_entries | map(select(.value | test("^Wait for the approved"))) | .[0].key) < (to_entries | map(select(.value == "Merge the approved pull request")) | .[0].key)' "${WORKFLOW}")" == true ]] ||
        fail "claude-agent.yaml: the merge job merges before waiting for the approved commit's runs"
fi

echo "--- action.yml: dispatched runs' prompts, issue #204"
if command -v yq > /dev/null; then
    function dispatched_prompt() { # <event> <action> <sender> <labels> <comment body> [label]
        : > "${work}/args.out"
        jq -n --arg a "$2" '{action: $a}' > "${work}/dispatched-args.json"
        env -i PATH="${PATH}" HOME="${work}" GITHUB_EVENT_NAME=workflow_dispatch CLAUDE_AGENT_EVENT_NAME="$1" \
            CLAUDE_AGENT_EVENT_PATH="${work}/dispatched-args.json" GITHUB_EVENT_PATH="${work}/opened.json" \
            GITHUB_OUTPUT="${work}/args.out" GITHUB_REPOSITORY=example/repository AUTO_RESPOND=false \
            TRIGGER=@claude LABEL=claude BRANCH_PREFIX=claude/ MAX_TURNS=10 ISSUE_NUMBER=7 NUMBER=7 ISSUE_TITLE="Bug" \
            ISSUE_LABELS="$4" COMMENT_BODY="$5" COMMENT_URL=https://example/c SENDER="$3" AGENT_BOT="agent[bot]" \
            ISSUE_IS_PR=false ORCHESTRATOR_BOT="orch[bot]" DISPATCHED=true ACTIVITY="example/repository#7" \
            LABEL_NAME="${6:-}" START_LABEL=alert-start START_URL="${START_URL:-}" bash "${work}/args.sh" > /dev/null || return 1
        sed -n '/^prompt<<CLAUDE_AGENT_EOF$/,/^CLAUDE_AGENT_EOF$/p' "${work}/args.out" | sed '1d;$d'
    }
    got="$(dispatched_prompt issue_comment created human '' '@claude please look')"
    [[ "${got}" == "@human mentioned @claude in a comment on #7"*"https://example/c"*"activity example/repository#7"* ]] ||
        fail "action.yml: a dispatched comment mentioning the trigger phrase gets no prompt of its own: ${got}"
    got="$(dispatched_prompt issues labeled human claude '' claude)"
    [[ "${got}" == "Issue #7 in example/repository, \"Bug\", was labelled claude for you by @human."* ]] ||
        fail "action.yml: a dispatched labelled issue gets no new issue prompt: ${got}"
    got="$(dispatched_prompt resume '' 'orch[bot]' claude '')"
    [[ "${got}" == "The orchestration server asked your last run on #7"*"carry on"* ]] ||
        fail "action.yml: a resumed run doesn't get the resume prompt: ${got}"
    # Issue #267: a run another agent asked the server to start links the server's notice
    got="$(START_URL=https://example/notice dispatched_prompt start '' 'orch[bot]' claude '')"
    [[ "${got}" == "The agent working on another issue in example/repository asked the orchestration server to start you on issue #7"*"https://example/notice"*"claude/issue-7-"*"started this run from its queue"* ]] ||
        fail "action.yml: a started run doesn't get the start prompt with the notice's link: ${got}"
    got="$(dispatched_prompt issue_comment created 'orch[bot]' '' $'<!-- claude-orchestrator: nudge c-1 -->\n@claude, x')"
    [[ "${got}" == "The orchestration server, which watches"*"started this run from its queue"* ]] ||
        fail "action.yml: a dispatched nudge doesn't get the nudge prompt and the queue's note: ${got}"
    [[ "$(yq '.runs.steps[] | select(.id == "event") | .run' "${AGENT}/action.yml")" == *dispatched-event* ]] ||
        fail "action.yml: a dispatched run doesn't read its event with dispatched-event"
    grep -qF 'github.event.' <<< "$(yq '.runs.steps[] | select(.id == "args") | .env' "${AGENT}/action.yml")" &&
        fail "action.yml: the prompt reads the event that started the run, not the one it is for"
fi

echo "--- dispatched-event"
# A gh answering each API path from a file named after it
mkdir -p "${work}/dbin" "${work}/dstub"
cat > "${work}/dbin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
path=""
for a in "$@"; do [[ "${a}" == api || "${a}" == --* ]] || path="${a}"; done
path="${path%%\?*}"
f="${DSTUB}/${path//\//_}.json"
[[ -f "${f}" ]] || { echo "gh: 404 ${path}" >&2; exit 1; }
cat "${f}"
STUB
chmod +x "${work}/dbin/gh"
function dispatched() { # <event> <action> <number> <object id> <sender>
    jq -n --arg e "$1" --arg a "$2" --arg n "$3" --arg o "$4" --arg s "$5" \
        '{inputs: {event: $e, action: $a, number: $n, "object-id": $o, sender: $s, activity: "example/repository#7"},
          repository: {name: "repository", default_branch: "main"}}' > "${work}/dispatch.json"
    rm -f "${work}/payload.json"
    env -i PATH="${work}/dbin:${PATH}" DSTUB="${work}/dstub" GH_TOKEN=t GITHUB_REPOSITORY=example/repository \
        GITHUB_EVENT_PATH="${work}/dispatch.json" bash "${AGENT}/dispatched-event" "${work}/payload.json" 2> "${work}/derr"
}
d="${work}/dstub"
echo '{"number": 7, "title": "Bug", "user": {"login": "human"}, "labels": []}' > "${d}/repos_example_repository_issues_7.json"
echo '{"number": 9, "title": "Fix", "user": {"login": "agent[bot]"}, "pull_request": {}}' > "${d}/repos_example_repository_issues_9.json"
echo '{"number": 9, "head": {"ref": "claude/x"}, "user": {"login": "agent[bot]"}}' > "${d}/repos_example_repository_pulls_9.json"
echo '{"id": 101, "user": {"login": "human"}, "body": "@claude go", "issue_url": "https://api/repos/example/repository/issues/7"}' > "${d}/repos_example_repository_issues_comments_101.json"
echo '{"id": 102, "user": {"login": "human"}, "body": "x", "issue_url": "https://api/repos/example/repository/issues/8"}' > "${d}/repos_example_repository_issues_comments_102.json"
echo '{"id": 55, "user": {"login": "human"}, "body": "@claude", "state": "commented"}' > "${d}/repos_example_repository_pulls_9_reviews_55.json"
echo '[{"event": "labeled", "actor": {"login": "human"}, "label": {"name": "claude"}}]' > "${d}/repos_example_repository_issues_7_events.json"
out="$(dispatched issue_comment created 7 101 human)" || fail "dispatched-event: refused a real comment: $(cat "${work}/derr")"
[[ "${out}" == *"event=issue_comment"*"number=7"*"is-pr=false"* &&
    "$(jq -r '.comment.body + "|" + (.issue.number | tostring) + "|" + .sender.login + "|" + .repository.name' "${work}/payload.json")" == "@claude go|7|human|repository" ]] ||
    fail "dispatched-event: the comment's payload isn't the event's: ${out}"
dispatched issue_comment created 7 102 human > /dev/null && fail "dispatched-event: took a comment on another issue"
dispatched issue_comment created 7 101 mallory > /dev/null && fail "dispatched-event: took a comment that isn't the sender's"
dispatched issue_comment created 7 103 human > /dev/null && fail "dispatched-event: took a comment that doesn't exist"
dispatched pull_request_review submitted 9 55 human > /dev/null || fail "dispatched-event: refused a real review: $(cat "${work}/derr")"
[[ "$(jq -r '.review.id, .pull_request.head.ref' "${work}/payload.json" | paste -sd,)" == "55,claude/x" &&
    "$(jq -r 'has("issue")' "${work}/payload.json")" == false ]] || fail "dispatched-event: the review's payload isn't the event's"
dispatched pull_request_review submitted 7 55 human > /dev/null && fail "dispatched-event: took a review of an issue"
dispatched issues labeled 7 0 human > /dev/null || fail "dispatched-event: refused a label the sender added"
[[ "$(jq -r .label.name "${work}/payload.json")" == claude ]] || fail "dispatched-event: no label in the payload"
dispatched issues labeled 7 0 mallory > /dev/null && fail "dispatched-event: took a label the sender didn't add"
dispatched issues opened 7 0 human > /dev/null || fail "dispatched-event: refused an issue the sender opened"
dispatched issues opened 7 0 mallory > /dev/null && fail "dispatched-event: took an issue the sender didn't open"
dispatched resume '' 7 0 'orch[bot]' > /dev/null || fail "dispatched-event: refused a resume"
[[ "$(jq -r '.resume.created_at != null and .sender.type == "Bot"' "${work}/payload.json")" == true ]] ||
    fail "dispatched-event: a resume has no time, or its sender isn't a bot"
# Issue #267: a start event names the server's start notice on the issue
printf '%s\n' '{"id": 104, "user": {"login": "orch[bot]"}, "body": "<!-- claude-orchestrator: start -->\nstarted", "created_at": "2027-01-02T12:00:00Z", "html_url": "https://github.com/example/repository/issues/7#issuecomment-104", "issue_url": "https://api/repos/example/repository/issues/7"}' > "${d}/repos_example_repository_issues_comments_104.json"
printf '%s\n' '{"id": 105, "user": {"login": "orch[bot]"}, "body": "<!-- claude-orchestrator: queue -->\nqueued", "issue_url": "https://api/repos/example/repository/issues/7"}' > "${d}/repos_example_repository_issues_comments_105.json"
printf '%s\n' '{"id": 106, "user": {"login": "mallory"}, "body": "<!-- claude-orchestrator: start -->\nstarted", "issue_url": "https://api/repos/example/repository/issues/7"}' > "${d}/repos_example_repository_issues_comments_106.json"
printf '%s\n' '{"id": 107, "user": {"login": "orch[bot]"}, "body": "<!-- claude-orchestrator: start -->\nstarted", "issue_url": "https://api/repos/example/repository/issues/9"}' > "${d}/repos_example_repository_issues_comments_107.json"
out="$(dispatched start '' 7 104 'orch[bot]')" || fail "dispatched-event: refused a start: $(cat "${work}/derr")"
[[ "${out}" == *"event=start"*"number=7"* &&
    "$(jq -r '[.start.created_at, .start.html_url, .sender.type, (.issue.number | tostring)] | join("|")' "${work}/payload.json")" == "2027-01-02T12:00:00Z|https://github.com/example/repository/issues/7#issuecomment-104|Bot|7" ]] ||
    fail "dispatched-event: a start's payload has no notice, time or issue: ${out}"
dispatched start '' 7 105 'orch[bot]' > /dev/null && fail "dispatched-event: took a start whose comment isn't a start notice"
dispatched start '' 7 106 'orch[bot]' > /dev/null && fail "dispatched-event: took a start notice that isn't the sender's"
# A start notice a human posted, with the human as the sender, gets through here, authorise only takes a start from the
# server's App, see its cases
dispatched start '' 7 102 'orch[bot]' > /dev/null && fail "dispatched-event: took a start notice on another issue"
dispatched start '' 9 107 'orch[bot]' > /dev/null && fail "dispatched-event: took a start for a pull request"
dispatched start '' 7 0 'orch[bot]' > /dev/null && fail "dispatched-event: took a start without its notice"
dispatched push '' 7 0 human > /dev/null && fail "dispatched-event: took an event the agent doesn't handle"
dispatched issue_comment created '7; rm -rf' 101 human > /dev/null && fail "dispatched-event: took a number that isn't one"
dispatched issue_comment created 7 101 'not a login' > /dev/null && fail "dispatched-event: took a sender that isn't a login"

echo "--- claude-notify: send-event"
SEND="${ROOT_DIR}/.github/actions/claude-notify/send-event"
# A curl answering each try from $CSTUB/codes, one per line, and logging the requests
mkdir -p "${work}/cbin"
cat > "${work}/cbin/curl" <<'STUB'
#!/usr/bin/env bash
out=""; data=""
args=("$@")
for i in "${!args[@]}"; do
    [[ "${args[i]}" == -o ]] && out="${args[i + 1]}"
    [[ "${args[i]}" == --data-binary ]] && data="${args[i + 1]#@}"
    [[ "${args[i]}" == -H && "${args[i + 1]}" == @* ]] && auth="${args[i + 1]#@}"
done
code="$(head -n 1 "${CSTUB}/codes")"
sed -i 1d "${CSTUB}/codes"
[[ -n "${code}" ]] || code=000
{ echo "url ${args[-1]}"; cat "${data}"; echo; cat "${auth}"; } >> "${CSTUB}/log"
echo '{"message": "m", "activity": "example/repository#7"}' > "${out}"
printf '%s' "${code}"
STUB
chmod +x "${work}/cbin/curl"
mkdir -p "${work}/cstub"
echo '{"action": "created", "issue": {"number": 7}, "comment": {"id": 101, "html_url": "https://github.com/example/repository/issues/7#issuecomment-101", "created_at": "2026-12-29T10:00:00Z", "body": "secret words"}, "sender": {"login": "human"}}' > "${work}/comment-event.json"
printf 'token-value
' > "${work}/events-token"
function send() { # <codes, one per line>
    printf '%s' "$1" > "${work}/cstub/codes"
    : > "${work}/cstub/log"
    : > "${work}/send.out"
    env -i PATH="${work}/cbin:${PATH}" CSTUB="${work}/cstub" GITHUB_EVENT_NAME=issue_comment \
        GITHUB_EVENT_PATH="${work}/comment-event.json" GITHUB_REPOSITORY=example/repository GITHUB_RUN_ID=9 \
        GITHUB_RUN_ATTEMPT=1 GITHUB_OUTPUT="${work}/send.out" CLAUDE_NOTIFY_RETRY_SECONDS=0 \
        CLAUDE_ORCHESTRATOR_EVENTS_URL="${URL-http://orchestrator:8080}" \
        CLAUDE_ORCHESTRATOR_EVENTS_TOKEN_FILE="${work}/events-token" bash "${SEND}" > /dev/null 2>&1 || echo "exit $?"
    sed -n 's/^outcome=//p' "${work}/send.out"
}
[[ "$(send $'202\n')" == queued ]] || fail "send-event: a 202 isn't queued"
if ! grep -qF "url http://orchestrator:8080/v1/events/example/repository/7" "${work}/cstub/log" ||
    ! grep -qF '"id":"issue_comment:101"' "${work}/cstub/log" || ! grep -qF "Authorization: Bearer token-value" "${work}/cstub/log"; then
    fail "send-event: didn't send the comment's reference with the token"
fi
grep -qF "secret words" "${work}/cstub/log" && fail "send-event: sent the comment's body"
[[ "$(send $'503\n000\n202\n')" == queued && "$(grep -c '^url ' "${work}/cstub/log")" -eq 3 ]] ||
    fail "send-event: didn't retry until the server took it"
[[ "$(send $'503\n503\n503\n503\n503\n503\n')" == fallback && "$(grep -c '^url ' "${work}/cstub/log")" -eq 5 ]] ||
    fail "send-event: didn't fall back to a direct run after 5 tries"
[[ "$(send $'403\n403\n403\n403\n403\n')" == fallback ]] || fail "send-event: a refusal isn't a direct run"
[[ "$(URL='' send '')" == fallback ]] || fail "send-event: a runner without the server's URL doesn't run the agent directly"

echo "--- mcp-config"
MCP="${AGENT}/mcp-config"
cfg="${work}/mcp/mcp.json"
unset CLAUDE_AGENT_GRAFANA_URL GRAFANA_SERVICE_ACCOUNT_TOKEN CLAUDE_AGENT_GRAFANA_CA_FILE MCP_GRAFANA
unset CLAUDE_AGENT_NEWRELIC_ACCOUNT_ID CLAUDE_AGENT_NEWRELIC_REGION NEW_RELIC_API_KEY NR_QUERY_ENDPOINT CLAUDE_AGENT_NEWRELIC_MCP
unset CLAUDE_AGENT_SESSION_STORE_URL CLAUDE_AGENT_SESSION_TOKEN_FILE CLAUDE_AGENT_ORCHESTRATOR_MCP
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

echo "--- action.yml: the MCP configuration in claude_args"
# claude-code-action merges inline --mcp-config JSON with its own servers, e.g. github_comment, and drops a file path
# when it has any, issue #216: the args step passes the configuration inline, quoted for claude_args' shell-style parsing
if [[ -s "${work}/args.sh" ]]; then
    # mcp_args <MCP_CONFIG>: the --mcp-config values in the args step's claude-args, one JSON document per line
    function mcp_args() {
        : > "${work}/args.out"
        env -i PATH="${PATH}" HOME="${work}" GITHUB_EVENT_NAME=issues GITHUB_EVENT_PATH="${work}/opened.json" \
            GITHUB_OUTPUT="${work}/args.out" GITHUB_REPOSITORY=example/repository AUTO_RESPOND=false \
            TRIGGER=@claude LABEL=claude BRANCH_PREFIX=claude/ MAX_TURNS=10 ISSUE_NUMBER=7 ISSUE_TITLE="Alert" \
            ISSUE_BODY="Raised by the agent" ISSUE_LABELS=claude SENDER="agent[bot]" AGENT_BOT="agent[bot]" \
            MCP_CONFIG="${1}" bash "${work}/args.sh" > /dev/null || return 1
        sed -n '/^claude-args<<CLAUDE_AGENT_EOF$/,/^CLAUDE_AGENT_EOF$/p' "${work}/args.out" | sed '1d;$d' |
            python3 -c '
import shlex, sys
args = shlex.split(sys.stdin.read())
for i, arg in enumerate(args):
    if arg == "--mcp-config":
        print(args[i + 1])'
    }
    # A CA path with a quote and spaces, so the quoting is tested
    ca="${work}/it's a ca.crt"
    printf 'ca' > "${ca}"
    CLAUDE_AGENT_GRAFANA_CA_FILE="${ca}" "${MCP}" "${cfg}" > /dev/null
    got="$(mcp_args "${cfg}")" || fail "action.yml: the args step failed with an MCP configuration"
    [[ "$(grep -c . <<< "${got}")" -eq 1 ]] || fail "action.yml: claude-args hasn't one --mcp-config: ${got}"
    [[ "${got}" == "{"* ]] ||
        fail "action.yml: claude-args' --mcp-config isn't inline JSON, claude-code-action drops a file path: ${got}"
    jq -e --arg ca "${ca}" '.mcpServers.grafana.args[-1] == $ca' <<< "${got}" > /dev/null ||
        fail "action.yml: claude-args' --mcp-config isn't the configuration: ${got}"
    jq -e --slurpfile want "${cfg}" '. == $want[0]' <<< "${got}" > /dev/null ||
        fail "action.yml: claude-args' --mcp-config differs from mcp-config's file: ${got}"
    got="$(mcp_args '')" || fail "action.yml: the args step failed without an MCP configuration"
    [[ -z "${got}" ]] || fail "action.yml: --mcp-config in claude-args without an MCP configuration: ${got}"
    grep -q -- '--mcp-config' "${work}/args.out" && fail "action.yml: --mcp-config in claude-args without an MCP configuration"
fi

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

echo "--- mcp-config: New Relic"
# Issue #226: New Relic's remote MCP server when the account and key are set, the key never in the file, only the read
# tools' tags, and alongside Grafana's
NRKEY="NRAK-not-a-real-key-0123456789"
export CLAUDE_AGENT_NEWRELIC_ACCOUNT_ID=1234567 NEW_RELIC_API_KEY="${NRKEY}"
unset CLAUDE_AGENT_NEWRELIC_REGION CLAUDE_AGENT_NEWRELIC_MCP
# Off unless turned on, the organisation must allow New Relic's MCP server
for mcp in "" false yes TRUE; do
    got="$(CLAUDE_AGENT_NEWRELIC_MCP="${mcp}" "${MCP}" "${cfg}" 2> "${work}/err")" ||
        fail "mcp-config: failed with CLAUDE_AGENT_NEWRELIC_MCP=${mcp}"
    [[ -z "${got}" && ! -e "${cfg}" && ! -s "${work}/err" ]] ||
        fail "mcp-config: configured or warned about New Relic's MCP server with CLAUDE_AGENT_NEWRELIC_MCP=${mcp}, not true"
done
OBS="${AGENT}/observability-line"
got="$("${OBS}" '')"
[[ "${got}" == "New Relic account 1234567, region US, through nr-query, New Relic's MCP server isn't turned on, with a read-only user's API key" ]] ||
    fail "observability-line: New Relic without its MCP server: ${got}"
export CLAUDE_AGENT_NEWRELIC_MCP=true
got="$("${MCP}" "${cfg}" 2> "${work}/err")" || fail "mcp-config: failed with New Relic"
[[ "${got}" == "${cfg}" ]] || fail "mcp-config: printed ${got} with New Relic, not the configuration's path"
[[ -s "${work}/err" ]] && fail "mcp-config: warned with New Relic: $(cat "${work}/err")"
jq -e --arg helper "bash ${AGENT}/newrelic-mcp-headers" '
    (.mcpServers | keys) == ["newrelic"] and
    .mcpServers.newrelic == {
        type: "http",
        url: "https://mcp.newrelic.com/mcp/",
        headers: {"include-tags": "discovery,data-access,alerting,incident-response,performance-analytics"},
        headersHelper: $helper
    }' "${cfg}" > /dev/null || fail "mcp-config: unexpected New Relic configuration: $(cat "${cfg}")"
grep -qF "${NRKEY}" "${cfg}" && fail "mcp-config: wrote New Relic's key to the configuration"
for tag in advanced-analysis gap-analysis monitoring-analysis; do
    grep -qF "${tag}" "${cfg}" && fail "mcp-config: New Relic's include-tags has ${tag}, whose tools aren't read only or need OAuth"
done
CLAUDE_AGENT_NEWRELIC_REGION=EU "${MCP}" "${cfg}" > /dev/null 2> "${work}/err"
jq -e '.mcpServers.newrelic.url == "https://mcp.eu.newrelic.com/mcp/"' "${cfg}" > /dev/null ||
    fail "mcp-config: an EU account doesn't get New Relic's EU server: $(cat "${cfg}")"
CLAUDE_AGENT_NEWRELIC_REGION=us "${MCP}" "${cfg}" > /dev/null 2> "${work}/err"
jq -e '.mcpServers.newrelic.url == "https://mcp.newrelic.com/mcp/"' "${cfg}" > /dev/null ||
    fail "mcp-config: region us doesn't get New Relic's US server"
# The helper's output, run as Claude Code runs it, in a shell
helper="$(jq -r .mcpServers.newrelic.headersHelper "${cfg}")"
got="$(bash -c "${helper}")" || fail "newrelic-mcp-headers: failed with the key set"
jq -e --arg key "${NRKEY}" '. == {"api-key": $key}' <<< "${got}" > /dev/null ||
    fail "newrelic-mcp-headers: printed ${got//${NRKEY}/<key>}, not the api-key header"
NEW_RELIC_API_KEY='' bash -c "${helper}" > "${work}/out" 2> "${work}/err" &&
    fail "newrelic-mcp-headers: succeeded without the key"
[[ -s "${work}/out" ]] && fail "newrelic-mcp-headers: printed headers without the key"
# Both stacks: two servers
CLAUDE_AGENT_GRAFANA_URL=https://grafana.example.com GRAFANA_SERVICE_ACCOUNT_TOKEN=glsa_not-a-real-token \
    "${MCP}" "${cfg}" > /dev/null 2> "${work}/err"
jq -e '(.mcpServers | keys) == ["grafana", "newrelic"]' "${cfg}" > /dev/null ||
    fail "mcp-config: Grafana and New Relic don't give both servers: $(cat "${cfg}")"
# Misconfigured: a warning, no server, nothing written
for bad in "CLAUDE_AGENT_NEWRELIC_ACCOUNT_ID=12ab|isn't an account ID" "CLAUDE_AGENT_NEWRELIC_REGION=JP|isn't US or EU" \
    "NEW_RELIC_API_KEY=|NEW_RELIC_API_KEY isn't set"; do
    setting="${bad%%|*}"
    got="$(env "${setting}" "${MCP}" "${cfg}" 2> "${work}/err")" || fail "mcp-config: failed with ${setting}"
    [[ -z "${got}" && ! -e "${cfg}" ]] || fail "mcp-config: configured New Relic with ${setting}"
    grep -qF "${bad#*|}" "${work}/err" || fail "mcp-config: didn't warn ${bad#*|} with ${setting}"
done
got="$(CLAUDE_AGENT_NEWRELIC_ACCOUNT_ID='' "${MCP}" "${cfg}" 2> "${work}/err")" || fail "mcp-config: failed without an account"
[[ -z "${got}" && ! -e "${cfg}" && ! -s "${work}/err" ]] ||
    fail "mcp-config: configured or warned about New Relic without an account, it is optional"

echo "--- mcp-config's orchestrator server, issue #259"
# A stub orchestration server: answers POST /mcp with the status in $ORCH/status, as the server does without a token,
# 401, or an older one without the MCP server, 404. bin/ci-claude-orchestrator.sh runs it against the real server
ORCH="${work}/orchestrator"
mkdir -p "${ORCH}"
cat > "${work}/orchestrator.py" <<'PY'
import http.server, os, sys
d = sys.argv[1]
class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", "0")))
        with open(os.path.join(d, "log"), "a") as log:
            log.write(f"{self.path} {self.headers.get('Authorization', 'none')}\n")
        status = int(open(os.path.join(d, "status")).read()) if self.path == "/mcp" else 404
        self.send_response(status)
        self.send_header("Content-Length", "0")
        self.end_headers()
server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
open(os.path.join(d, "port"), "w").write(str(server.server_port))
server.serve_forever()
PY
python3 -I "${work}/orchestrator.py" "${ORCH}" &
orch_pid=$!
for _ in $(seq 50); do [[ -s "${ORCH}/port" ]] && break; sleep 0.1; done
ORCH_URL="http://127.0.0.1:$(cat "${ORCH}/port")/"
printf 'a-runner-token\n' > "${work}/runner-token"
echo 401 > "${ORCH}/status"
function orch_config() {
    env -u CLAUDE_AGENT_NEWRELIC_ACCOUNT_ID CLAUDE_AGENT_SESSION_STORE_URL="${ORCH_URL}" \
        CLAUDE_AGENT_SESSION_TOKEN_FILE="${work}/runner-token" "$@" "${MCP}" "${cfg}"
}
got="$(orch_config env 2> "${work}/err")" || fail "mcp-config: failed with the orchestration server"
[[ "${got}" == "${cfg}" ]] || fail "mcp-config: printed ${got} with the orchestration server, not the configuration's path"
jq -e --arg url "${ORCH_URL%/}/mcp" --arg helper "bash ${AGENT}/orchestrator-mcp-headers" '
    (.mcpServers | keys) == ["orchestrator"] and
    .mcpServers.orchestrator == {type: "http", url: $url, headersHelper: $helper}' "${cfg}" > /dev/null ||
    fail "mcp-config: unexpected orchestrator configuration: $(cat "${cfg}")"
grep -qF "a-runner-token" "${cfg}" && fail "mcp-config: wrote the runner's token to the configuration"
grep -q "Bearer" "${ORCH}/log" && fail "mcp-config: sent the token when it checked for the MCP server"
# The helper, run as Claude Code runs it, in a shell
helper="$(jq -r .mcpServers.orchestrator.headersHelper "${cfg}")"
got="$(CLAUDE_AGENT_SESSION_TOKEN_FILE="${work}/runner-token" bash -c "${helper}")" ||
    fail "orchestrator-mcp-headers: failed with the token file"
[[ "${got}" == '{"Authorization":"Bearer a-runner-token"}' ]] || fail "orchestrator-mcp-headers: printed ${got}"
for file in "" "${work}/no-such-token"; do
    CLAUDE_AGENT_SESSION_TOKEN_FILE="${file}" bash -c "${helper}" > "${work}/out" 2> /dev/null &&
        fail "orchestrator-mcp-headers: succeeded with the token file '${file}'"
    [[ -s "${work}/out" ]] && fail "orchestrator-mcp-headers: printed headers without a token"
done
# An older server, without the MCP server: none, a notice, not a warning
echo 404 > "${ORCH}/status"
got="$(orch_config env 2> "${work}/err")" || fail "mcp-config: failed with an older orchestration server"
[[ -z "${got}" && ! -e "${cfg}" ]] || fail "mcp-config: configured an orchestration server without an MCP server"
grep -q "::notice::.*has no MCP server" "${work}/err" || fail "mcp-config: didn't say the server has no MCP server"
echo 401 > "${ORCH}/status"
# Turned off, or no token file, or not an http(s) URL: none
got="$(orch_config env CLAUDE_AGENT_ORCHESTRATOR_MCP=false 2> "${work}/err")" || fail "mcp-config: failed turned off"
[[ -z "${got}" && ! -e "${cfg}" && ! -s "${work}/err" ]] || fail "mcp-config: configured the orchestrator turned off"
got="$(orch_config env CLAUDE_AGENT_SESSION_TOKEN_FILE= 2> "${work}/err")" || fail "mcp-config: failed without a token file"
[[ -z "${got}" && ! -e "${cfg}" ]] || fail "mcp-config: configured the orchestrator without a token file"
got="$(orch_config env CLAUDE_AGENT_SESSION_STORE_URL=not-a-url 2> "${work}/err")" || fail "mcp-config: failed with a bad URL"
[[ -z "${got}" && ! -e "${cfg}" ]] || fail "mcp-config: configured the orchestrator at not-a-url"
grep -q "isn't an http(s) URL" "${work}/err" || fail "mcp-config: didn't warn not-a-url isn't an http(s) URL"
# With New Relic too: both
got="$(env CLAUDE_AGENT_SESSION_STORE_URL="${ORCH_URL}" CLAUDE_AGENT_SESSION_TOKEN_FILE="${work}/runner-token" \
    "${MCP}" "${cfg}" 2> "${work}/err")" || fail "mcp-config: failed with New Relic and the orchestrator"
jq -e '(.mcpServers | keys) == ["newrelic", "orchestrator"]' "${cfg}" > /dev/null ||
    fail "mcp-config: New Relic and the orchestrator don't give both servers: $(cat "${cfg}")"
kill "${orch_pid}" 2> /dev/null || true

echo "--- observability-line"
"${MCP}" "${cfg}" > /dev/null
got="$(CLAUDE_AGENT_NEWRELIC_REGION=eu "${OBS}" "${cfg}")"
[[ "${got}" == "New Relic account 1234567, region EU, through the newrelic MCP server's tools and nr-query, with a read-only user's API key" ]] ||
    fail "observability-line: with New Relic: ${got}"
CLAUDE_AGENT_GRAFANA_URL=https://grafana.example.com "${MCP}" "${cfg}" > /dev/null 2>&1
got="$(CLAUDE_AGENT_GRAFANA_URL=https://grafana.example.com "${OBS}" "${cfg}")"
[[ "${got}" == "Grafana at https://grafana.example.com, through the grafana MCP server's read-only tools; New Relic account 1234567, region US,"* ]] ||
    fail "observability-line: with both: ${got}"
got="$(NEW_RELIC_API_KEY='' "${OBS}" '')"
[[ "${got}" == "none, "* ]] || fail "observability-line: without a configuration or key: ${got}"
got="$(CLAUDE_AGENT_NEWRELIC_REGION=JP "${OBS}" '')"
[[ "${got}" == "none, "* ]] || fail "observability-line: New Relic with region JP, which nr-query refuses: ${got}"
grep -qF -- "observability-line" "${AGENT}/action.yml" || fail "action.yml: doesn't use observability-line"
# shellcheck disable=SC2016 # the action's text, not expanded
grep -qF -- '"${GITHUB_ACTION_PATH}/nr-query" "${HOME}/.local/bin/nr-query"' "${AGENT}/action.yml" ||
    fail "action.yml: doesn't install nr-query"

echo "--- nr-query"
# A stub NerdGraph, Python's http.server: logs each request's API-Key header and body to $NG/log, answers from
# $NG/response, with the status in $NG/status
NRQ="${AGENT}/nr-query"
NG="${work}/nerdgraph"
mkdir -p "${NG}"
cat > "${work}/nerdgraph.py" <<'PY'
import http.server, json, os, sys
d = sys.argv[1]
class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        with open(os.path.join(d, "log"), "a") as log:
            log.write(json.dumps({"path": self.path, "key": self.headers.get("API-Key"),
                                  "type": self.headers.get("Content-Type"), "body": json.loads(body)}) + "\n")
        status = int(open(os.path.join(d, "status")).read())
        out = open(os.path.join(d, "response"), "rb").read()
        self.send_response(status)
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
open(os.path.join(d, "port"), "w").write(str(server.server_port))
server.serve_forever()
PY
python3 -I "${work}/nerdgraph.py" "${NG}" &
ng_pid=$!
for _ in $(seq 50); do [[ -s "${NG}/port" ]] && break; sleep 0.1; done
NR_QUERY_ENDPOINT="http://127.0.0.1:$(cat "${NG}/port")/graphql"
export NR_QUERY_ENDPOINT
echo 200 > "${NG}/status"
echo '{"data":{"actor":{"account":{"nrql":{"results":[{"facet":"voters","count":3}],"metadata":{"facets":["namespaceName"]}}}}}}' > "${NG}/response"
q="SELECT count(*) FROM Log WHERE level = 'error' AND message LIKE '%\"x\"%' SINCE 30 minutes ago FACET namespaceName"
got="$("${NRQ}" "${q}" 2> "${work}/err")" || fail "nr-query: failed: $(cat "${work}/err")"
jq -e '. == [{"facet": "voters", "count": 3}]' <<< "${got}" > /dev/null || fail "nr-query: printed ${got}, not the results"
jq -e --arg key "${NRKEY}" --arg q "${q}" '
    .path == "/graphql" and .key == $key and .type == "application/json" and
    .body.variables == {account: 1234567, nrql: $q, timeout: 30} and
    (.body.query | test("account\\(id: \\$account\\)") and test("nrql\\(query: \\$nrql"))' \
    <(tail -1 "${NG}/log") > /dev/null || fail "nr-query: unexpected request: $(tail -1 "${NG}/log" | sed "s/${NRKEY}/<key>/")"
got="$(echo "${q}" | "${NRQ}" --account 42 --timeout 60 --metadata - 2> "${work}/err")" || fail "nr-query: failed with -"
jq -e '.results[0].count == 3 and .metadata.facets == ["namespaceName"]' <<< "${got}" > /dev/null ||
    fail "nr-query --metadata: printed ${got}"
jq -e --arg q "${q}" '.body.variables == {account: 42, nrql: $q, timeout: 60}' <(tail -1 "${NG}/log") > /dev/null ||
    fail "nr-query: --account, --timeout or - weren't used: $(tail -1 "${NG}/log" | sed "s/${NRKEY}/<key>/")"
# NerdGraph's errors, one echoing the key: exit 1, errors on standard error, never the key
printf '{"errors":[{"message":"NRQL Syntax Error near %s"}],"data":null}' "${NRKEY}" > "${NG}/response"
rc=0; "${NRQ}" "SELECT" > "${work}/out" 2> "${work}/err" || rc=$?
[[ "${rc}" -eq 1 ]] || fail "nr-query: exit ${rc} on NerdGraph's errors, not 1"
grep -q "NRQL Syntax Error" "${work}/err" || fail "nr-query: didn't print NerdGraph's errors"
grep -qF "${NRKEY}" "${work}/out" "${work}/err" && fail "nr-query: printed the key"
echo 401 > "${NG}/status"
echo 'Unauthorized' > "${NG}/response"
rc=0; "${NRQ}" "SELECT 1" > "${work}/out" 2> "${work}/err" || rc=$?
if [[ "${rc}" -ne 1 ]] || ! grep -q "HTTP 401" "${work}/err"; then fail "nr-query: exit ${rc} on HTTP 401, or didn't say so"; fi
echo 200 > "${NG}/status"
# Usage errors: exit 2 and no request
lines="$(wc -l < "${NG}/log")"
for args in "" "--timeout 500 SELECT" "--account abc SELECT" "--bogus SELECT" "SELECT 1|SELECT 2" "   "; do
    rc=0
    if [[ "${args}" == *"|"* ]]; then "${NRQ}" "${args%|*}" "${args#*|}" > /dev/null 2>&1 || rc=$?
    elif [[ -z "${args}" ]]; then "${NRQ}" > /dev/null 2>&1 || rc=$?
    elif [[ "${args}" == "   " ]]; then "${NRQ}" "${args}" > /dev/null 2>&1 || rc=$?
    else read -ra a <<< "${args}"; "${NRQ}" "${a[@]}" > /dev/null 2>&1 || rc=$?
    fi
    [[ "${rc}" -eq 2 ]] || fail "nr-query: exit ${rc} with '${args}', not 2"
done
rc=0; NEW_RELIC_API_KEY='' "${NRQ}" "SELECT 1" > /dev/null 2> "${work}/err" || rc=$?
if [[ "${rc}" -ne 2 ]] || ! grep -q "NEW_RELIC_API_KEY isn't set" "${work}/err"; then fail "nr-query: exit ${rc} without the key"; fi
rc=0; CLAUDE_AGENT_NEWRELIC_ACCOUNT_ID='' "${NRQ}" "SELECT 1" > /dev/null 2>&1 || rc=$?
[[ "${rc}" -eq 2 ]] || fail "nr-query: exit ${rc} without an account"
rc=0; CLAUDE_AGENT_NEWRELIC_REGION=JP "${NRQ}" "SELECT 1" > /dev/null 2>&1 || rc=$?
[[ "${rc}" -eq 2 ]] || fail "nr-query: exit ${rc} with region JP"
[[ "$(wc -l < "${NG}/log")" -eq "${lines}" ]] || fail "nr-query: sent a request on a usage error"
# The key isn't on curl's command line: a stub curl records its arguments
mkdir -p "${work}/nrq-bin"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" > "%s/curl-args"\nprintf "{\\"data\\":{\\"actor\\":{\\"account\\":{\\"nrql\\":{\\"results\\":[]}}}}}\\n200"\n' "${work}" > "${work}/nrq-bin/curl"
chmod +x "${work}/nrq-bin/curl"
got="$(PATH="${work}/nrq-bin:${PATH}" "${NRQ}" "SELECT 1")" || fail "nr-query: failed with the stub curl"
[[ "${got}" == "[]" ]] || fail "nr-query: printed ${got} with the stub curl, not []"
grep -qF "${NRKEY}" "${work}/curl-args" && fail "nr-query: the key is on curl's command line"
unset NR_QUERY_ENDPOINT
kill "${ng_pid}" 2> /dev/null || true
rc=0; CLAUDE_AGENT_NEWRELIC_REGION=EU "${NRQ}" --help > /dev/null 2>&1 || rc=$?
[[ "${rc}" -eq 2 ]] || fail "nr-query: --help exit ${rc}, not 2"
for endpoint in https://api.eu.newrelic.com/graphql https://api.newrelic.com/graphql; do
    grep -qF "${endpoint}" "${NRQ}" || fail "nr-query: NerdGraph's endpoint ${endpoint} is missing"
done
unset CLAUDE_AGENT_NEWRELIC_ACCOUNT_ID NEW_RELIC_API_KEY CLAUDE_AGENT_NEWRELIC_MCP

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
# The claude-target secret not synced, e.g. Vault denies the namespace's role the paths: the files are missing, issue #88
got="$(ta TARGET_KUBECONFIG="${work}/ta/missing" AWS_SHARED_CREDENTIALS_FILE="${work}/ta/missing-credentials")"
[[ "${got}" == *"is missing or empty, e.g. the EKS cluster doesn't exist yet, or the runner's claude-target ExternalSecret hasn't synced"* ]] ||
    fail "target-access: a missing kubeconfig doesn't point at the ExternalSecret: ${got}"
[[ "${got}" == *"- AWS: none, AWS_SHARED_CREDENTIALS_FILE is set but ${work}/ta/missing-credentials is missing or empty"* ]] ||
    fail "target-access: missing credentials: ${got}"
got="$(TA_PATH="${work}/no-bin:/usr/bin:/bin" ta AWS_SHARED_CREDENTIALS_FILE="${work}/ta/credentials")"
# Only when the system directories have no aws, the image installs it in /usr/local/bin
if [[ ! -x /usr/bin/aws && ! -x /bin/aws ]]; then
    [[ "${got}" == *"- AWS: none, the runner image has no AWS CLI"* ]] || fail "target-access: without the AWS CLI: ${got}"
fi
rc=0; bash "${TA}" extra > /dev/null 2>&1 || rc=$?
[[ "${rc}" -eq 2 ]] || fail "target-access: exit ${rc} with an argument, not 2"
# shellcheck disable=SC2016 # the line in action.yml
grep -q 'echo "${target_access}"' "${AGENT}/action.yml" || fail "action.yml: This run doesn't have target-access's lines"

# The checks match Markdown and shell text literally, in single quotes
# shellcheck disable=SC2016
{
echo "--- select-model"
SELECT="${AGENT}/select-model"
MODELS_LIST="fable=claude-fable-5-2 opus=claude-opus-5-5, sonnet=claude-sonnet-5-5"
# select-model <event name> <event json> [models], prints its output
function sm() {
    echo "$2" > "${work}/sm-event.json"
    GITHUB_EVENT_NAME="$1" GITHUB_EVENT_PATH="${work}/sm-event.json" DEFAULT_MODEL=claude-opus-5-5 \
        MODELS="${3-${MODELS_LIST}}" bash "${SELECT}"
}
function comment_event() {
    jq -n --arg body "$1" --arg labels "${2:-}" '{action: "created", comment: {body: $body},
        issue: {labels: ($labels | split(",") | map(select(. != "") | {name: .}))}}'
}
got="$(sm issue_comment "$(comment_event "@claude fix it")")"
[[ "${got}" == $'model=claude-opus-5-5\nsource=the workflow\'s default\nnote=' ]] ||
    fail "select-model: without a /model line or label: ${got}"
got="$(sm issue_comment "$(comment_event $'Please fix it\r\n/model fable\r\nthanks')")"
[[ "${got}" == *"model=claude-fable-5-2"* && "${got}" == *'source=the `/model fable` line in the comment'* ]] ||
    fail "select-model: a /model line: ${got}"
got="$(sm issue_comment "$(comment_event "  /model SONNET  ")")"
[[ "${got}" == *"model=claude-sonnet-5-5"* ]] || fail "select-model: a /model name isn't case-insensitive: ${got}"
got="$(sm issue_comment "$(comment_event "/model claude-fable-5-2")")"
[[ "${got}" == *"model=claude-fable-5-2"* ]] || fail "select-model: a /model with the model id: ${got}"
got="$(sm issue_comment "$(comment_event "use /model fable in the text")")"
[[ "${got}" == *"model=claude-opus-5-5"* ]] || fail "select-model: a /model not on its own line was used: ${got}"
got="$(sm issue_comment "$(comment_event "fix it" "claude,model:sonnet")")"
[[ "${got}" == *"model=claude-sonnet-5-5"* && "${got}" == *'source=the `model:sonnet` label'* ]] ||
    fail "select-model: a model: label: ${got}"
got="$(sm issue_comment "$(comment_event "/model fable" "model:sonnet")")"
[[ "${got}" == *"model=claude-fable-5-2"* ]] || fail "select-model: the label won over the comment: ${got}"
got="$(sm issue_comment "$(comment_event '/model $(touch-me);x' "model:gpt")")"
[[ "${got}" == *"model=claude-opus-5-5"* && "${got}" == *"source=the workflow's default"* ]] ||
    fail "select-model: a model that isn't allowed wasn't ignored: ${got}"
[[ "${got}" == *'note=the `model:gpt` label isn'"'"'t one of the allowed models, fable, opus, sonnet'*'; `/model $(touch-me);x` isn'"'"'t one'* ]] ||
    fail "select-model: no note saying the label and comment were ignored: ${got}"
[[ "$(grep -c . <<< "${got}")" -eq 3 ]] || fail "select-model: more than three lines of output: ${got}"
got="$(sm issue_comment "$(comment_event "/model bogus" "model:sonnet")")"
[[ "${got}" == *"model=claude-sonnet-5-5"* && "${got}" == *"note="*"bogus"* ]] ||
    fail "select-model: an unknown /model didn't fall back to the label: ${got}"
got="$(sm issue_comment "$(comment_event "/model fable" "model:sonnet")" "")"
[[ "${got}" == *"model=claude-opus-5-5"* ]] || fail "select-model: chose a model with an empty allowlist: ${got}"
got="$(sm pull_request_review "$(jq -n '{action: "submitted", review: {body: "/model sonnet"}, pull_request: {labels: []}}')")"
[[ "${got}" == *"model=claude-sonnet-5-5"* && "${got}" == *"in the review"* ]] ||
    fail "select-model: a /model line in a review: ${got}"
got="$(sm pull_request_review_comment "$(jq -n '{action: "created", comment: {body: "nit"}, pull_request: {labels: [{name: "model:fable"}]}}')")"
[[ "${got}" == *"model=claude-fable-5-2"* ]] || fail "select-model: the pull request's model: label: ${got}"
got="$(sm issues "$(jq -n '{action: "opened", issue: {body: "Do it\n/model fable", labels: []}}')")"
[[ "${got}" == *"model=claude-fable-5-2"* && "${got}" == *"in the issue"* ]] ||
    fail "select-model: a /model line in a new issue's body: ${got}"
got="$(sm pull_request_review "$(jq -n '{action: "submitted", review: {body: "/model sonnet"}, sender: {login: "agent[bot]"},
    pull_request: {labels: [{name: "model:fable"}]}}')")"
[[ "${got}" == *"model=claude-fable-5-2"* ]] || fail "select-model: a bot's review picked the model: ${got}"
got="$(sm issues "$(jq -n '{action: "labeled", issue: {body: "/model fable", labels: [{name: "claude"}]}}')")"
[[ "${got}" == *"model=claude-opus-5-5"* ]] || fail "select-model: an issue body's /model applied to a later run: ${got}"
got="$(sm issue_comment "$(comment_event "x")" "bad fable=claude-fable-5-2" 2> "${work}/err")"
grep -q "ignoring 'bad'" "${work}/err" || fail "select-model: no warning for a models entry that isn't name=id"
rc=0; bash "${SELECT}" extra > /dev/null 2>&1 || rc=$?
[[ "${rc}" -eq 2 ]] || fail "select-model: exit ${rc} with an argument, not 2"
if command -v yq > /dev/null; then
    [[ "$(yq '.runs.steps[] | select(.id == "args") | .env.MODEL' "${AGENT}/action.yml")" == '${{ steps.model.outputs.model }}' ]] ||
        fail "action.yml: the Claude Code arguments don't use select-model's model"
    [[ "$(yq '[.runs.steps[].id] | (to_entries | map(select(.value == "model")) | .[0].key) < (to_entries | map(select(.value == "status")) | .[0].key)' "${AGENT}/action.yml")" == true ]] ||
        fail "action.yml: the model isn't chosen before the status comment is posted"
fi

echo "--- model-trailer"
repo="${work}/trailer-repo"
git init -q "${repo}"
git -C "${repo}" config user.email ci@example.com
git -C "${repo}" config user.name CI
install -m 755 "${AGENT}/model-trailer" "${repo}/.git/hooks/prepare-commit-msg"
git -C "${repo}" commit -q --allow-empty -m "Without a model"
[[ "$(git -C "${repo}" log -1 --format=%B)" != *Claude-Agent-Model* ]] ||
    fail "model-trailer: added a trailer without claude-agent.model"
git -C "${repo}" config claude-agent.model claude-fable-5-2
git -C "${repo}" commit -q --allow-empty -m "Change it" -m "Co-Authored-By: Claude <noreply@anthropic.com>"
[[ "$(git -C "${repo}" log -1 --format='%(trailers:key=Claude-Agent-Model,valueonly)')" == claude-fable-5-2* ]] ||
    fail "model-trailer: no Claude-Agent-Model trailer: $(git -C "${repo}" log -1 --format=%B)"
git -C "${repo}" commit -q --amend --no-edit --allow-empty
[[ "$(git -C "${repo}" log -1 --format=%B | grep -c '^Claude-Agent-Model:')" -eq 1 ]] ||
    fail "model-trailer: amending with the same model added another trailer"
git -C "${repo}" config claude-agent.model claude-sonnet-5-5
git -C "${repo}" commit -q --amend --no-edit --allow-empty
[[ "$(git -C "${repo}" log -1 --format='%(trailers:key=Claude-Agent-Model,valueonly,separator=%x2c)')" == "claude-fable-5-2,claude-sonnet-5-5" ]] ||
    fail "model-trailer: amending with another model didn't add it: $(git -C "${repo}" log -1 --format=%B)"

echo "--- reviewer-model"
REVIEWER_MODEL="${ACTIONS}/claude-reviewer/reviewer-model"
base="$(git -C "${repo}" rev-list --max-parents=0 HEAD)"
# reviewer-model <commit's models, separated by spaces> [fallbacks]: one commit on top of base with those trailers
function rm_with() {
    git -C "${repo}" reset -q --hard "${base}"
    git -C "${repo}" config --unset claude-agent.model || true
    local args=() m
    for m in $1; do args+=(--trailer "Claude-Agent-Model: ${m}"); done
    git -C "${repo}" commit -q --allow-empty -m "Work" "${args[@]}"
    (cd "${repo}" && MODEL=claude-sonnet-5-5 FALLBACK_MODELS="${2-claude-opus-5-5 claude-fable-5-2}" \
        bash "${REVIEWER_MODEL}" "${base}" HEAD)
}
got="$(rm_with "")"
[[ "${got}" == $'model=claude-sonnet-5-5\nagent-models=' ]] || fail "reviewer-model: without trailers: ${got}"
got="$(rm_with "claude-opus-5-5")"
[[ "${got}" == *"model=claude-sonnet-5-5"* && "${got}" == *"agent-models=claude-opus-5-5"* ]] ||
    fail "reviewer-model: the agent on Opus: ${got}"
got="$(rm_with "claude-sonnet-5-5")"
[[ "${got}" == *"model=claude-opus-5-5"* ]] || fail "reviewer-model: the agent on Sonnet didn't get Opus: ${got}"
got="$(rm_with "claude-sonnet-5-5 claude-opus-5-5")"
[[ "${got}" == *"model=claude-fable-5-2"* ]] || fail "reviewer-model: Sonnet and Opus commits didn't get Fable: ${got}"
got="$(rm_with "claude-sonnet-5-5 claude-opus-5-5 claude-fable-5-2" 2> "${work}/err")"
if [[ "${got}" != *"model=claude-sonnet-5-5"* ]] || ! grep -q "used every reviewer model" "${work}/err"; then
    fail "reviewer-model: every model used, no fallback to model with a warning: ${got}"
fi
got="$(rm_with "claude-sonnet-5-5" "" 2> /dev/null)"
[[ "${got}" == *"model=claude-sonnet-5-5"* ]] || fail "reviewer-model: with no fallbacks: ${got}"
got="$(cd "${repo}" && MODEL=claude-sonnet-5-5 bash "${REVIEWER_MODEL}" 0000000 HEAD 2> /dev/null)"
[[ "${got}" == *"model=claude-sonnet-5-5"* ]] || fail "reviewer-model: a base it can't read: ${got}"
if command -v yq > /dev/null; then
    grep -qF -- '--model ${{ steps.model.outputs.model }}' "${ACTIONS}/claude-reviewer/action.yml" ||
        fail "claude-reviewer action.yml: Run Claude doesn't use reviewer-model's model"
fi

# Issue #235: the model a /claude-review comment asked for, whoever wrote the commits
got="$(git -C "${repo}" reset -q --hard "${base}" && git -C "${repo}" commit -q --allow-empty -m Work \
    --trailer "Claude-Agent-Model: claude-opus-5-5" &&
    cd "${repo}" && MODEL=claude-sonnet-5-5 REQUESTED_MODEL=claude-opus-5-5 bash "${REVIEWER_MODEL}" "${base}" HEAD)"
[[ "${got}" == *"model=claude-opus-5-5"* ]] || fail "reviewer-model: didn't use the requested model: ${got}"
got="$(cd "${repo}" && MODEL=claude-sonnet-5-5 REQUESTED_MODEL='x y' bash "${REVIEWER_MODEL}" "${base}" HEAD 2> /dev/null)"
[[ "${got}" == *"model=claude-sonnet-5-5"* ]] || fail "reviewer-model: used a requested model that isn't an id: ${got}"

echo "--- claude-reviewer action.yml: the review file and the posted check, issue #235"
# A leading / in a Claude Code permission rule is relative to the project, // is absolute: /tmp/review.json was denied.
# Issue #239: Claude Code checks Write against Edit rules only, a Write(path) rule never matches
grep -qF 'Edit(//tmp/review.json)' <<< "$(grep -F -- '--allowedTools' "${ACTIONS}/claude-reviewer/action.yml")" ||
    fail "claude-reviewer action.yml: the reviewer can't write its review file, allow Edit(//tmp/review.json)"
grep -qE '(Edit|Write)\(/tmp/' "${ACTIONS}/claude-reviewer/action.yml" &&
    fail "claude-reviewer action.yml: Edit(/tmp/...) is relative to the project, use Edit(//tmp/...)"
for action in claude-reviewer claude-agent; do
    grep -qE '(Write|NotebookEdit|MultiEdit|Glob|Grep)\([^)*]' <<< "$(grep -E -- \
        '--(allowedTools|disallowedTools|allowed-tools|disallowed-tools)|disallowed=|allowed=' "${ACTIONS}/${action}/action.yml")" &&
        fail "${action} action.yml: Claude Code never matches a Write, NotebookEdit, Glob or Grep rule with a path, use Edit(path) or Read(path)"
done
if command -v yq > /dev/null; then
    [[ "$(yq -r '.runs.steps[-1].name' "${ACTIONS}/claude-reviewer/action.yml")" == "Check the review was posted" ]] ||
        fail "claude-reviewer action.yml: no check that the review was posted after Run Claude"
    # The authorise job runs review-request, and the review job shares the cancel job's concurrency group
    REVIEWER_WF="${ROOT_DIR}/.github/workflows/claude-reviewer.yaml"
    grep -q 'review-request' <<< "$(yq -r '.jobs.authorise.steps[] | select(.id == "check") | .run' "${REVIEWER_WF}")" ||
        fail "claude-reviewer.yaml: authorise doesn't run review-request"
    cancel_group="$(yq -r '.jobs.cancel.concurrency.group' "${REVIEWER_WF}")"
    review_group="$(yq -r '.jobs.review.concurrency.group' "${REVIEWER_WF}")"
    [[ "${review_group}" == "${cancel_group%\}\}}"* && "$(yq -r '.jobs.cancel.concurrency.cancel-in-progress' "${REVIEWER_WF}")" == true ]] ||
        fail "claude-reviewer.yaml: an approval doesn't cancel the review, the groups are ${cancel_group} and ${review_group}"
    grep -qF "github.event.review.state == 'approved'" <<< "$(yq -r '.jobs.cancel.if' "${REVIEWER_WF}")" ||
        fail "claude-reviewer.yaml: the cancel job doesn't run on approvals"
    grep -qF "!startsWith(github.event.comment.body, '/claude-review')" \
        <<< "$(yq -r '.jobs.authorise.if' "${ROOT_DIR}/.github/workflows/claude-agent.yaml")" ||
        fail "claude-agent.yaml: a /claude-review comment starts the agent"
    [[ "$(yq -r '.on | keys | .[]' "${ROOT_DIR}/.github/workflows/claude-review.yaml" | sort | tr '\n' ' ')" == \
        "issue_comment pull_request pull_request_review " ]] ||
        fail "claude-review.yaml: doesn't trigger on pull requests, approvals and /claude-review comments"
fi

echo "--- permission-denials, issue #239"
DENIALS="${ACTIONS}/claude-reviewer/permission-denials"
cat > "${work}/exec.json" <<'EXEC'
[{"type": "system", "subtype": "init"},
 {"type": "assistant", "message": {"content": []}},
 {"type": "result", "subtype": "success", "num_turns": 5, "permission_denials": [
   {"tool_name": "Write", "tool_use_id": "t1", "tool_input": {"file_path": "/tmp/review.json", "content": "SECRET review text"}},
   {"tool_name": "Bash", "tool_use_id": "t2", "tool_input": {"command": "  cat > /tmp/review.json <<'EOF'\nSECRET review text\nEOF"}},
   {"tool_name": "Bash", "tool_use_id": "t3", "tool_input": {"command": "submit-review 61 /tmp/review.json"}},
   {"tool_name": "Bash", "tool_use_id": "t5", "tool_input": {"command": "jq\nSECRET"}},
   {"tool_name": "WebFetch", "tool_use_id": "t4", "tool_input": {"url": "https://example.com/?q=SECRET"}}]}]
EXEC
got="$(bash "${DENIALS}" "${work}/exec.json")"
want=$'Write: /tmp/review.json\nBash: cat\nBash: submit-review 61\nBash: jq\nWebFetch'
[[ "${got}" == "${want}" ]] || fail "permission-denials: got ${got@Q}, want ${want@Q}"
[[ "${got}" == *SECRET* ]] && fail "permission-denials: printed a denied call's input"
echo '[{"type": "result", "subtype": "success", "permission_denials": []}]' > "${work}/exec.json"
[[ -z "$(bash "${DENIALS}" "${work}/exec.json")" ]] || fail "permission-denials: printed something with no denials"
echo '[{"type": "result", "subtype": "success"}]' > "${work}/exec.json"
[[ -z "$(bash "${DENIALS}" "${work}/exec.json")" ]] || fail "permission-denials: printed something without permission_denials"
[[ "$(bash "${DENIALS}" "${work}/missing.json")" == unknown ]] || fail "permission-denials: a missing file isn't unknown"
echo 'not json' > "${work}/exec.json"
[[ "$(bash "${DENIALS}" "${work}/exec.json")" == unknown ]] || fail "permission-denials: a file that isn't JSON isn't unknown"
bash "${DENIALS}" > /dev/null 2>&1 && fail "permission-denials: ran without its argument"
if command -v yq > /dev/null; then
    grep -qF 'permission-denials' <<< "$(yq -r '.runs.steps[] | select(.id == "denials") | .run' "${ACTIONS}/claude-reviewer/action.yml")" ||
        fail "claude-reviewer action.yml: no step runs permission-denials"
    [[ "$(yq -r '.runs.steps[] | select(.id == "claude") | .with.restrict_untrusted_prs' "${ACTIONS}/claude-reviewer/action.yml")" == true ]] ||
        fail "claude-reviewer action.yml: Run Claude doesn't keep restrict_untrusted_prs on, the reviewer needs no build commands"
fi

echo "--- review-request"
# A stub gh answering by the API path: the actor's permission, the pull request, its reviews and comments
REQUEST="${ACTIONS}/claude-reviewer/review-request"
mkdir -p "${work}/rr-bin"
cat > "${work}/rr-bin/gh" <<'RRSTUB'
#!/usr/bin/env bash
set -euo pipefail
filter=.
args=("$@")
for i in "${!args[@]}"; do [[ "${args[i]}" == --jq ]] && filter="${args[i + 1]}"; done
case "$*" in
    *collaborators/*/permission*) file=permission ;;
    *pulls/5/reviews*) file=reviews ;;
    *issues/5/comments*) file=comments ;;
    *pulls/5*) file=pull ;;
    *) exit 1 ;;
esac
[[ -f "${RRSTUB}/${file}" ]] || exit 1
jq -r "${filter}" "${RRSTUB}/${file}"
RRSTUB
chmod +x "${work}/rr-bin/gh"
RRSTUB="${work}/rr-stub"
# rr <event> <actor> <permission> <comment> [reviews json] [comments json] [head repository] [state]: review-request's output
function rr() {
    rm -rf "${RRSTUB}"
    mkdir -p "${RRSTUB}"
    jq -n --arg p "$3" '{permission: $p}' > "${RRSTUB}/permission"
    jq -n --arg r "${7:-example/repository}" --arg s "${8:-open}" \
        '{state: $s, head: {sha: "head1", repo: {full_name: $r}}, base: {sha: "base1"}}' > "${RRSTUB}/pull"
    echo "${5:-[]}" > "${RRSTUB}/reviews"
    echo "${6:-[]}" > "${RRSTUB}/comments"
    : > "${work}/rr.out"
    env -i PATH="${work}/rr-bin:${PATH}" RRSTUB="${RRSTUB}" GH_TOKEN=t GITHUB_REPOSITORY=example/repository \
        GITHUB_OUTPUT="${work}/rr.out" EVENT="$1" ACTOR="$2" AGENT_BOT='agent[bot]' PR=5 COMMENT_BODY="${4//\\n/$'\n'}" \
        MAX_ROUNDS=2 MODELS="opus=claude-opus-5-5 sonnet=claude-sonnet-5-5" bash "${REQUEST}" > /dev/null 2>&1 ||
        { echo "failed"; return; }
    tr '\n' ' ' < "${work}/rr.out"
}
approved='[{"user": {"login": "alice", "type": "User"}, "state": "APPROVED", "commit_id": "head1", "body": ""}]'
stale='[{"user": {"login": "alice", "type": "User"}, "state": "APPROVED", "commit_id": "old0", "body": ""}]'
commented='[{"user": {"login": "alice", "type": "User"}, "state": "APPROVED", "commit_id": "head1", "body": ""}, {"user": {"login": "alice", "type": "User"}, "state": "COMMENTED", "commit_id": "head1", "body": "nit"}]'
rounds='[{"body": "<!-- claude-reviewer -->\nOne"}, {"body": "<!-- claude-reviewer -->\nTwo"}]'
while IFS='|' read -r name want event actor permission body reviews comments head_repo state; do
    got="$(rr "${event}" "${actor}" "${permission}" "${body}" "${reviews:-[]}" "${comments:-[]}" "${head_repo}" "${state}")"
    [[ "${got}" == *"${want}"* ]] || fail "review-request: ${name}: ${got}, not ${want}"
done <<CASES
a push by the agent|allowed=true head-sha=head1 base-sha=base1 requested-model= model-error=|pull_request|agent[bot]|||
a push by a writer|allowed=true|pull_request|human|write||
a push by a reader|allowed=false|pull_request|human|read||
a push to an approved head|allowed=false|pull_request|agent[bot]|||${approved}
a push after an older approval|allowed=true|pull_request|agent[bot]|||${stale}
an approval then a comment review|allowed=false|pull_request|agent[bot]|||${commented}
a push over the round limit|allowed=false|pull_request|agent[bot]|||[]|${rounds}
a fork|allowed=false|pull_request|human|write|||[]|[]|someone/fork
a closed pull request|allowed=false|pull_request|human|write|||[]|[]|example/repository|closed
/claude-review by a writer|allowed=true head-sha=head1 base-sha=base1 requested-model= model-error=|issue_comment|human|write|/claude-review
/claude-review on an approved head|allowed=true|issue_comment|human|write|/claude-review|${approved}
/claude-review by a human over the round limit|allowed=true|issue_comment|human|admin|/claude-review|[]|${rounds}
/claude-review by the agent over the round limit|allowed=false|issue_comment|agent[bot]||/claude-review|[]|${rounds}
/claude-review by a reader|allowed=false|issue_comment|human|read|/claude-review
/claude-review opus|requested-model=claude-opus-5-5 model-error=|issue_comment|human|write|/claude-review opus
/claude-review Sonnet|requested-model=claude-sonnet-5-5 |issue_comment|human|write|/claude-review Sonnet
/claude-review with a model id|requested-model=claude-haiku-5-5 |issue_comment|human|write|/claude-review claude-haiku-5-5
/claude-review with more lines|requested-model=claude-opus-5-5 |issue_comment|human|write|/claude-review opus\\nLook at the workflow
/claude-review with an unknown model|allowed=true head-sha=head1 base-sha=base1 requested-model= model-error=\`gpt\` isn't a model|issue_comment|human|write|/claude-review gpt
/claude-review with words after the model|allowed=false|issue_comment|human|write|/claude-review opus please
/claude-reviewer|allowed=false|issue_comment|human|write|/claude-reviewer
a quoted /claude-review|allowed=false|issue_comment|human|write|I ran /claude-review
CASES

echo "--- submit-review: the reviewer's model"
reset_stub
echo '{"headRefOid": "abcdef0123456789"}' > "${STUB}/pr_view"
echo '{"summary": "Looks right", "actionable": false}' > "${work}/review.json"
CLAUDE_REVIEWER_MODEL=claude-opus-5-5 bash "${ACTIONS}/claude-reviewer/submit-review" 5 "${work}/review.json" > /dev/null ||
    fail "submit-review: a clean review failed"
grep -qF '**Claude review of abcdef0 by `claude-opus-5-5`:** Looks right' "${work}/review.json.body" ||
    fail "submit-review: the review doesn't name the reviewer's model: $(cat "${work}/review.json.body")"
logged "gh pr comment 5 --repo example/repository --body-file" || fail "submit-review: a clean review wasn't a comment"
# Issue #235: it records that the review was posted, the action fails a run that posted nothing
reset_stub
echo '{"headRefOid": "abcdef0123456789"}' > "${STUB}/pr_view"
echo '{"summary": "A bug", "actionable": true, "comments": [{"path": "a.sh", "line": 3, "body": "Quote it"}]}' > "${work}/review.json"
rm -f "${work}/posted"
CLAUDE_REVIEW_POSTED_FILE="${work}/posted" bash "${ACTIONS}/claude-reviewer/submit-review" 5 "${work}/review.json" > /dev/null ||
    fail "submit-review: a review with findings failed"
[[ -f "${work}/posted" ]] || fail "submit-review: didn't record that it posted the review"
logged "repos/example/repository/pulls/5/reviews" || fail "submit-review: findings weren't a review"
rm -f "${work}/posted"
touch "${STUB}/api_fails"
CLAUDE_REVIEW_POSTED_FILE="${work}/posted" bash "${ACTIONS}/claude-reviewer/submit-review" 5 "${work}/review.json" > /dev/null 2>&1 &&
    fail "submit-review: succeeded when the review couldn't be posted"
[[ -f "${work}/posted" ]] && fail "submit-review: recorded a review it couldn't post"

echo "--- agent-status: the model"
export CLAUDE_AGENT_NUMBER=60 CLAUDE_AGENT_BOT='agent[bot]' CLAUDE_AGENT_STATE_DIR="${work}/state" \
    GITHUB_EVENT_NAME=issue_comment GITHUB_EVENT_PATH="${work}/event.json"
reset_stub
echo '{"id": 99}' > "${STUB}/api"
CLAUDE_AGENT_MODEL=claude-fable-5-2 CLAUDE_AGENT_MODEL_SOURCE='the `/model fable` line in the comment' \
    CLAUDE_AGENT_MODEL_NOTE='the `model:gpt` label isn'"'"'t allowed' "${STATUS}" start > /dev/null ||
    fail "agent-status: start with a model failed"
grep -qF 'Model: `claude-fable-5-2`, from the `/model fable` line in the comment.' \
    "${CLAUDE_AGENT_STATE_DIR}/status-start.md" || fail "agent-status: the status comment doesn't give the model"
grep -qF 'model:gpt' "${CLAUDE_AGENT_STATE_DIR}/status-start.md" ||
    fail "agent-status: the status comment doesn't say a model was ignored"
}

echo "--- agent-session"
# Issue #116: the session is sent to the cluster's session store after a run, fetched and resumed by the next, a pull
# request falling back to the issues it closes, and a session it can't fetch or use is ignored, never failing the run.
# A stub store, Python's http.server: GET and PUT /v1/sessions/<owner>/<repo>/<number>, the token in $STORE/token,
# sessions in $STORE/<owner>/<repo>/<number>.gz and .id, every request logged to $STORE/log
SESSION="${AGENT}/agent-session"
STORE="${work}/store"
mkdir -p "${STORE}"
cat > "${work}/session-store.py" <<'PY'
import http.server, os, re, sys
store = sys.argv[1]
class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def target(self):
        with open(os.path.join(store, "log"), "a") as log:
            log.write("%s %s %s\n" % (self.command, self.path, self.headers.get("Authorization", "")))
        with open(os.path.join(store, "token")) as token:
            if self.headers.get("Authorization") != "Bearer " + token.read().strip():
                self.send_response(403); self.end_headers(); return None
        status = os.path.join(store, "status")
        if os.path.exists(status):
            self.send_response(int(open(status).read())); self.end_headers(); return None
        m = re.fullmatch(r"/v1/sessions/([\w.-]+)/([\w.-]+)/(\d+)", self.path)
        if not m:
            self.send_response(400); self.end_headers(); return None
        return os.path.join(store, *m.groups())
    def do_GET(self):
        path = self.target()
        if path is None:
            return
        if not os.path.exists(path + ".gz"):
            self.send_response(404); self.end_headers(); return
        body = open(path + ".gz", "rb").read()
        self.send_response(200)
        self.send_header("Claude-Session-Id", open(path + ".id").read().strip())
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_PUT(self):
        path = self.target()
        if path is None:
            return
        os.makedirs(os.path.dirname(path), exist_ok=True)
        open(path + ".gz", "wb").write(self.rfile.read(int(self.headers["Content-Length"])))
        open(path + ".id", "w").write(self.headers.get("Claude-Session-Id", ""))
        open(path + ".run", "w").write(self.headers.get("Claude-Agent-Run-Id", ""))
        self.send_response(204); self.end_headers()
server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
open(os.path.join(store, "port"), "w").write(str(server.server_port))
server.serve_forever()
PY
echo the-runner-token > "${STORE}/token"
python3 -I "${work}/session-store.py" "${STORE}" &
store_pid=$!
for _ in $(seq 50); do [[ -s "${STORE}/port" ]] && break; sleep 0.1; done
STORE_URL="http://127.0.0.1:$(cat "${STORE}/port")"
sid=0123abcd-4567-89ab-cdef-0123456789ab
ws="${work}/session ws/repo"
mkdir -p "${ws}" "${work}/home1" "${work}/home2"
slug="$(cd "${ws}" && pwd -P | sed 's/[^A-Za-z0-9]/-/g')"
mkdir -p "${work}/home1/.claude/projects/${slug}"
printf '{"type":"user","sessionId":"%s","message":{"content":"ISSUE-TEXT"}}\n{"type":"assistant","sessionId":"%s"}\n' \
    "${sid}" "${sid}" > "${work}/home1/.claude/projects/${slug}/${sid}.jsonl"
printf '[{"type":"system","session_id":"%s"},{"type":"result","session_id":"%s"}]\n' "${sid}" "${sid}" > "${work}/exec.json"
printf 'the-runner-token\n' > "${work}/session-token"
# as <home> <command...>: agent-session with that home, the workspace, issue 12 of example/repository and the store
function as() {
    local home="$1"
    shift
    HOME="${work}/${home}" CLAUDE_AGENT_WORKSPACE="${ws}" CLAUDE_AGENT_NUMBER="${NUMBER:-12}" GITHUB_RUN_ID=7 \
        GITHUB_REPOSITORY=example/repository CLAUDE_AGENT_SESSION_STORE_URL="${URL-${STORE_URL}}" \
        CLAUDE_AGENT_SESSION_TOKEN_FILE="${TOKEN_FILE-${work}/session-token}" "$@"
}

got="$(as home1 "${SESSION}" save "${work}/missing.json" 2> /dev/null)"
[[ "${got}" == saved=false ]] || fail "agent-session: saved without an execution file: ${got}"
got="$(CLAUDE_AGENT_SESSION_MAX_MB=0 as home1 "${SESSION}" save "${work}/exec.json" 2> /dev/null)"
[[ "${got}" == saved=false ]] || fail "agent-session: saved a session larger than CLAUDE_AGENT_SESSION_MAX_MB: ${got}"
got="$(URL='' as home1 "${SESSION}" save "${work}/exec.json" 2> /dev/null)" || fail "agent-session: save failed without a store"
[[ "${got}" == saved=false ]] || fail "agent-session: saved without a store: ${got}"
got="$(TOKEN_FILE="${work}/no-token" as home1 "${SESSION}" save "${work}/exec.json" 2> /dev/null)" ||
    fail "agent-session: save failed without a token"
[[ "${got}" == saved=false ]] || fail "agent-session: saved without a token: ${got}"
echo 403 > "${STORE}/status"
got="$(as home1 "${SESSION}" save "${work}/exec.json" 2> /dev/null)" || fail "agent-session: save failed when the store refused"
[[ "${got}" == saved=false ]] || fail "agent-session: said it saved when the store refused: ${got}"
rm -f "${STORE}/status"
got="$(as home1 "${SESSION}" save "${work}/exec.json" 2> /dev/null)" || fail "agent-session: save failed"
[[ "${got}" == saved=true ]] || fail "agent-session: didn't save the session: ${got}"
[[ "$(cat "${STORE}/example/repository/12.id") $(cat "${STORE}/example/repository/12.run")" == "${sid} 7" ]] ||
    fail "agent-session: the store didn't get the session's and run's ids"
cmp -s <(gzip -dc < "${STORE}/example/repository/12.gz") "${work}/home1/.claude/projects/${slug}/${sid}.jsonl" ||
    fail "agent-session: the store didn't get the session"
grep -q "^PUT /v1/sessions/example/repository/12 Bearer the-runner-token$" "${STORE}/log" ||
    fail "agent-session: didn't PUT the session with the runner's token: $(tail -1 "${STORE}/log")"

reset_stub
got="$(as home2 "${SESSION}" restore 2> /dev/null)" || fail "agent-session: restore failed"
[[ "${got}" == $'session-id='"${sid}"$'\nfrom=12' ]] || fail "agent-session: restore printed ${got}"
cmp -s "${work}/home1/.claude/projects/${slug}/${sid}.jsonl" "${work}/home2/.claude/projects/${slug}/${sid}.jsonl" ||
    fail "agent-session: the restored session isn't the saved one, where Claude Code looks for it"
logged "gh pr view" && fail "agent-session: looked up closing issues for an issue"
# A pull request without a session of its own resumes the first of the issues it closes with one
reset_stub
echo '{"closingIssuesReferences": [{"number": 9}, {"number": 12}]}' > "${STUB}/pr_view"
rm -rf "${work}/home2"
: > "${STORE}/log"
got="$(NUMBER=30 CLAUDE_AGENT_IS_PR=true as home2 "${SESSION}" restore 2> /dev/null)" ||
    fail "agent-session: restore failed on a pull request"
[[ "${got}" == $'session-id='"${sid}"$'\nfrom=12' ]] ||
    fail "agent-session: a pull request doesn't fall back to the issues it closes: ${got}"
[[ "$(cut -d' ' -f1,2 "${STORE}/log" | paste -sd,)" == "GET /v1/sessions/example/repository/30,GET /v1/sessions/example/repository/9,GET /v1/sessions/example/repository/12" ]] ||
    fail "agent-session: a pull request's restore asked for $(cut -d' ' -f2 "${STORE}/log" | paste -sd' ')"
# restore_none <description> <command...>: agent-session restore must print no session and succeed
function restore_none() {
    local what="$1" out
    shift
    rm -rf "${work}/home3"
    out="$("$@" 2> /dev/null)" || { fail "agent-session: restore failed with ${what}"; return; }
    [[ "${out}" == $'session-id=\nfrom=' ]] || fail "agent-session: restore with ${what}: ${out}"
    if [[ -n "$(find "${work}/home3" -name '*.jsonl' 2> /dev/null)" ]]; then
        fail "agent-session: installed a session with ${what}"
    fi
}
reset_stub
touch "${STUB}/pr_view_fails"
NUMBER=31 CLAUDE_AGENT_IS_PR=true restore_none "a pull request whose closing issues can't be read" as home3 "${SESSION}" restore
NUMBER=13 restore_none "no session for the issue" as home3 "${SESSION}" restore
URL='' restore_none "no store" as home3 "${SESSION}" restore
URL='file:///etc/passwd' restore_none "a store URL that isn't http" as home3 "${SESSION}" restore
TOKEN_FILE='' restore_none "no token" as home3 "${SESSION}" restore
URL="http://127.0.0.1:1" restore_none "a store that doesn't answer" as home3 "${SESSION}" restore
echo wrong > "${work}/wrong-token"
TOKEN_FILE="${work}/wrong-token" restore_none "a token the store refuses" as home3 "${SESSION}" restore
echo 500 > "${STORE}/status"
restore_none "a store error" as home3 "${SESSION}" restore
rm -f "${STORE}/status"
cp "${STORE}/example/repository/12.gz" "${STORE}/example/repository/12.gz.orig"
echo '../../etc/passwd' > "${STORE}/example/repository/12.id"
restore_none "a session id that isn't one" as home3 "${SESSION}" restore
echo ffffffff-4567-89ab-cdef-0123456789ab > "${STORE}/example/repository/12.id"
restore_none "another session's id" as home3 "${SESSION}" restore
echo "${sid}" > "${STORE}/example/repository/12.id"
head -c 300 /dev/urandom > "${STORE}/example/repository/12.gz"
restore_none "a corrupt session" as home3 "${SESSION}" restore
echo 'not json' | gzip -c > "${STORE}/example/repository/12.gz"
restore_none "a session that isn't JSON" as home3 "${SESSION}" restore
mv "${STORE}/example/repository/12.gz.orig" "${STORE}/example/repository/12.gz"
CLAUDE_AGENT_SESSION_MAX_MB=0 restore_none "a session larger than the limit" as home3 "${SESSION}" restore
if grep -vqE ' Bearer (the-runner-token|wrong)$' "${STORE}/log"; then
    fail "agent-session: sent the store something other than the runner's token"
fi
kill "${store_pid}" 2> /dev/null || true
wait "${store_pid}" 2> /dev/null || true
rc=0; as home1 "${SESSION}" restore extra > /dev/null 2>&1 || rc=$?
[[ "${rc}" -eq 2 ]] || fail "agent-session: exit ${rc} for restore with an argument, not 2"
rc=0; as home1 "${SESSION}" save > /dev/null 2>&1 || rc=$?
[[ "${rc}" -eq 2 ]] || fail "agent-session: exit ${rc} for save without an execution file, not 2"
rc=0; CLAUDE_AGENT_NUMBER=x "${SESSION}" restore > /dev/null 2>&1 || rc=$?
[[ "${rc}" -eq 2 ]] || fail "agent-session: exit ${rc} for a number that isn't one, not 2"
# The token is never in curl's arguments, where other processes can read it
grep -q 'Bearer \$' "${SESSION}" && fail "agent-session: puts the token in curl's arguments"

if command -v yq > /dev/null; then
    # session_args <session id>: the prompt step's prompt and Claude Code arguments for a comment on labelled issue 7
    function session_args() {
        : > "${work}/args.out"
        env -i PATH="${PATH}" HOME="${work}" GITHUB_EVENT_NAME=issue_comment GITHUB_EVENT_PATH="${work}/opened.json" \
            GITHUB_OUTPUT="${work}/args.out" GITHUB_REPOSITORY=example/repository AUTO_RESPOND=false \
            TRIGGER=@claude LABEL=claude BRANCH_PREFIX=claude/ MAX_TURNS=10 ISSUE_NUMBER=7 ISSUE_TITLE="Alert" \
            ISSUE_LABELS=claude COMMENT_BODY="Please" SENDER=human AGENT_BOT="agent[bot]" ISSUE_IS_PR=false \
            SESSION_ID="$1" SESSION_FROM=5 bash "${work}/args.sh" > /dev/null || return 1
        cat "${work}/args.out"
    }
    got="$(session_args "${sid}")" || fail "action.yml: the prompt step failed with a session"
    [[ "${got}" == *"--resume ${sid}"* ]] || fail "action.yml: a restored session isn't resumed"
    [[ "${got}" == *"prompt<<CLAUDE_AGENT_EOF"$'\n'"This run resumes your conversation from your last run on #5"*"A new comment has been added to issue #7"* ]] ||
        fail "action.yml: a resumed run's prompt doesn't say the runner is new"
    got="$(session_args "")" || fail "action.yml: the prompt step failed without a session"
    [[ "${got}" == *"--resume"* || "${got}" == *"resumes your conversation"* ]] &&
        fail "action.yml: resumes without a session"
    got="$(session_args "x --dangerous")" || fail "action.yml: the prompt step failed with a bad session id"
    [[ "${got}" == *"--resume"* ]] && fail "action.yml: passed a session id that isn't one to Claude Code"
    # The order: the session is put in place before Claude runs and the policy is written, saved after
    order="$(yq -r '[.runs.steps[].id // ""] | join(" ")' "${AGENT}/action.yml")"
    [[ " ${order} " =~ \ session\ +policy\ .*\ args\ .*\ claude\ .*\ save-session\  ]] ||
        fail "action.yml: the session steps are out of order: ${order}"
    [[ "$(yq -r '[.runs.steps[] | select(.name | test("session")) | .["continue-on-error"]] | all' "${AGENT}/action.yml")" == true ]] ||
        fail "action.yml: a session step can fail the run"
    # Sessions stay in the cluster: no step caches them in GitHub, and no session step gets the App's private key
    grep -qE 'actions/cache|upload-artifact' "${AGENT}/action.yml" && fail "action.yml: sessions are kept in GitHub"
    [[ "$(yq -r '[.runs.steps[] | select(.name | test("session")) | .env // {} | to_entries[] | select(.value | test("app-private-key"))] | length' "${AGENT}/action.yml")" == 0 ]] ||
        fail "action.yml: a session step gets the App's private key"
    # The Claude reviewer starts each review afresh, with only the pull request
    grep -rqE 'agent-session|--resume|--continue' "${ROOT_DIR}/.github/actions/claude-reviewer" "${ROOT_DIR}/.github/workflows/claude-reviewer.yaml" &&
        fail "claude-reviewer: resumes a session"
    # shellcheck disable=SC2016 # the literal expression in claude-agent.yaml
    grep -qF 'resume-sessions: ${{ inputs.resume-sessions }}' "${ROOT_DIR}/.github/workflows/claude-agent.yaml" ||
        fail "claude-agent.yaml: doesn't pass resume-sessions to the action"
fi

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "Claude actions checks passed"
