# Zot registry, sourced by kind-cluster.sh
# One Zot container beside kind is both the corporate mirror, CORP_MIRROR, and the corporate registry, CORP_REGISTRY.
# A pull of an image it doesn't have makes it fetch the image from the upstream registries, in KIND_ZOT_UPSTREAMS order,
# with the same path, e.g. kind-zot:5002/paulcarltondae/debug-pod is docker.io/paulcarltondae/debug-pod. Images and
# charts can also be pushed to it. It is shared by all kind clusters and kept when clusters are deleted, as is its
# storage, the kind-zot-data volume.
# It serves HTTPS with a certificate signed by the CA from ca-cert.sh. Anyone can pull, pushing needs a user from the
# htpasswd file, CORP_REGISTRY_USER and CORP_REGISTRY_TOKEN, and CORP_MIRROR_USER and CORP_MIRROR_TOKEN if different.
# Set these in your bash profile, see README.md "Zot on kind":
#   CORP_MIRROR=kind-zot:5002, CORP_REGISTRY=kind-zot:5002, CORP_REGISTRY_USER, CORP_REGISTRY_TOKEN
# and add "127.0.0.1 kind-zot" to /etc/hosts, so the same image names work on the Mac and in the cluster.
#   KIND_ZOT_NAME container and host name, default kind-zot
#   KIND_ZOT_PORT port, on the Mac's 127.0.0.1 and on the kind network, default 5002
#   KIND_ZOT_IMAGE Zot image, default ghcr.io/project-zot/zot:v2.1.24
#   KIND_ZOT_UPSTREAMS registries Zot fetches missing images from, in order,
#     default "docker.io ghcr.io quay.io registry.k8s.io mcr.microsoft.com"
#   KIND_ZOT_MIRRORS registries whose images the nodes pull through Zot even when an image name doesn't use
#     CORP_MIRROR, falling back to the registry if Zot fails, default docker.io. Don't use with the mirror extra for
#     the same registry.
#   KIND_ZOT_DIR host directory for the configuration, certificate and htpasswd file, default ${HOME}/.kind/zot
#   DOCKERHUB_USER, DOCKERHUB_TOKEN optional Docker Hub credentials Zot uses to fetch images, for a higher rate limit

export KIND_ZOT_NAME="${KIND_ZOT_NAME:-kind-zot}"
export KIND_ZOT_PORT="${KIND_ZOT_PORT:-5002}"
export KIND_ZOT_IMAGE="${KIND_ZOT_IMAGE:-ghcr.io/project-zot/zot:v2.1.24}"
export KIND_ZOT_UPSTREAMS="${KIND_ZOT_UPSTREAMS:-docker.io ghcr.io quay.io registry.k8s.io mcr.microsoft.com}"
export KIND_ZOT_MIRRORS="${KIND_ZOT_MIRRORS-docker.io}"
export KIND_ZOT_DIR="${KIND_ZOT_DIR:-${HOME}/.kind/zot}"

function zot_host() {
  echo "${KIND_ZOT_NAME}:${KIND_ZOT_PORT}"
}

function zot_upstream_url() {
  if [ "${1}" == "docker.io" ]; then
    echo "https://registry-1.docker.io"
  else
    echo "https://${1}"
  fi
}

