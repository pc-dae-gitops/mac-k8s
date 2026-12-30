#!/usr/bin/env bash

# Tests lib.sh's add_to_path, issue #220: with --top it removes every entry for the folder and puts it first, leaving no
# empty entry, which would put the current folder on PATH, without --top it only adds a folder that isn't on PATH yet.
# Each case runs add_to_path in a subshell, with a given PATH and the commands it needs found by their full paths.
# usage: bin/test/add-to-path-test.sh

set -euo pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
BIN_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BASH_BIN="$(command -v bash)"

failures=0
function fail() {
  echo "FAIL: ${1}" >&2
  failures=$((failures + 1))
}

# check <name> <PATH before> <expected PATH> <add_to_path args...>
function check() {
  local name="${1}" before="${2}" expected="${3}" got
  shift 3
  # Without --top, add_to_path runs show-path.sh, which needs tr, and lib.sh needs dirname, so those cases put their
  # folder, tools, on PATH. --top needs no command, so lib.sh's complaint about dirname is hidden. $1 and PATH are
  # expanded by the inner bash
  # shellcheck disable=SC2016
  got="$(PATH="${before}" "${BASH_BIN}" -c 'source "$1/lib.sh" 2>/dev/null; shift; add_to_path "$@"; printf "%s" "${PATH}"' \
    _ "${BIN_DIR}" "$@")" || { fail "${name}: add_to_path failed"; return; }
  if [ "${got}" != "${expected}" ]; then
    fail "${name}: PATH is ${got}, expected ${expected}"
  fi
  case ":${got}:" in
    *::*) fail "${name}: PATH ${got} has an empty entry" ;;
  esac
}

tools="$(dirname "$(command -v tr)")"

echo "Test: add_to_path --top"
check "absent" "/a:/b" "/new:/a:/b" --top /new
check "already first" "/new:/a" "/new:/a" --top /new
check "in the middle" "/a:/new:/b" "/new:/a:/b" --top /new
check "last" "/a:/b:/new" "/new:/a:/b" --top /new
check "the only entry" "/new" "/new" --top /new
check "several times" "/new:/a:/new:/b:/new" "/new:/a:/b" --top /new
check "with a trailing /" "/a:/new/:/b" "/new:/a:/b" --top /new
check "given with a trailing /" "/a:/new:/b" "/new/:/a:/b" --top /new/
check "empty entries dropped" ":/a::/new:" "/new:/a" --top /new
check "a longer folder with the same start kept" "/new-old:/new/bin:/a" "/new:/new-old:/new/bin:/a" --top /new
check "regular expression characters" "/a:/x.y:/n[e]w" "/n[e]w:/a:/x.y" --top "/n[e]w"

echo "Test: add_to_path without --top is unchanged"
check "absent added first" "/a:${tools}" "/new:/a:${tools}" /new
check "present, not moved" "/a:/new:${tools}" "/a:/new:${tools}" /new

echo "Test: add_to_path with no folder fails"
# shellcheck disable=SC2016
if PATH="/a" "${BASH_BIN}" -c 'source "$1/lib.sh" 2>/dev/null; add_to_path --top' _ "${BIN_DIR}" > /dev/null; then
  fail "add_to_path --top with no folder should fail"
fi

echo "Test: lib.sh has the literal --top option aws-eks-voters's .envrc looks for"
grep -q -- '--top' "${BIN_DIR}/lib.sh" || fail "lib.sh has no --top"

if [ "${failures}" -gt 0 ]; then
  echo "${failures} test(s) failed" >&2
  exit 1
fi
echo "All tests passed"
