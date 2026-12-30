#!/usr/bin/env bash

# Tests bin/sync.sh, issue #220, against scratch git repositories: a configuration repository and a mac-k8s clone, each
# cloned from a scratch origin. The mac-k8s clone has sync.sh and a stub setup.sh, and PATH has an older setup.sh and
# sync.sh, a git that logs its arguments and runs the real git, and a stub direnv. sync.sh is started by the older
# sync.sh on PATH, with a one second interval. The stub setup.sh logs how it was run and, on each pass, changes the
# origins as the next pass needs:
# 1. fails, the loop must carry on
# 2. pushes a change to the configuration repository that isn't to .envrc, direnv allow must not run
# 3. pushes a change to .envrc, direnv allow must run, once, and its environment be loaded before pass 4's setup.sh
# 4. pushes a change to the mac-k8s clone's sync.sh, which must then run the new sync.sh
# 5. succeeds, then the test sends SIGINT, sync.sh must stop
# usage: bin/test/sync-test.sh

set -euo pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
BIN_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BASH_BIN="$(command -v bash)"
REAL_GIT="$(command -v git)"

test_dir="$(mktemp -d "${TMPDIR:-/tmp}/sync-test.XXXXXX")"
test_dir="$(cd "${test_dir}" && pwd -P)"
sync_pid=""
trap '[ -n "${sync_pid}" ] && kill "${sync_pid}" 2>/dev/null; rm -rf "${test_dir}"' EXIT

failures=0
function fail() {
  echo "FAIL: ${1}" >&2
  failures=$((failures + 1))
}

export HOME="${test_dir}"
cat > "${HOME}/.gitconfig" <<'EOT'
[user]
  name = sync test
  email = sync-test@example.com
[init]
  defaultBranch = main
[pull]
  ff = only
[advice]
  detachedHead = false
EOT

log="${test_dir}/stub.log"
out="${test_dir}/sync.out"
: > "${log}"
mkdir -p "${test_dir}/origins" "${test_dir}/seed" "${test_dir}/work" "${test_dir}/path"

# The stub setup.sh, committed to the mac-k8s origin
cat > "${test_dir}/setup.sh" <<'EOT'
#!/usr/bin/env bash
set -euo pipefail
n=$(( $(cat "${SYNC_TEST_DIR}/count" 2>/dev/null || echo 0) + 1 ))
echo "${n}" > "${SYNC_TEST_DIR}/count"
printf 'setup %s %s env=%s args=' "${n}" "${0}" "${SYNC_TEST_ENV:-unset}" >> "${STUB_LOG}"
printf '[%s]' "$@" >> "${STUB_LOG}"
echo >> "${STUB_LOG}"
seed="${SYNC_TEST_DIR}/seed"
function push() {
  "${REAL_GIT}" -C "${1}" commit -qam "${2}" && "${REAL_GIT}" -C "${1}" push -q
}
case "${n}" in
  1) exit 1 ;;
  2) echo "change" >> "${seed}/config/README.md"; push "${seed}/config" "README change" ;;
  3) echo "export CHANGED=true" >> "${seed}/config/.envrc"; push "${seed}/config" ".envrc change" ;;
  4) echo "# updated" >> "${seed}/mac-k8s/bin/sync.sh"; push "${seed}/mac-k8s" "sync.sh change" ;;
esac
exit 0
EOT

# seed <name> <files...>: creates origins/<name>.git, with seed/<name> a clone holding the files, then clones it to
# work/<name>
function seed() {
  local name="${1}"
  shift
  "${REAL_GIT}" init -q --bare "${test_dir}/origins/${name}.git"
  "${REAL_GIT}" clone -q "${test_dir}/origins/${name}.git" "${test_dir}/seed/${name}" 2>/dev/null
  "$@"
  "${REAL_GIT}" -C "${test_dir}/seed/${name}" add -A
  "${REAL_GIT}" -C "${test_dir}/seed/${name}" commit -qm "initial"
  "${REAL_GIT}" -C "${test_dir}/seed/${name}" push -q -u origin main
  "${REAL_GIT}" clone -q "${test_dir}/origins/${name}.git" "${test_dir}/work/${name}"
}
function config_files() {
  echo "export SYNC_TEST_CONFIG=true" > "${test_dir}/seed/config/.envrc"
  echo "config" > "${test_dir}/seed/config/README.md"
}
function mac_k8s_files() {
  mkdir -p "${test_dir}/seed/mac-k8s/bin"
  cp "${BIN_DIR}/sync.sh" "${test_dir}/seed/mac-k8s/bin/sync.sh"
  cp "${test_dir}/setup.sh" "${test_dir}/seed/mac-k8s/bin/setup.sh"
  chmod +x "${test_dir}/seed/mac-k8s/bin/"*.sh
}
seed config config_files
seed mac-k8s mac_k8s_files

# PATH: an older setup.sh and sync.sh, a git that logs and runs the real one, and a stub direnv whose export loads
# SYNC_TEST_ENV
cp "${BIN_DIR}/sync.sh" "${test_dir}/path/sync.sh"
cat > "${test_dir}/path/setup.sh" <<EOT
#!${BASH_BIN}
echo "path setup.sh \$*" >> "\${STUB_LOG}"
EOT
cat > "${test_dir}/path/git" <<EOT
#!${BASH_BIN}
echo "git \$*" >> "\${STUB_LOG}"
exec "${REAL_GIT}" "\$@"
EOT
cat > "${test_dir}/path/direnv" <<EOT
#!${BASH_BIN}
echo "direnv \$*" >> "\${STUB_LOG}"
if [ "\${1:-}" == "export" ]; then echo 'export SYNC_TEST_ENV=loaded;'; fi
EOT
chmod +x "${test_dir}/path/"*

