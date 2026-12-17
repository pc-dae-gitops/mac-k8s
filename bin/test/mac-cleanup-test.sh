#!/usr/bin/env bash

# Tests bin/mac-cleanup.sh with stub docker and launchctl commands: the docker commands it runs, --dry-run, the runner
# caches it empties, and the launchd agent --install writes, checked with python3's plistlib.
# usage: bin/test/mac-cleanup-test.sh, needs python3

set -euo pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
CLEANUP="$(cd -- "${SCRIPT_DIR}/.." &>/dev/null && pwd)/mac-cleanup.sh"

test_dir="$(mktemp -d "${TMPDIR:-/tmp}/mac-cleanup-test.XXXXXX")"
trap 'chmod -R u+w "${test_dir}"; rm -rf "${test_dir}"' EXIT

failures=0
function fail() {
  echo "FAIL: ${1}" >&2
  failures=$((failures + 1))
}

# Stubs record their arguments in STUB_LOG. docker: info fails if STUB_NO_DOCKER is set, there's no kind-registry
# container, and two builders, default running and arc-runner-builder stopped
mkdir -p "${test_dir}/stubs"
cat > "${test_dir}/stubs/docker" <<'EOT'
#!/usr/bin/env bash
echo "docker $*" >> "${STUB_LOG}"
case "$1 ${2:-}" in
  "info "*) [[ -z "${STUB_NO_DOCKER:-}" ]] ;;
  "inspect "*) exit 1 ;;
  "buildx ls") printf 'default*\narc-runner-builder\n' ;;
  "buildx inspect")
    if [[ "$3" == "default" ]]; then printf 'Name: default\nNodes:\nName: default\nStatus:    running\n'
    else printf 'Name: %s\nNodes:\nName: %s0\nStatus:    inactive\n' "$3" "$3"; fi ;;
esac
EOT
cat > "${test_dir}/stubs/launchctl" <<'EOT'
#!/usr/bin/env bash
echo "launchctl $*" >> "${STUB_LOG}"
EOT
chmod +x "${test_dir}/stubs/"*

function run_cleanup() {
  : > "${test_dir}/log"
  env -u KIND_REGISTRY_PORT -u MAC_CLEANUP_IMAGE_AGE -u MAC_CLEANUP_BUILD_CACHE_MAX -u MAC_CLEANUP_RUNNER_CACHE_MAX_MB \
    PATH="${test_dir}/stubs:${PATH}" STUB_LOG="${test_dir}/log" HOME="${test_dir}/home" \
    KIND_DATA_DIR="${test_dir}/kind data" "$@" > "${test_dir}/output" 2>&1
}

# Runner caches: big is 2MB with a read only folder, as Go's module cache is, small is empty
function make_caches() {
  rm -rf "${test_dir}/kind data"
  mkdir -p "${test_dir}/kind data/storage/arc-runner-cache/ns/big/go/mod/m@v1" "${test_dir}/kind data/storage/arc-runner-cache/ns/small"
  head -c 2097152 /dev/zero > "${test_dir}/kind data/storage/arc-runner-cache/ns/big/go/mod/m@v1/file"
  chmod -R a-w "${test_dir}/kind data/storage/arc-runner-cache/ns/big/go"
}