function zot_check_settings() {
  local ca_cert="${KIND_CA_CERT:-${top_level}/resources/CA.cer}"
  local ca_key="${KIND_CA_KEY:-${top_level}/resources/CA.key}"
  if [ ! -f "${ca_cert}" ] || [ ! -f "${ca_key}" ]; then
    echo "CA certificate ${ca_cert} and key ${ca_key} are required by the zot extra, run ca-cert.sh to create them" >&2
    exit 1
  fi
  if [ -z "${CORP_REGISTRY_USER:-}" ] || [ -z "${CORP_REGISTRY_TOKEN:-}" ]; then
    echo "The zot extra needs CORP_REGISTRY_USER and CORP_REGISTRY_TOKEN, the user that can push to Zot" >&2
    exit 1
  fi
  # The mirror extra writes the same containerd hosts.toml files
  if [[ " ${extras:-} " == *" mirror "* ]]; then
    local registry
    for registry in ${KIND_ZOT_MIRRORS}; do
      if [[ " ${KIND_MIRRORS:-docker.io registry.k8s.io ghcr.io quay.io} " == *" ${registry} "* ]]; then
        echo "The mirror and zot extras both mirror ${registry}, remove mirror from KIND_EXTRAS or ${registry} from KIND_ZOT_MIRRORS" >&2
        exit 1
      fi
    done
  fi
  local variable
  for variable in CORP_MIRROR CORP_REGISTRY; do
    if [ "${!variable:-}" != "$(zot_host)" ]; then
      echo "WARNING: ${variable} is '${!variable:-}', set it to $(zot_host) to use Zot for it" >&2
    fi
  done
  local resolved
  if [[ "$OSTYPE" == "darwin"* ]]; then
    resolved="$(dscacheutil -q host -a name "${KIND_ZOT_NAME}" | grep ip_address || true)"
  else
    resolved="$(getent hosts "${KIND_ZOT_NAME}" || true)"
  fi
  if [ -z "${resolved}" ]; then
    echo "WARNING: ${KIND_ZOT_NAME} does not resolve, add it to /etc/hosts so you can push to and pull from Zot, i.e." >&2
    echo "127.0.0.1        ${KIND_ZOT_NAME}" >&2
  fi
}

# Server certificate for the Zot host name, localhost and 127.0.0.1, signed by the CA, renewed when the CA changes or
# it expires within 30 days
function zot_certificate() {
  local ca_cert="${KIND_CA_CERT:-${top_level}/resources/CA.cer}"
  local ca_key="${KIND_CA_KEY:-${top_level}/resources/CA.key}"
  local cert="${KIND_ZOT_DIR}/tls.crt"
  local key="${KIND_ZOT_DIR}/tls.key"
  if [ -f "${cert}" ] && [ -f "${key}" ] && openssl verify -CAfile "${ca_cert}" "${cert}" >/dev/null 2>&1 \
    && openssl x509 -in "${cert}" -noout -checkend 2592000 >/dev/null 2>&1 \
    && openssl x509 -in "${cert}" -noout -text 2>/dev/null | grep -qE "DNS:${KIND_ZOT_NAME}(,|$)"; then
    return
  fi
  echo "Creating Zot server certificate ${cert}"
  local ext="${KIND_ZOT_DIR}/tls.ext"
  cat > "${ext}" <<EOT
basicConstraints = CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:${KIND_ZOT_NAME}, DNS:localhost, IP:127.0.0.1
EOT
  openssl genrsa -out "${key}" 2048 2>/dev/null
  openssl req -new -key "${key}" -subj "/CN=${KIND_ZOT_NAME}" -out "${KIND_ZOT_DIR}/tls.csr"
  openssl x509 -req -in "${KIND_ZOT_DIR}/tls.csr" -CA "${ca_cert}" -CAkey "${ca_key}" -CAcreateserial \
    -CAserial "${KIND_ZOT_DIR}/ca.srl" -days 825 -sha256 -extfile "${ext}" -out "${cert}" 2>/dev/null
  rm -f "${KIND_ZOT_DIR}/tls.csr" "${ext}"
  # The container reads the key as root, other users of the Mac needn't
  chmod 600 "${key}"
  zot_changed=true
}

# A bcrypt htpasswd line for a user, the password is read from stdin, using htpasswd if installed, as on macOS
function zot_htpasswd_line() {
  local user="${1}"
  if command -v htpasswd >/dev/null 2>&1; then
    htpasswd -niB "${user}"
  else
    docker run --rm -i httpd:2 htpasswd -niB "${user}"
  fi
}

