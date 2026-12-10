#!/usr/bin/env bash
# Print the first configuration error from `codex login status`. Exit 0 if found, otherwise 1.
set -u
command -v codex >/dev/null 2>&1 || exit 1
LINE="$(codex login status </dev/null 2>&1 | grep -m1 '^Error loading configuration' | tr -d '\r')"
[ -n "$LINE" ] || exit 1
printf '%s\n' "$LINE"