echo "Test: removes old images, build cache and big runner caches"
make_caches
if run_cleanup MAC_CLEANUP_RUNNER_CACHE_MAX_MB=1 "${CLEANUP}"; then
  grep -qx "docker image prune --all --force --filter until=168h" "${test_dir}/log" || fail "run: images weren't pruned"
  grep -qx "docker buildx prune --builder default --all --force --filter until=168h" "${test_dir}/log" ||
    fail "run: the default builder's old cache wasn't pruned"
  grep -qx "docker buildx prune --builder default --all --force --max-used-space 20gb" "${test_dir}/log" ||
    fail "run: the default builder's cache wasn't capped at 20gb"
  ! grep -q "prune --builder arc-runner-builder" "${test_dir}/log" || fail "run: the stopped builder was pruned, which starts it"
  grep -q "no kind-registry container" "${test_dir}/output" || fail "run: registry-gc.sh didn't run"
  [[ -d "${test_dir}/kind data/storage/arc-runner-cache/ns/big" ]] || fail "run: the big cache's folder was removed"
  [[ -z "$(ls -A "${test_dir}/kind data/storage/arc-runner-cache/ns/big")" ]] || fail "run: the big cache wasn't emptied"
  [[ -d "${test_dir}/kind data/storage/arc-runner-cache/ns/small" ]] || fail "run: the small cache was removed"
else
  fail "run: mac-cleanup.sh failed"; cat "${test_dir}/output" >&2
fi

echo "Test: --dry-run removes nothing"
make_caches
if run_cleanup MAC_CLEANUP_RUNNER_CACHE_MAX_MB=1 "${CLEANUP}" --dry-run; then
  ! grep -q "prune" "${test_dir}/log" || fail "dry run: docker pruned something"
  [[ -f "${test_dir}/kind data/storage/arc-runner-cache/ns/big/go/mod/m@v1/file" ]] || fail "dry run: the big cache was emptied"
  grep -q "would empty .*/ns/big, 2MB" "${test_dir}/output" || fail "dry run: expected it to say the big cache would go"
else
  fail "dry run: mac-cleanup.sh failed"; cat "${test_dir}/output" >&2
fi

echo "Test: does nothing when Docker isn't running"
if run_cleanup STUB_NO_DOCKER=1 "${CLEANUP}"; then
  ! grep -q "prune" "${test_dir}/log" || fail "no docker: docker pruned something"
else
  fail "no docker: mac-cleanup.sh failed"; cat "${test_dir}/output" >&2
fi

echo "Test: --install writes and loads a weekly launchd agent"
plist="${test_dir}/home/Library/LaunchAgents/mn.dae.mac-k8s.cleanup.plist"
if run_cleanup MAC_CLEANUP_IMAGE_AGE='72h&<x>' "${CLEANUP}" --install; then
  grep -q "launchctl bootstrap gui/$(id -u) ${plist}" "${test_dir}/log" || fail "install: the agent wasn't loaded"
  python3 - "${plist}" "${CLEANUP}" "${test_dir}/kind data" <<'EOT' || fail "install: the plist isn't as expected"
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    p = plistlib.load(f)
assert p["Label"] == "mn.dae.mac-k8s.cleanup", p["Label"]
assert p["ProgramArguments"] == ["/bin/bash", sys.argv[2]], p["ProgramArguments"]
assert p["StartCalendarInterval"] == {"Weekday": 0, "Hour": 3, "Minute": 0}, p["StartCalendarInterval"]
env = p["EnvironmentVariables"]
assert env["KIND_DATA_DIR"] == sys.argv[3], env
assert env["MAC_CLEANUP_IMAGE_AGE"] == "72h&<x>", env
assert "MAC_CLEANUP_BUILD_CACHE_MAX" not in env, env
assert env["PATH"].startswith("/usr/local/bin:/opt/homebrew/bin:"), env["PATH"]
EOT
else
  fail "install: mac-cleanup.sh failed"; cat "${test_dir}/output" >&2
fi

echo "Test: --uninstall removes the agent"
if run_cleanup "${CLEANUP}" --uninstall; then
  [[ ! -f "${plist}" ]] || fail "uninstall: the plist is still there"
  grep -q "launchctl bootout gui/$(id -u) ${plist}" "${test_dir}/log" || fail "uninstall: the agent wasn't unloaded"
else
  fail "uninstall: mac-cleanup.sh failed"; cat "${test_dir}/output" >&2
fi

if [[ "${failures}" -gt 0 ]]; then
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "All mac-cleanup.sh tests passed"