# Succeeds if the password on stdin is the user's in the htpasswd file
function zot_htpasswd_verify() {
  local file="${1}"
  local user="${2}"
  if command -v htpasswd >/dev/null 2>&1; then
    htpasswd -vi "${file}" "${user}"
  else
    docker run --rm -i -v "${file}:/htpasswd:ro" httpd:2 htpasswd -vi /htpasswd "${user}"
  fi
}

# The htpasswd file, rewritten when a user or password changed, the users are written to ${KIND_ZOT_DIR}/users
function zot_htpasswd() {
  local file="${KIND_ZOT_DIR}/htpasswd"
  local i
  local users=("${CORP_REGISTRY_USER}")
  local tokens=("${CORP_REGISTRY_TOKEN}")
  if [ -n "${CORP_MIRROR_USER:-}" ] && [ -n "${CORP_MIRROR_TOKEN:-}" ] && [ "${CORP_MIRROR_USER}" != "${CORP_REGISTRY_USER}" ]; then
    users+=("${CORP_MIRROR_USER}")
    tokens+=("${CORP_MIRROR_TOKEN}")
  fi
  printf '%s\n' "${users[@]}" > "${KIND_ZOT_DIR}/users"
  # Keep the file if it has exactly these users with these passwords, bcrypt hashes differ every time they're made
  if [ -f "${file}" ] && [ "$(cut -d: -f1 "${file}" | sort)" == "$(printf '%s\n' "${users[@]}" | sort)" ]; then
    local unchanged=true
    for i in "${!users[@]}"; do
      if ! printf '%s' "${tokens[${i}]}" | zot_htpasswd_verify "${file}" "${users[${i}]}" >/dev/null 2>&1; then
        unchanged=false
      fi
    done
    if [ "${unchanged}" == "true" ]; then
      return
    fi
  fi
  echo "Creating Zot htpasswd file ${file}"
  : > "${file}.new"
  for i in "${!users[@]}"; do
    printf '%s' "${tokens[${i}]}" | zot_htpasswd_line "${users[${i}]}" | grep -v '^$' >> "${file}.new"
  done
  chmod 600 "${file}.new"
  mv "${file}.new" "${file}"
  zot_changed=true
}

# Zot's configuration, see https://zotregistry.dev/latest/admin-guide/admin-configuration/
function zot_config() {
  local file="${KIND_ZOT_DIR}/config.json"
  local registries="[]"
  local registry
  for registry in ${KIND_ZOT_UPSTREAMS}; do
    registries="$(jq -c --arg url "$(zot_upstream_url "${registry}")" \
      '. + [{urls: [$url], onDemand: true, tlsVerify: true, maxRetries: 3, retryDelay: "10s"}]' <<< "${registries}")"
  done
  # Docker Hub credentials, if set, for a higher pull rate limit
  local credentials="{}"
  if [ -n "${DOCKERHUB_USER:-}" ] && [ -n "${DOCKERHUB_TOKEN:-}" ]; then
    credentials="$(jq -n --arg user "${DOCKERHUB_USER}" --arg token "${DOCKERHUB_TOKEN}" \
      '{"registry-1.docker.io": {username: $user, password: $token}}')"
  fi
  (umask 077; printf '%s\n' "${credentials}" > "${KIND_ZOT_DIR}/sync-credentials.json")
  # docker2s2 keeps Docker manifests as they are, rather than converting them to OCI, so image digests don't change
  jq -n --arg port "${KIND_ZOT_PORT}" --argjson registries "${registries}" --rawfile users "${KIND_ZOT_DIR}/users" '{
    distSpecVersion: "1.1.1",
    storage: {rootDirectory: "/var/lib/registry", dedupe: true, gc: true},
    http: {
      address: "0.0.0.0",
      port: $port,
      realm: "zot",
      compat: ["docker2s2"],
      tls: {cert: "/etc/zot/tls.crt", key: "/etc/zot/tls.key"},
      auth: {htpasswd: {path: "/etc/zot/htpasswd"}},
      accessControl: {
        repositories: {"**": {anonymousPolicy: ["read"], defaultPolicy: ["read"]}},
        adminPolicy: {users: ($users | split("\n") | map(select(. != ""))), actions: ["read", "create", "update", "delete"]}
      }
    },
    log: {level: "info"},
    extensions: {
      sync: {enable: true, credentialsFile: "/etc/zot/sync-credentials.json", registries: $registries}
    }
  }' > "${file}.new"
  if [ -f "${file}" ] && cmp -s "${file}" "${file}.new"; then
    rm -f "${file}.new"
    return
  fi
  mv "${file}.new" "${file}"
  echo "Updated Zot configuration ${file}"
  zot_changed=true
}

