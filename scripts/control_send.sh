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

case "$port" in
''|*[!0-9]*)
  echo "error: port must be all digits: $port" >&2
  exit 2
  ;;
esac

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

# JSON-escape the text (backslash, quote, and all control chars
# U+0000..U+001F) with awk. NUL cannot occur in a shell argument.
# A trailing newline is appended before piping so awk's record split
# preserves the text's own trailing newlines exactly when records are
# rejoined with literal \n sequences.
escaped_text=$(
  printf '%s\n' "$text" | awk '
    BEGIN {
      for (k = 1; k < 32; k++) ctrl[sprintf("%c", k)] = sprintf("\\u%04x", k)
      ctrl[sprintf("%c", 8)] = "\\b"
      ctrl["\t"] = "\\t"
      ctrl[sprintf("%c", 12)] = "\\f"
      ctrl["\r"] = "\\r"
    }
    {
      line = $0
      out = ""
      for (i = 1; i <= length(line); i++) {
        c = substr(line, i, 1)
        if (c == "\\") out = out "\\\\"
        else if (c == "\"") out = out "\\\""
        else if (c in ctrl) out = out ctrl[c]
        else out = out c
      }
      if (NR > 1) printf "\\n"
      printf "%s", out
    }
  '
)

body=$(printf '{"chat_id":%s,"text":"%s"}' "$chat_id" "$escaped_text")

# Pass the token header through curl's stdin config (-K -) so the secret
# never appears in the curl argv, where ps could show it. Escape backslash
# and quote for the curl config string syntax.
if [ -n "$token" ]; then
  escaped_token=$(printf '%s' "$token" | sed 's/\\/\\\\/g; s/"/\\"/g')

  printf 'header = "authorization: Bearer %s"\n' "$escaped_token" |
    curl -fsS -K - \
      -H "content-type: application/json" \
      -d "$body" \
      "http://127.0.0.1:${port}/send"
else
  curl -fsS \
    -H "content-type: application/json" \
    -d "$body" \
    "http://127.0.0.1:${port}/send"
fi

printf '\n'
