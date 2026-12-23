#!/usr/bin/env bash
# Filter for diagnostic tails printed into a caller's transcript: API keys, bearer tokens and
# credential-looking assignments are masked, keeping a short prefix so the operator can still
# tell which key failed. The saved diagnostic files are left intact under the private state dir.
# The C locale: a tail can start inside a multi-byte character, and sed in a UTF-8 locale stops there.
# There an ellipsis is three bytes, so it is an alternative and not a member of the class. Two letters before
# `sk-` make a word (task-, risk-); a lone one can end an escape such as \n, %3d or a color code.
LC_ALL=C exec sed -E \
  -e 's/(^|[^a-z]|[^A-Za-z][a-z])(sk-[A-Za-z0-9]{2,6})([A-Za-z0-9_*.-]|…){6,}/\1\2…[redacted]/g' \
  -e 's/([Bb]earer )[A-Za-z0-9._~+\/-]{12,}=*/\1[redacted]/g' \
  -e 's/((api[_-]?key|token|secret|password)(\\*["'"'"'])?[[:space:]]*[:=][[:space:]]*(\\*["'"'"'])?)[^"'"'"'\\[:space:],}]{8,}/\1[redacted]/gI'
