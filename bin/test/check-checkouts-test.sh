#!/usr/bin/env bash

# Tests check_checkouts_current in lib.sh, which setup.sh and deploy-apps.sh run before they write Vault policies and
# roles from the cluster repository's apps.yaml and the mac-k8s scripts, against temporary origins and clones:
# - it passes when both checkouts are up to date, or only ahead of origin
# - it fails when the cluster repository is behind origin/GITHUB_MGMT_BRANCH, or the mac-k8s checkout holding lib.sh is
#   behind its origin/main, naming the checkout, the branch and the commits it's missing
# - it fails when an apps.yaml has uncommitted changes, but not for other uncommitted files
# - ALLOW_STALE=true, the scripts' --allow-stale, skips it, and a failed fetch warns rather than fails
# usage: bin/test/check-checkouts-test.sh

set -euo pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
LIB="$(cd "${SCRIPT_DIR}/.." && pwd)/lib.sh"

test_dir="$(mktemp -d "${TMPDIR:-/tmp}/check-checkouts-test.XXXXXX")"
trap 'rm -rf "${test_dir}"' EXIT

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

failures=0
function fail() {
  echo "FAIL: ${1}" >&2
  failures=$((failures + 1))
}

# make_repo <name> <file> <content>, a bare origin, <name>.git, a clone of it, <name>, and a second clone to push from,
# <name>-other
function make_repo() {
  git init --quiet --bare --initial-branch=main "${test_dir}/${1}.git"
  git clone --quiet "${test_dir}/${1}.git" "${test_dir}/${1}-other" 2>/dev/null
  mkdir -p "$(dirname "${test_dir}/${1}-other/${2}")"
  cp "${3}" "${test_dir}/${1}-other/${2}"
  git -C "${test_dir}/${1}-other" add -A
  git -C "${test_dir}/${1}-other" commit --quiet -m "initial"
  git -C "${test_dir}/${1}-other" push --quiet origin main
  git clone --quiet "${test_dir}/${1}.git" "${test_dir}/${1}"
}

# push_commit <name> <subject>, pushes a commit to <name>'s origin from <name>-other, the clone falls behind
function push_commit() {
  echo "${2}" >> "${test_dir}/${1}-other/change.txt"
  git -C "${test_dir}/${1}-other" add change.txt
  git -C "${test_dir}/${1}-other" commit --quiet -m "${2}"
  git -C "${test_dir}/${1}-other" push --quiet origin HEAD
}

printf 'spec:\n  defaultValues:\n    apps: []\n' > "${test_dir}/apps.yaml"
make_repo cluster local-cluster/apps/inputs/apps.yaml "${test_dir}/apps.yaml"
make_repo mac-k8s bin/lib.sh "${LIB}"

# check [<env>...], runs check_checkouts_current from the cluster clone, with the clone of mac-k8s's lib.sh, the output
# is in ${test_dir}/output
function check() {
  (
    cd "${test_dir}/cluster"
    export GITHUB_MGMT_BRANCH=main
    local setting
    for setting in "$@"; do
      export "${setting?}"
    done
    # shellcheck source=/dev/null
    source "${test_dir}/mac-k8s/bin/lib.sh"
    check_checkouts_current
  ) > "${test_dir}/output" 2>&1
}

function expect_pass() {
  if ! check "${@:2}"; then
    fail "${1}: expected it to pass"; cat "${test_dir}/output" >&2
  fi
}

# expect_fail <description> <pattern>..., each pattern must be in the output
function expect_fail() {
  local description="${1}" pattern
  shift
  if check; then
    fail "${description}: expected it to fail"
    return
  fi
  for pattern in "$@" "or run with --allow-stale"; do
    grep -qF -- "${pattern}" "${test_dir}/output" ||
      { fail "${description}: expected '${pattern}' in the output"; cat "${test_dir}/output" >&2; }
  done
}

echo "Test: both checkouts up to date pass"
expect_pass "up to date"