config="${test_dir}/work/config"
mac_k8s="${test_dir}/work/mac-k8s"

echo "Test: sync.sh started by an older copy on PATH, five passes"
# Job control, so the background sync.sh doesn't ignore SIGINT, as a non-interactive shell's background jobs do
set -m
(cd "${config}" && exec env PATH="${test_dir}/path:${PATH}" STUB_LOG="${log}" SYNC_TEST_DIR="${test_dir}" \
  REAL_GIT="${REAL_GIT}" utils_dir="${mac_k8s}" SYNC_INTERVAL=1 \
  "${BASH_BIN}" "${test_dir}/path/sync.sh" --kind --no-wait "two words") > "${out}" 2>&1 &
sync_pid=$!
set +m

for _ in $(seq 1 120); do
  grep -q '^setup 5 ' "${log}" && break
  kill -0 "${sync_pid}" 2>/dev/null || break
  sleep 0.5
done
sleep 0.5
status=0
if kill -0 "${sync_pid}" 2>/dev/null; then
  kill -INT "${sync_pid}"
  wait "${sync_pid}" || status=$?
else
  wait "${sync_pid}" || status=$?
  fail "sync.sh exited before the test stopped it, status ${status}"
fi
sync_pid=""

if ! grep -q '^setup 5 ' "${log}"; then
  fail "setup.sh didn't run five times"
fi

echo "Test: the older sync.sh on PATH runs the mac-k8s clone's"
grep -q "running ${mac_k8s}/bin/sync.sh rather than ${test_dir}/path/sync.sh" "${out}" \
  || fail "the sync.sh on PATH didn't run the mac-k8s clone's"

echo "Test: setup.sh is run by its full path with the arguments, never from PATH"
grep -q '^path setup.sh' "${log}" && fail "the setup.sh on PATH ran"
while read -r line; do
  [[ "${line}" == "setup "[0-9]*" ${mac_k8s}/bin/setup.sh env="*" args=[--kind][--no-wait][two words]" ]] \
    || fail "setup.sh wasn't run by full path with the arguments: ${line}"
done < <(grep '^setup ' "${log}")

echo "Test: both clones are pulled on each pass"
for repo in "${config}" "${mac_k8s}"; do
  pulls="$(grep -c "^git -C ${repo} pull" "${log}" || true)"
  [ "${pulls}" -ge 5 ] || fail "${repo} was pulled ${pulls} times, not on each of five passes"
done

echo "Test: a failed pass doesn't stop the loop"
grep -q "bin/setup.sh failed" "${out}" || fail "the failed setup.sh wasn't reported"
grep -q "pass failed at .*carrying on" "${out}" || fail "the failed pass wasn't reported"
grep -q '^setup 2 ' "${log}" || fail "the loop stopped after the failed pass"

echo "Test: direnv allow runs only when .envrc changed, and its environment is loaded"
allows="$(grep -c "^direnv allow ${config}$" "${log}" || true)"
[ "${allows}" == "1" ] || fail "direnv allow ran ${allows} times, not once"
order="$(grep -E '^(setup [0-9]+|direnv allow)' "${log}" | sed -E 's/^(setup [0-9]+|direnv allow).*/\1/' | paste -sd, -)"
[[ "${order}" == "setup 1,setup 2,setup 3,direnv allow,setup 4,setup 5"* ]] \
  || fail "direnv allow didn't run between passes 3 and 4, only then: ${order}"
grep -q "^setup 3 .* env=unset " "${log}" || fail "pass 3's setup.sh had the environment before .envrc changed"
grep -q "^setup 4 .* env=loaded " "${log}" || fail "pass 4's setup.sh didn't get .envrc's new environment"

echo "Test: a changed sync.sh runs the new one"
grep -q "${mac_k8s}/bin/sync.sh changed, running the new one" "${out}" || fail "the changed sync.sh wasn't run"
grep -q "# updated" "${mac_k8s}/bin/sync.sh" || fail "the mac-k8s clone wasn't pulled"

echo "Test: each pass prints the time and both clones' commits"
grep -qE "pass started at [0-9]{4}-[0-9]{2}-[0-9]{2} " "${out}" || fail "no pass start time"
grep -qE "configuration repository ${config} commit [0-9a-f]{7,}, mac-k8s ${mac_k8s} commit [0-9a-f]{7,}" "${out}" \
  || fail "no commits printed"

echo "Test: SIGINT stops sync.sh"
[ "${status}" == "130" ] || fail "sync.sh exited ${status} on SIGINT, not 130"
grep -q "sync.sh: stopped at" "${out}" || fail "sync.sh didn't say it stopped"

if [ "${failures}" -gt 0 ]; then
  echo "--- sync.sh output" >&2; cat "${out}" >&2
  echo "--- stub log" >&2; cat "${log}" >&2
  echo "${failures} test(s) failed" >&2
  exit 1
fi
echo "All tests passed"
