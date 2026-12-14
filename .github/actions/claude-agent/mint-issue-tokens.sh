#!/usr/bin/env bash

# Mints a GitHub App installation token per cross-repository target, limited to that repository, to reading its
# contents and pull requests and to creating issues, so the agent can read another repository and raise an issue on it,
# whose own agent makes the change, but can't change its code.
# The App's private key is only in this step's environment, the agent sees the tokens, not the key.
# Environment:
#   APP_ID, APP_PRIVATE_KEY  the Claude agent GitHub App
#   TARGETS                  owner/repo targets, separated by spaces or newlines
#   OWN_REPO                 the workflow's repository, skipped, the agent has its own token for it
#   TOKEN_DIR                where to write the tokens, <owner>/<repo>, one file each
# Writes the targets it has a token for to $GITHUB_OUTPUT as issue-targets, space separated

set -euo pipefail

api="${GITHUB_API_URL:-https://api.github.com}"
umask 077
mkdir -p "${TOKEN_DIR}"
key_file="$(mktemp)"
trap 'rm -f "${key_file}"' EXIT
printf '%s\n' "${APP_PRIVATE_KEY}" > "${key_file}"

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

now="$(date +%s)"
header="$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)"
payload="$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' "$((now - 60))" "$((now + 540))" "${APP_ID}" | b64url)"
signature="$(printf '%s.%s' "${header}" "${payload}" | openssl dgst -sha256 -sign "${key_file}" -binary | b64url)"
jwt="${header}.${payload}.${signature}"

minted=()
for target in ${TARGETS}; do
  [[ "${target,,}" == "${OWN_REPO,,}" ]] && continue
  if [[ ! "${target}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    echo "::warning::Skipping cross-repository target ${target}, it must be owner/repo"
    continue
  fi
  owner="${target%%/*}"
  repo="${target#*/}"
  if ! installation_id="$(curl -fsS -H "Authorization: Bearer ${jwt}" -H "Accept: application/vnd.github+json" \
      "${api}/repos/${owner}/${repo}/installation" | jq -er '.id')"; then
    echo "::warning::The Claude agent GitHub App is not installed on ${target}, the agent can't raise issues there"
    continue
  fi
  if ! token="$(curl -fsS -X POST -H "Authorization: Bearer ${jwt}" -H "Accept: application/vnd.github+json" \
      "${api}/app/installations/${installation_id}/access_tokens" \
      -d "$(jq -cn --arg repo "${repo}" '{repositories: [$repo], permissions: {issues: "write", contents: "read", pull_requests: "read", metadata: "read"}}')" \
      | jq -er '.token')"; then
    echo "::warning::Could not mint a token for ${target}, check the App has the Issues and Contents permissions"
    continue
  fi
  echo "::add-mask::${token}"
  mkdir -p "${TOKEN_DIR}/${owner}"
  printf '%s' "${token}" > "${TOKEN_DIR}/${owner}/${repo}"
  minted+=("${target}")
done

echo "issue-targets=${minted[*]:-}" >> "${GITHUB_OUTPUT}"
echo "Cross-repository issue targets: ${minted[*]:-none}"
