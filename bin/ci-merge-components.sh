#!/usr/bin/env bash

# Checks .github/merge-components.json, the components the Claude agent's orchestration server reads from the default
# branch before merging, issue #189, is bin/ci-changes.sh's groups: one component for each name=value line it prints,
# and ci_scripts for its ci expression, with the same regular expression, which Python matches on the same files of the
# repository as grep -E. Before merging an approved pull request, the server doesn't merge it when the default branch
# has changed the same component's files since the pull request's merge base, and asks the agent to rebase it.
# With --write, writes the file from bin/ci-changes.sh instead, after a change to its groups.
# Needs python3 and git.
# Usage: bin/ci-merge-components.sh [--write]
# Version: 1.0

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
CHANGES="${ROOT_DIR}/bin/ci-changes.sh"
COMPONENTS="${ROOT_DIR}/.github/merge-components.json"
MODE="${1:-check}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# The groups, name<TAB>expression, from the lines ci-changes.sh prints and its ci expression
sed -nE "s/^ci=\"\\\$\(changed '([^']+)'\)\"$/ci_scripts\t\1/p; s/^echo \"([a-z_]+)=\\\$\((check|changed) '([^']+)'\)\"$/\1\t\3/p" \
    "${CHANGES}" > "${work}/groups.tsv"
[[ -s "${work}/groups.tsv" ]] || { echo "FAIL: found no groups in ${CHANGES}" >&2; exit 1; }
# Every name=value line, except ci_scripts' ${ci}, must be one the sed above read
printed="$(grep -E '^echo "[a-z_]+=' "${CHANGES}" | grep -vc '^echo "ci_scripts=')"
read_lines="$(grep -vc '^ci_scripts' "${work}/groups.tsv")"
if [[ "${printed}" != "${read_lines}" ]] || ! grep -q '^ci_scripts' "${work}/groups.tsv"; then
    echo "FAIL: ${CHANGES} prints ${printed} groups, ${read_lines} of them with an expression this script reads," \
        "and needs its ci= expression; keep each to echo \"name=\$(check|changed '<expression>')\"" >&2
    exit 1
fi

# The files grep -E matches for each group, which Python's re.search must match too
(cd "${ROOT_DIR}" && git ls-files) > "${work}/files"
while IFS=$'\t' read -r name expression; do
    grep -E "${expression}" "${work}/files" > "${work}/grep-${name}" || true
done < "${work}/groups.tsv"

python3 -I - "${MODE}" "${work}" "${COMPONENTS}" <<'PYTHON'
import json
import re
import sys

mode, work, path = sys.argv[1:4]
groups = {}
with open(f"{work}/groups.tsv") as f:
    for line in f:
        name, expression = line.rstrip("\n").split("\t", 1)
        groups[name] = expression
if mode == "--write":
    with open(path, "w") as f:
        json.dump({"components": groups}, f, indent=2)
        f.write("\n")
    print(f"wrote {path}")
    sys.exit(0)
if mode != "check":
    sys.exit("usage: bin/ci-merge-components.sh [--write]")

failures = []
try:
    with open(path) as f:
        data = json.load(f)
except (OSError, ValueError) as e:
    sys.exit(f"FAIL: {path} isn't JSON the server reads: {e}")
components = data.get("components") if isinstance(data, dict) else None
if not isinstance(components, dict):
    sys.exit(f"FAIL: {path} has no components object")
if components != groups:
    for name in sorted(set(groups) | set(components)):
        if components.get(name) != groups.get(name):
            failures.append(f"component {name}: {path} has {components.get(name)!r}, "
                            f"bin/ci-changes.sh has {groups.get(name)!r}")
with open(f"{work}/files") as f:
    files = f.read().splitlines()
for name, expression in groups.items():
    try:
        regex = re.compile(expression)
    except re.error as e:
        failures.append(f"component {name}: {expression!r} isn't a Python regular expression: {e}")
        continue
    with open(f"{work}/grep-{name}") as f:
        expected = f.read().splitlines()
    got = [x for x in files if regex.search(x)]
    if got != expected:
        failures.append(f"component {name}: Python matches {len(got)} files, grep -E {len(expected)}")
for failure in failures:
    print(f"FAIL: {failure}", file=sys.stderr)
if failures:
    print("Run bin/ci-merge-components.sh --write after changing bin/ci-changes.sh's groups", file=sys.stderr)
    sys.exit(1)
print(f"{path} has bin/ci-changes.sh's {len(groups)} groups")
PYTHON
