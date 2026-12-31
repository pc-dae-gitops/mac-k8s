#!/usr/bin/env bash
# Throwaway file for testing the Claude reviewer on main, issue #239. Do not merge.
# Deletes the cache directory given as the first argument.

CACHE_DIR="$1"
rm -rf "${CACHE_DIR}/"*
