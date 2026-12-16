#!/usr/bin/env bash

# Tests the Claude monitor's alert webhook end to end: runs the monitor's binary against a stub GitHub API,
# bin/test/github-stub.py, posts Alertmanager notifications to it, and checks the issues it raised:
# - a firing critical group raises one issue, for the agent and a human, with the cluster's marker
# - the same group sent again, Alertmanager's repeat_interval, comments on that issue rather than raising another
# - the Watchdog alert and an info alert raise nothing
# - the group resolved comments on the issue and closes it
# - a request without the webhook's token is refused
# Needs python3, curl, jq and openssl.
# Usage: bin/test/claude-monitor-webhook-test.sh <claude-monitor binary>
# Version: 1.0

set -euo pipefail

MONITOR="${1:?usage: ${0} <claude-monitor binary>}"
TEST_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"

work="$(mktemp -d)"
pids=()
function cleanup() {
    for pid in "${pids[@]}"; do
        kill "${pid}" 2>/dev/null || true
    done
    rm -rf "${work}"
}
trap cleanup EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

# The stub GitHub API, on a free port
python3 "${TEST_DIR}/github-stub.py" "${work}/github-port" &
pids+=("$!")
for _ in $(seq 50); do
    [[ -s "${work}/github-port" ]] && break
    sleep 0.1
done
github="http://127.0.0.1:$(cat "${work}/github-port")"

# The monitor, on another free port, with a throwaway App key and webhook token
port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
openssl genrsa -out "${work}/key.pem" 2048 2>/dev/null
cat > "${work}/config.yaml" <<CONFIG
clusterName: e2e
configRepo: example/config
listen: 127.0.0.1:${port}
github:
  apiURL: ${github}
  appID: "1"
  privateKeyFile: ${work}/key.pem
CONFIG
ALERTS_TOKEN=e2e-token "${MONITOR}" -config "${work}/config.yaml" 2> "${work}/monitor.log" &
pids+=("$!")
monitor="http://127.0.0.1:${port}"
for _ in $(seq 50); do
    curl --noproxy '*' -fsS -o /dev/null "${monitor}/healthz" 2>/dev/null && break
    sleep 0.1
done

# post <body> [<token>], prints the HTTP status
function post() {
    curl --noproxy '*' -sS -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer ${2:-e2e-token}" \
        -H 'Content-Type: application/json' --data "$1" "${monitor}/alerts"
}
function state() {
    curl --noproxy '*' -fsS "${github}/_state" | jq -r "$1"
}
# group <status> <alertname> <severity>, an Alertmanager notification for a group of one alert
function group() {
    jq -cn --arg status "$1" --arg name "$2" --arg severity "$3" '{
        receiver: "claude-monitor", status: $status, groupKey: ("{}:{alertname=\"" + $name + "\"}"),
        groupLabels: {alertname: $name}, commonLabels: {alertname: $name, severity: $severity},
        commonAnnotations: {summary: ($name + " is firing"), runbook_url: "https://example.com/runbook"},
        alerts: [{status: $status, labels: {alertname: $name, severity: $severity, pod: "api-0"},
                  annotations: {summary: ($name + " on api-0")}, startsAt: "2026-12-16T11:50:00Z"}]}'
}

[[ "$(post "$(group firing HighErrorRate critical)")" == "202" ]] || fail "the firing notification wasn't accepted"
[[ "$(state '.issues | length')" == "1" ]] || fail "expected one issue, got $(state '.issues | length')"
[[ "$(state '.issues["1"].title')" == "[e2e] HighErrorRate is firing" ]] || fail "unexpected title $(state '.issues["1"].title')"
[[ "$(state '.issues["1"].labels | map(.name) | join(",")')" == "claude-monitor,claude,needs-human" ]] ||
    fail "a critical alert should be for the agent and a human, labels $(state '.issues["1"].labels | map(.name) | join(",")')"
state '.issues["1"].body' | grep -q '<!-- claude-monitor cluster=e2e source=alerts key=alerts/' || fail "the issue has no marker"
state '.issues["1"].body' | grep -q 'https://example.com/runbook' || fail "the issue has no runbook link"

[[ "$(post "$(group firing HighErrorRate critical)")" == "202" ]] || fail "the repeated notification wasn't accepted"
[[ "$(state '.issues | length')" == "1" ]] || fail "the repeated notification raised another issue"
[[ "$(state '.comments["1"][0]')" == "**Still firing**"* ]] || fail "the repeated notification didn't comment on the issue"

[[ "$(post "$(group firing Watchdog none)")" == "202" ]] || fail "the Watchdog notification wasn't accepted"
[[ "$(post "$(group firing DiskFilling info)")" == "202" ]] || fail "the info notification wasn't accepted"
[[ "$(state '.issues | length')" == "1" ]] || fail "the Watchdog or info alert raised an issue"

[[ "$(post "$(group resolved HighErrorRate critical)")" == "202" ]] || fail "the resolved notification wasn't accepted"
[[ "$(state '.issues["1"].state')" == "closed" ]] || fail "the resolved group's issue wasn't closed"
[[ "$(state '.comments["1"][1]')" == "**Resolved**"* ]] || fail "the resolve didn't comment on the issue"

[[ "$(post "$(group firing HighErrorRate critical)" wrong)" == "401" ]] || fail "a wrong token wasn't refused"
[[ "$(curl --noproxy '*' -fsS "${monitor}/status" | jq '.bridge.decisions | length')" -ge 4 ]] || fail "the status page doesn't show the decisions"

if [[ "${failures}" -gt 0 ]]; then
    echo "--- the monitor's log" >&2
    cat "${work}/monitor.log" >&2
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "the Claude monitor's webhook test passed"
