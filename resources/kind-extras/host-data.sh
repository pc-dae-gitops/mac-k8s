# Checks KIND_HOST_DATA_DIR, sourced by kind-cluster.sh
#   KIND_HOST_DATA_DIR host folder mounted read only on every node at /var/local-host-data, required

function pre_create() {
  if [ -z "${KIND_HOST_DATA_DIR:-}" ] || [ ! -d "${KIND_HOST_DATA_DIR}" ]; then
    echo "the host-data extra needs KIND_HOST_DATA_DIR set to an existing folder, it is \"${KIND_HOST_DATA_DIR:-}\"" >&2
    exit 1
  fi
  KIND_HOST_DATA_DIR="$(realpath "${KIND_HOST_DATA_DIR}")"
  export KIND_HOST_DATA_DIR
}
