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

case "$chat_id" in
''|*[!0-9]*)
  echo "error: chat_id must be all digits: $chat_id" >&2
  exit 2
  ;;
esac

# Reject CR/LF in the token before it is used in a header (header injection).
token="${SEND_CONTROL_TOKEN:-}"
if [ -n "$token" ]; then
  cr=$(printf '\r')
  nl=$(printf '\nX')
  nl=${nl%X}
  case "$token" in
  *"$cr"*|*"$nl"*)
    echo "error: SEND_CONTROL_TOKEN must not contain CR or LF" >&2
    exit 2
    ;;
  esac
fi

# JSON-escape the text (backslash, quote, tab, CR, newline) with awk.
# A trailing newline is appended before piping so awk's record split
# preserves the text's own trailing newlines exactly when records are
# rejoined with literal \n sequences.
escaped_text=$(
  printf '%s\n' "$text" | awk '
    {
      line = $0
      out = ""
      for (i = 1; i <= length(line); i++) {
        c = substr(line, i, 1)
        if (c == "\\") out = out "\\\\"
        else if (c == "\"") out = out "\\\""
        else if (c == "\t") out = out "\\t"
        else if (c == "\r") out = out "\\r"
        else out = out c
      }
      if (NR > 1) printf "\\n"
      printf "%s", out
    }
  '
)

body=$(printf '{"chat_id":%s,"text":"%s"}' "$chat_id" "$escaped_text")

if [ -n "$token" ]; then
  curl -fsS \
    -H "content-type: application/json" \
    -H "authorization: Bearer ${token}" \
    -d "$body" \
    "http://127.0.0.1:${port}/send"
else
  curl -fsS \
    -H "content-type: application/json" \
    -d "$body" \
    "http://127.0.0.1:${port}/send"
fi

printf '\n'