# Starts the Zot container, or restarts it if its configuration, certificate or htpasswd file changed
function zot_ensure_container() {
  mkdir -p "${KIND_ZOT_DIR}"
  # Set by the functions below when they change a file
  zot_changed=false
  zot_certificate
  zot_htpasswd
  zot_config
  if docker inspect "${KIND_ZOT_NAME}" >/dev/null 2>&1; then
    if [ "$(docker inspect -f '{{.Config.Image}}' "${KIND_ZOT_NAME}")" != "${KIND_ZOT_IMAGE}" ]; then
      echo "Replacing ${KIND_ZOT_NAME} container with ${KIND_ZOT_IMAGE}, its storage is kept"
      docker rm -f "${KIND_ZOT_NAME}" >/dev/null
    elif [ "${zot_changed}" == "true" ]; then
      echo "Restarting ${KIND_ZOT_NAME} container"
      docker restart "${KIND_ZOT_NAME}" >/dev/null
      return
    elif [ "$(docker inspect -f '{{.State.Running}}' "${KIND_ZOT_NAME}")" != "true" ]; then
      docker start "${KIND_ZOT_NAME}" >/dev/null
      return
    else
      return
    fi
  fi
  echo "Starting Zot container ${KIND_ZOT_NAME} on $(zot_host)"
  docker run -d --restart=always --name "${KIND_ZOT_NAME}" \
    -p "127.0.0.1:${KIND_ZOT_PORT}:${KIND_ZOT_PORT}" \
    -v "${KIND_ZOT_NAME}-data:/var/lib/registry" \
    -v "${KIND_ZOT_DIR}:/etc/zot:ro" \
    "${KIND_ZOT_IMAGE}" serve /etc/zot/config.json >/dev/null
}

# containerd configuration on the nodes, Zot's own host name and the registries pulled through it
function zot_containerd_hosts() {
  local ca_cert="${KIND_CA_CERT:-${top_level}/resources/CA.cer}"
  local host
  host="$(zot_host)"
  local ca_path="/etc/containerd/certs.d/${host}/ca.crt"
  mkdir -p "${KIND_CERTS_DIR}/${host}"
  cp "${ca_cert}" "${KIND_CERTS_DIR}/${host}/ca.crt"
  cat > "${KIND_CERTS_DIR}/${host}/hosts.toml" <<EOT
server = "https://${host}"

[host."https://${host}"]
  capabilities = ["pull", "resolve", "push"]
  ca = "${ca_path}"
EOT
  local registry
  for registry in ${KIND_ZOT_MIRRORS}; do
    mkdir -p "${KIND_CERTS_DIR}/${registry}"
    cat > "${KIND_CERTS_DIR}/${registry}/hosts.toml" <<EOT
server = "$(zot_upstream_url "${registry}")"

[host."https://${host}"]
  capabilities = ["pull", "resolve"]
  ca = "${ca_path}"
EOT
  done
}

function pre_create() {
  zot_check_settings
  zot_ensure_container
  zot_containerd_hosts
}

function post_create() {
  connect_to_kind_network "${KIND_ZOT_NAME}"
}

# Also run when the cluster already exists, applies changed settings, e.g. a new password or Zot version
function ensure() {
  zot_check_settings
  zot_ensure_container
  # The certs.d directory is mounted into the nodes, containerd reads changes without a restart
  zot_containerd_hosts
  if docker network inspect kind >/dev/null 2>&1; then
    connect_to_kind_network "${KIND_ZOT_NAME}"
  fi
}
