#!/usr/bin/env bash
# Says whether Codex can load its configuration. An invalid .codex/config.toml makes every codex
# command, `login status` included, fail with one error line, and from outside that read as "not
# logged in" or as a failed review. Prints the line (it names the file) and exits 0 when the
# configuration does not load; prints nothing and exits 1 otherwise, or when codex is absent.
set -u
command -v codex >/dev/null 2>&1 || exit 1
LINE="$(codex login status </dev/null 2>&1 | grep -m1 '^Error loading configuration' | tr -d '\r')"
[ -n "$LINE" ] || exit 1
printf '%s\n' "$LINE"
