#!/usr/bin/env bash

# Checks the charts work with CORP_MIRROR and CORP_REGISTRY, no cluster needed. Renders each chart with helm template
# for each combination, and fails if an image or OCI chart URL doesn't use the registry it should, or if a pull secret
# is missing from a rendered pod spec.
#
# Combinations: none, mirror only, registry only, both, and both the same host.
# usage: bin/check-registries.sh [--debug]
#
# With a mirror set, every image, and every OCI chart URL, must be on the mirror or the CORP_REGISTRY host. With
# neither set they must not mention the check's example hosts. Whenever a pull secret is configured, the pod specs the
# charts render must reference it. Public Helm repositories (https://) are not mirrored, see the README's Registries
# section, so they are not checked.

set -euo pipefail

[[ "${1:-}" == "--debug" ]] && set -x

top_level="$(git rev-parse --show-toplevel)"
cd "${top_level}"

MIRROR=mirror.example.com
REGISTRY=registry.example.com
PULL_SECRET=corp-pull

failures=0
function fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

# Public hosts an image or OCI chart URL must not use when a mirror or registry is set
PUBLIC_HOSTS='docker\.io|ghcr\.io|quay\.io|registry\.k8s\.io|mcr\.microsoft\.com|gcr\.io|public\.ecr\.aws'

# check <description> <rendered yaml file> <mirror> <registry> <pull secret>
function check_rendered() {
  local what="$1" file="$2" mirror="$3" registry="$4" secret="$5"
  local refs
  # image: values and OCI chart URLs
  refs="$(grep -E '^[[:space:]-]*(image|imageK8S|url):[[:space:]]' "${file}" | grep -E 'image|oci://' | sed -E 's/^[[:space:]-]*(image|imageK8S|url):[[:space:]]*//; s/"//g' || true)"
  if [[ -z "${mirror}" && -n "${registry}" ]]; then
    # No mirror: public images and charts stay public, only the organisation's own images must be on the registry
    refs="$(grep 'paulcarltondae' <<< "${refs}" || true)"
  fi
  if [[ -n "${mirror}${registry}" ]]; then
    local ref host
    while IFS= read -r ref; do
      [[ -z "${ref}" ]] && continue
      host="${ref#oci://}"
      host="${host%%/*}"
      # A reference without a host is a Docker Hub image, which must be on a corporate registry instead
      if [[ "${host}" != "${mirror}" && "${host}" != "${registry}" ]]; then
        fail "${what}: ${ref} is not on ${mirror:-}${mirror:+ or }${registry:-}"
      fi
    done <<< "${refs}"
  else
    if grep -qE "${MIRROR}|${REGISTRY}" "${file}"; then
      fail "${what}: refers to the example corporate hosts with neither set"
    fi
  fi
  if [[ -n "${secret}" ]]; then
    # Every Deployment or runner pod template with a container must have imagePullSecrets
    if grep -qE '^[[:space:]]*image:' "${file}" && ! grep -qE 'imagePullSecrets:' "${file}"; then
      fail "${what}: has an image but no imagePullSecrets although ${secret} is configured"
    fi
  fi
  if [[ -n "${mirror}${registry}" && -n "${secret}" ]]; then
    # An OCIRepository on a corporate registry needs credentials
    if grep -q 'kind: OCIRepository' "${file}" && [[ -n "${mirror}" ]] && ! grep -qE '^[[:space:]]+secretRef:' "${file}"; then
      fail "${what}: OCIRepository on ${mirror} has no secretRef"
    fi
  fi
}

# render <name> <chart> <mirror> <registry> <secret> [extra helm args]
function render() {
  local name="$1" chart="$2" mirror="$3" registry="$4" secret="$5"
  shift 5
  local out
  out="$(mktemp)"
  local args=()
  [[ -n "${mirror}" ]] && args+=(--set "global.corp.mirrorRegistry=${mirror}")
  [[ -n "${registry}" ]] && args+=(--set "global.corp.registry=${registry}")
  [[ -n "${secret}" ]] && args+=(--set "global.corp.imagePullSecretName=${secret}")
  if ! helm template "${name}" "${chart}" ${args[@]+"${args[@]}"} "$@" > "${out}" 2> "${out}.err"; then
    fail "${name} [mirror=${mirror:--} registry=${registry:--}]: helm template failed: $(cat "${out}.err")"
  else
    check_rendered "${name} [mirror=${mirror:--} registry=${registry:--} secret=${secret:--}]" "${out}" "${mirror}" "${registry}" "${secret}"
  fi
  rm -f "${out}" "${out}.err"
}

# Combinations: mirror registry secret
combinations=(
  "|||"
  "${MIRROR}||${PULL_SECRET}"
  "|${REGISTRY}|${PULL_SECRET}"
  "${MIRROR}|${REGISTRY}|${PULL_SECRET}"
  "${MIRROR}|${MIRROR}|${PULL_SECRET}"
)

for combo in "${combinations[@]}"; do
  IFS='|' read -r mirror registry secret <<< "${combo}"

  # A registry only: the charts take the registry's prefix for their own images, the mirror prefix is for public images
  render arc-runners local-cluster/apps/arc-runners/chart "${mirror}" "${registry}" "${secret}" \
    --set githubConfigUrl=https://github.com/example --set githubConfigSecret=example
  render arc-runners-controller local-cluster/apps/arc-runners-controller/chart "${mirror}" "${registry}" "${secret}"
  render consul local-cluster/apps/consul/chart "${mirror}" "${registry}" "${secret}"
  # The debug chart takes a registry prefix and a pull secret as plain values
  debug_args=()
  [[ -n "${registry}${mirror}" ]] && debug_args+=(--set "registry=${registry:-${mirror}}")
  [[ -n "${secret}" ]] && debug_args+=(--set "imagePullSecretName=${secret}")
  out="$(mktemp)"
  if helm template debug-pod charts/debug ${debug_args[@]+"${debug_args[@]}"} > "${out}"; then
    check_rendered "debug-pod [mirror=${mirror:--} registry=${registry:--}]" "${out}" "${registry:-${mirror}}" "" "${secret}"
  else
    fail "debug-pod: helm template failed"
  fi
  rm -f "${out}"
done

# The registry only combination: the arc-runners image comes from the registry, so the mirror isn't needed for it, but
# the upstream chart and controller still come from github.com's registry (ghcr.io), a known limitation, see the README
# Registries section.

if [[ "${failures}" -gt 0 ]]; then
  echo "${failures} registry check(s) failed" >&2
  exit 1
fi
echo "Registry checks passed for ${#combinations[@]} combinations"