echo "Test: a cluster repository with unpushed commits, ahead of origin, passes"
echo "local" > "${test_dir}/cluster/local.txt"
git -C "${test_dir}/cluster" add local.txt
git -C "${test_dir}/cluster" commit --quiet -m "local commit"
expect_pass "ahead"

echo "Test: a cluster repository behind origin fails, naming the commit it's missing"
push_commit cluster "make claude-grafana-viewer-token pushed"
expect_fail "cluster behind" "The cluster repository" "is behind origin/main" "make claude-grafana-viewer-token pushed"
grep -q "mac-k8s" "${test_dir}/output" && fail "cluster behind: the mac-k8s checkout shouldn't be reported"

echo "Test: ALLOW_STALE=true passes a stale checkout, with a warning"
expect_pass "allow stale" ALLOW_STALE=true
grep -q "^Warning: --allow-stale" "${test_dir}/output" || fail "allow stale: expected the warning"

echo "Test: a cluster repository pulled up to date passes"
git -C "${test_dir}/cluster" pull --quiet --no-rebase --no-edit
expect_pass "cluster pulled"

echo "Test: uncommitted apps.yaml changes fail"
echo "# edited" >> "${test_dir}/cluster/local-cluster/apps/inputs/apps.yaml"
expect_fail "apps.yaml changed" "has uncommitted changes" "local-cluster/apps/inputs/apps.yaml"
git -C "${test_dir}/cluster" checkout --quiet -- local-cluster/apps/inputs/apps.yaml

echo "Test: an untracked target cluster apps.yaml fails"
mkdir -p "${test_dir}/cluster/target-cluster/apps/inputs"
cp "${test_dir}/apps.yaml" "${test_dir}/cluster/target-cluster/apps/inputs/apps.yaml"
expect_fail "untracked apps.yaml" "target-cluster/"
rm -rf "${test_dir}/cluster/target-cluster"

echo "Test: other uncommitted files pass"
echo "scratch" > "${test_dir}/cluster/scratch.txt"
echo "edited" >> "${test_dir}/cluster/local.txt"
expect_pass "other files"
rm "${test_dir}/cluster/scratch.txt"
git -C "${test_dir}/cluster" checkout --quiet -- local.txt

echo "Test: a mac-k8s checkout behind origin/main fails, naming the commit it's missing"
push_commit mac-k8s "write the pushed secrets' policies"
expect_fail "mac-k8s behind" "The mac-k8s checkout" "is behind origin/main" "write the pushed secrets' policies"
grep -q "The cluster repository" "${test_dir}/output" && fail "mac-k8s behind: the cluster repository shouldn't be reported"
git -C "${test_dir}/mac-k8s" pull --quiet --no-rebase --no-edit
expect_pass "mac-k8s pulled"

echo "Test: a cluster repository behind another GITHUB_MGMT_BRANCH fails"
git -C "${test_dir}/cluster-other" push --quiet origin HEAD:refs/heads/kind
git -C "${test_dir}/cluster" fetch --quiet
git -C "${test_dir}/cluster" checkout --quiet -b kind origin/kind
git -C "${test_dir}/cluster-other" checkout --quiet -b kind origin/kind
push_commit cluster "a kind branch change"
if check GITHUB_MGMT_BRANCH=kind; then
  fail "kind behind: expected it to fail"
else
  if ! grep -qF "is behind origin/kind" "${test_dir}/output" || ! grep -qF "a kind branch change" "${test_dir}/output"; then
    fail "kind behind: expected origin/kind and the commit"; cat "${test_dir}/output" >&2
  fi
fi
git -C "${test_dir}/cluster" checkout --quiet main
git -C "${test_dir}/cluster-other" checkout --quiet main

echo "Test: a fetch that fails warns rather than fails"
push_commit cluster "unfetchable"
git -C "${test_dir}/cluster" remote set-url origin "${test_dir}/missing.git"
expect_pass "fetch fails"
grep -q "^Warning: couldn't fetch origin/main for The cluster repository" "${test_dir}/output" ||
  { fail "fetch fails: expected the warning"; cat "${test_dir}/output" >&2; }

if [ "${failures}" -gt 0 ]; then
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "All check_checkouts_current tests passed"
