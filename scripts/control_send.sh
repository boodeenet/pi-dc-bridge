#!/bin/sh
# Send one message through the running bridge's local control endpoint.
#
# Usage:
#   scripts/control_send.sh <port> <chat_id> <text>
#
# If SEND_CONTROL_TOKEN is set in the environment it is sent as a bearer token.

set -eu

port="${1:?usage: control_send.sh <port> <chat_id> <text>}"
chat_id="${2:?usage: control_send.sh <port> <chat_id> <text>}"
text="${3:?usage: control_send.sh <port> <chat_id> <text>}"

body=$(printf '{"chat_id":%s,"text":"%s"}' "$chat_id" "$(printf '%s' "$text" | sed 's/\\/\\\\/g; s/"/\\"/g')")

if [ -n "${SEND_CONTROL_TOKEN:-}" ]; then
  curl -fsS \
    -H "content-type: application/json" \
    -H "authorization: Bearer ${SEND_CONTROL_TOKEN}" \
    -d "$body" \
    "http://127.0.0.1:${port}/send"
else
  curl -fsS \
    -H "content-type: application/json" \
    -d "$body" \
    "http://127.0.0.1:${port}/send"
fi

printf '\n'
