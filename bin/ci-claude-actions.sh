#!/usr/bin/env bash

# Checks the Claude actions' scripts, .github/actions/*/: shellcheck on every bash script, then tests the Claude
# agent's scripts with a stub gh, which logs its calls and answers from files: raise-issue, which labels the issues it
# raises with the agent's label, and watch-merge-runs, which watches a merge's workflow runs and raises an issue when
# one fails. Tests mcp-config, which writes the agent's MCP configuration, and starts the image's mcp-grafana with it to
# check it lists the query tools and no write tools. Needs jq, installs shellcheck and mcp-grafana with bin/ci-tools.sh.
# Usage: bin/ci-claude-actions.sh
# Version: 2.1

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
next="$(find "${STUB}" -maxdepth 1 -name "${key}.*" -printf '%f\n' | sort -t. -k2 -n | head -1)"
if [[ -n "${next}" ]]; then
    cat "${STUB}/${next}"
    [[ "$(find "${STUB}" -maxdepth 1 -name "${key}.*" | wc -l)" -gt 1 ]] && rm "${STUB}/${next}"
    exit 0
fi
case "${key}" in
    issue_create) echo "https://github.com/example/repository/issues/42" ;;
    issue_comment | issue_edit | label_create | pr_comment) ;;
    *) if [[ -f "${STUB}/${key}" ]]; then cat "${STUB}/${key}"; fi ;;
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

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "Claude actions checks passed"
