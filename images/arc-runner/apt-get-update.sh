#!/bin/sh

# Runs apt-get update, retrying when it fails, e.g. when Ubuntu's mirrors are part way through a sync and serve an index
# whose size or hash doesn't match the release file: "File has unexpected size ... Mirror sync in progress?". Any failed
# index download fails a try, --error-on=any, rather than apt carrying on with stale lists. It clears the package lists
# and waits longer before each retry, 30s, 60s, 90s..., so a later try can get a consistent snapshot.
# The Dockerfile bind mounts it into its RUN steps, so it isn't in the image. POSIX sh, the RUN steps' /bin/sh is dash.
# Usage: apt-get-update.sh
# APT_UPDATE_TRIES, default 5, is how many times to try, APT_UPDATE_DELAY, default 30, the seconds to wait after the
# first failure, each later wait is that much longer, and APT_LISTS_DIR, default /var/lib/apt/lists, apt's package lists.
# Version: 1.0

set -eu

tries="${APT_UPDATE_TRIES:-5}"
delay="${APT_UPDATE_DELAY:-30}"
lists="${APT_LISTS_DIR:-/var/lib/apt/lists}"

try=1
while :; do
    if apt-get update -y --error-on=any; then
        exit 0
    fi
    if [ "${try}" -ge "${tries}" ]; then
        echo "apt-get update failed ${tries} times, giving up" >&2
        exit 1
    fi
    wait=$((delay * try))
    echo "apt-get update failed, try ${try} of ${tries}, retrying in ${wait}s" >&2
    rm -rf "${lists:?}"/*
    sleep "${wait}"
    try=$((try + 1))
done
