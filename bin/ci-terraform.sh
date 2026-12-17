#!/usr/bin/env bash

# Checks the Terraform modules tofu-controller applies, the folders under terraform, e.g. terraform/aws/eks: tofu fmt, then tofu init without the backend,
# which tofu-controller adds, and tofu validate. Then checks the Claude agent's read-only role, terraform/aws/eks/claude-agent.tf,
# issue #81: it has no write access, denies reading the Terraform state and secret values, and its EKS access is the
# cluster scoped view policy. Checks the EKS cluster installs the snapshot-controller add-on with the EBS CSI driver,
# issue #85. Installs OpenTofu with bin/ci-tools.sh.
# Usage: bin/ci-terraform.sh
# Version: 1.0

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
"${ROOT_DIR}/bin/ci-tools.sh" tofu
PATH="${HOME}/.local/bin:${PATH}"

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# Every folder under terraform with .tf files
while read -r module; do
    echo "--- ${module}"
    tofu -chdir="${ROOT_DIR}/${module}" fmt -check -diff || fail "${module}: tofu fmt, run tofu fmt in it"
    # A copy, so the providers and modules downloaded by init don't end up in the working tree
    copy="${work}/${module}"
    mkdir -p "${copy}"
    cp -R "${ROOT_DIR}/${module}/." "${copy}/"
    tofu -chdir="${copy}" init -backend=false -input=false >/dev/null
    tofu -chdir="${copy}" validate || fail "${module}: tofu validate"
done < <(cd "${ROOT_DIR}" && git ls-files 'terraform/*.tf' | xargs -n1 dirname | sort -u)

# The Claude agent's role, from claude-agent.tf: the first statement of the diagnose policy only describes, lists and
# gets, the denies cover the state and secrets, and nothing allows a write
agent="${ROOT_DIR}/terraform/aws/eks/claude-agent.tf"
allowed="$(sed -n '/Sid    = "Diagnose"/,/Resource = "\*"/p' "${agent}" | grep -o '"[a-z0-9-]*:[A-Za-z*]*"' | tr -d '"')"
[[ -n "${allowed}" ]] || fail "claude-agent.tf: the Diagnose statement's actions weren't found"
while read -r action; do
    [[ "${action#*:}" =~ ^(Describe|List|Get|FilterLogEvents|StartQuery)[A-Za-z]*\*?$ ]] ||
        fail "claude-agent.tf: the read-only role allows ${action}, which isn't a describe, list or get"
done <<<"${allowed}"
# shellcheck disable=SC2016 # the Terraform expression, as written in claude-agent.tf
for denied in '"s3:GetObject\*"' 'arn:aws:s3:::${var.tf_state_bucket}/\*' '"secretsmanager:GetSecretValue"' '"ssm:GetParameter\*"' '"kms:Decrypt"'; do
    grep -q "${denied}" "${agent}" || fail "claude-agent.tf: the read-only role doesn't deny ${denied}"
done
grep -q 'arn:aws:iam::aws:policy/job-function/ViewOnlyAccess' "${agent}" || fail "claude-agent.tf: the role isn't ViewOnlyAccess"
! grep -q 'policy/ReadOnlyAccess\|AdministratorAccess\|PowerUserAccess' "${agent}" ||
    fail "claude-agent.tf: the role has a managed policy that reads data or writes"
grep -q 'cluster-access-policy/AmazonEKSViewPolicy' "${agent}" || fail "claude-agent.tf: the EKS access isn't AmazonEKSViewPolicy"
! grep -q 'AmazonEKSClusterAdminPolicy\|AmazonEKSAdminPolicy\|AmazonEKSEditPolicy' "${agent}" ||
    fail "claude-agent.tf: the role has EKS write access"

# The EBS CSI driver's csi-snapshotter sidecar needs the VolumeSnapshot CRDs, which the snapshot-controller add-on
# installs, issue #85. It runs as a Deployment, so it can't be before_compute, there are no nodes yet then
eks="${ROOT_DIR}/terraform/aws/eks/main.tf"
if grep -q '^ *aws-ebs-csi-driver = {' "${eks}"; then
    snapshot="$(sed -n '/^ *snapshot-controller = {/,/^ *}/p' "${eks}")"
    if [[ -z "${snapshot}" ]]; then
        fail "main.tf: aws-ebs-csi-driver is installed without the snapshot-controller add-on, its csi-snapshotter logs errors"
    elif grep -q 'before_compute *= *true' <<<"${snapshot}"; then
        fail "main.tf: the snapshot-controller add-on is a Deployment, it can't be before_compute"
    fi
fi

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "Terraform checks passed"
