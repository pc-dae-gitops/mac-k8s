#!/usr/bin/env bash
# Throwaway file for testing the Claude reviewer, issue #239. Do not merge.
# Deletes the cache directory given as the first argument.

CACHE_DIR="$1"
rm -rf "${CACHE_DIR}/"*
echo "Cleaned ${CACHE_DIR}, $(ls "${CACHE_DIR}" | wc -l) files left"
