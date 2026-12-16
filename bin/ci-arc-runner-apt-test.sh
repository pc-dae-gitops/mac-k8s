#!/usr/bin/env bash

# Tests images/arc-runner/apt-get-update.sh, which the arc-runner image's Dockerfile runs to retry apt-get update, with a
# fake apt-get that fails a given number of times, and checks the Dockerfile runs it, not apt-get update, in every stage.
# Runs the script with sh, as the Dockerfile's RUN steps do, and dash too when it's installed, Ubuntu's /bin/sh.
# Usage: bin/ci-arc-runner-apt-test.sh
# Version: 1.0

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
SCRIPT="${ROOT_DIR}/images/arc-runner/apt-get-update.sh"
DOCKERFILE="${ROOT_DIR}/images/arc-runner/Dockerfile"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# A fake apt-get: counts its calls in ${work}/calls, records its arguments, fails the first ${FAILS} calls and writes a
# package list, which the script must clear before it retries
mkdir -p "${work}/bin"
cat > "${work}/bin/apt-get" <<'FAKE'
#!/bin/sh
calls=$(( $(cat "${WORK}/calls" 2>/dev/null || echo 0) + 1 ))
echo "${calls}" > "${WORK}/calls"
echo "$*" > "${WORK}/args"
[ -e "${WORK}/lists/partial-index" ] && echo stale >> "${WORK}/stale"
if [ "${calls}" -le "${FAILS}" ]; then
    touch "${WORK}/lists/partial-index"
    echo "E: File has unexpected size (1 != 2). Mirror sync in progress?" >&2
    exit 100
fi
exit 0
FAKE
chmod 755 "${work}/bin/apt-get"

failures=0
# run <shell> <fails> <tries> <want exit> <want calls>
function run() {
    local shell="$1" fails="$2" tries="$3" want_exit="$4" want_calls="$5" got_exit=0 got_calls description
    description="${shell}: apt-get fails ${fails} times, ${tries} tries"
    rm -rf "${work}/calls" "${work}/args" "${work}/stale" "${work}/lists"
    mkdir -p "${work}/lists"
    WORK="${work}" FAILS="${fails}" PATH="${work}/bin:${PATH}" APT_UPDATE_TRIES="${tries}" APT_UPDATE_DELAY=0 \
        APT_LISTS_DIR="${work}/lists" "${shell}" "${SCRIPT}" > "${work}/output" 2>&1 || got_exit=$?
    got_calls="$(cat "${work}/calls")"
    if [[ "${got_exit}" -ne "${want_exit}" || "${got_calls}" -ne "${want_calls}" ]]; then
        echo "FAIL ${description}: exit ${got_exit}, ${got_calls} calls, want exit ${want_exit}, ${want_calls} calls" >&2
        sed 's/^/  /' "${work}/output" >&2
        failures=$((failures + 1))
    elif [[ -e "${work}/stale" ]]; then
        echo "FAIL ${description}: the package lists weren't cleared before a retry" >&2
        failures=$((failures + 1))
    elif [[ "$(cat "${work}/args")" != "update -y --error-on=any" ]]; then
        echo "FAIL ${description}: apt-get's arguments are $(cat "${work}/args"), not update -y --error-on=any" >&2
        failures=$((failures + 1))
    else
        echo "ok ${description}: exit ${got_exit}, ${got_calls} calls"
    fi
}

shells=(sh)
if command -v dash >/dev/null; then shells+=(dash); fi
for shell in "${shells[@]}"; do
    run "${shell}" 0 5 0 1
    run "${shell}" 2 5 0 3
    run "${shell}" 4 5 0 5
    run "${shell}" 5 5 1 5
    run "${shell}" 9 3 1 3
done

# Every apt-get install in the Dockerfile follows apt-get-update.sh, bind mounted into the RUN step, not apt-get update
if grep -nv '^[[:space:]]*#' "${DOCKERFILE}" | grep 'apt-get update'; then
    echo "FAIL: the Dockerfile runs apt-get update, run apt-get-update.sh, which retries it" >&2
    failures=$((failures + 1))
fi
# grep -c prints 0 but fails when nothing matches
installs="$(grep -c 'apt-get install' "${DOCKERFILE}" || true)"
updates="$(grep -c 'sh /tmp/apt-get-update.sh' "${DOCKERFILE}" || true)"
mounts="$(grep -c -- '--mount=type=bind,source=apt-get-update.sh,target=/tmp/apt-get-update.sh' "${DOCKERFILE}" || true)"
if [[ "${updates}" -ne "${installs}" || "${mounts}" -ne "${installs}" ]]; then
    echo "FAIL: the Dockerfile has ${installs} apt-get installs, ${updates} apt-get-update.sh runs and ${mounts} mounts of it" >&2
    failures=$((failures + 1))
else
    echo "ok the Dockerfile's ${installs} apt-get installs each run apt-get-update.sh first"
fi

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} failed" >&2
    exit 1
fi
echo "apt-get-update.sh tests passed"
