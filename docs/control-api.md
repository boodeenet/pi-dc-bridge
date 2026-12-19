# Control API and external pi session

The bridge serves a small local HTTP API when `send_control_port` is
non-zero. It binds to `send_control_bind` (`127.0.0.1` by default) and reuses
the running `DCClient` process, so callers never touch the Delta Chat account
lock directly.

## Authentication

When `send_control_token` is set, every route requires one of:

- `Authorization: Bearer <token>`
- `x-bridge-token: <token>`

Missing or wrong credentials return `401` with
`{"ok": false, "error": "unauthorized"}`. The token is never logged or
returned in responses.

## Endpoints

### `GET /health`

Always available without auth side effects beyond the token check.

```sh
curl -sS http://127.0.0.1:4567/health
# {"ok":true}
```

### `POST /send`

Sends a text message and/or one file to an allowlisted target.

```sh
curl -sS -H 'content-type: application/json' \
  -H 'authorization: Bearer change-me' \
  -d '{"chat_id":42,"text":"hello from another shell"}' \
  http://127.0.0.1:4567/send

curl -sS -H 'content-type: application/json' \
  -d '{"address":"alice@example.org","text":"hi Alice"}' \
  http://127.0.0.1:4567/send

curl -sS -H 'content-type: application/json' \
  -d '{"chat_id":42,"file":"/path/to/report.pdf","text":"see attached"}' \
  http://127.0.0.1:4567/send
```

- Target is `chat_id` (integer or numeric string) or `address`.
- `text` is required unless a `file` is given. `file` must be an absolute,
  readable, regular file within `max_attachment_bytes`.
- Responses: `200` with
  `{"ok":true,"chat_id":<id>,"message_id":<id>}` plus `filename` and `bytes`
  for file sends; `400` for malformed requests/files; `401` for bad auth;
  `403` for non-allowlisted targets; `404` for unknown contact addresses;
  `413` for oversized files; `500` for Delta Chat send failures.
- Sends are logged with chat id, message id and character count (plus
  `filename`/`bytes`), never with the token, message body, or file contents.
- Telemetry: `[:pi_dc_bridge, :send, :outbound]` with measurements
  `%{chars, bytes}` and metadata `%{chat_id, message_id, source}` plus
  `filename` for file sends. `bytes` is `0` for text-only sends.

### `GET /inbox?chat_id=<id>&after=<seq>`

Returns messages queued for an external chat id. External chat ids are
configured with `external_chat_ids` (`--external-chat-ids` /
`EXTERNAL_CHAT_IDS` / JSON `external_chat_ids`), a comma/newline separated
string or list of numeric chat ids.

For an allowlisted incoming message whose chat id is in `external_chat_ids`,
the router marks the message seen and pushes it into a bounded in-memory
inbox instead of starting a `Chat` process, pi port, or session. Normal chat
ids keep the existing per-chat `Chat` behavior. The sender allowlist and
command gating are unchanged.

Request parameters:

- `chat_id` (required): positive integer chat id.
- `after` (required): non-negative integer sequence cursor. Use `0` for the
  first poll.

```sh
curl -sS -H 'authorization: Bearer change-me' \
  'http://127.0.0.1:4567/inbox?chat_id=43&after=0'
```

Response (`200`) shape:

```json
{
  "chat_id": 43,
  "epoch": "9f2c1d7a4b6e8c01",
  "messages": [
    {
      "seq": 1,
      "msg_id": 501,
      "text": "hello from Delta Chat",
      "sender": "alice@example.org"
    },
    {
      "seq": 2,
      "msg_id": 502,
      "text": "second message",
      "sender": "alice@example.org"
    }
  ]
}
```

Behavior:

- Each pushed message gets a monotonically increasing `seq`; `after` returns
  only messages with `seq > after` in order.
- Every chat retains only the most recent 100 messages; oldest messages are
  dropped first.
- `epoch` is a bridge-instance id. A bridge restart resets sequences and
  changes `epoch`; clients must reset `after` to `0` when `epoch` changes.
- Missing or invalid `chat_id`/`after` returns `400` with `ok: false` and a
  specific error (`missing chat_id`, `invalid chat_id`, `missing after`,
  `invalid after`).
- Wrong/missing token returns `401` when `send_control_token` is configured.
- An unavailable inbox process returns `500` (`inbox unavailable`) without
  killing the listener.
- `/health` and `/send` behavior is unchanged.
- Out of scope for external chats: progress edits/streaming, attachments, and
  address-based external mapping (mapping is by chat id only).

## External pi extension (tmux/TUI)

### Packaging and install

The repository is a pi package. `package.json` declares
`"keywords": ["pi-package"]`, `pi.extensions` points at
`extensions/deltachat-bridge.ts`, and the host package is listed in
`peerDependencies`. `extensions/deltachat-bridge.ts` lives in this repo; it is
not duplicated under `~/.pi/agent`.

Install the repo as a package and reload the interactive session:

```sh
pi install ./pi-dc-bridge
# or from a git ref:
pi install git:<repo>@<ref>
```

Then run `/reload` inside pi (or restart pi). The personal pi config
`~/.pi/agent/settings.json` only records the install source, for example:

```json
{
  "packages": ["git:<repo>@<ref>"]
}
```

### Configuration

The extension reads environment variables first, then an untracked local JSON
file (`~/.pi/agent/deltachat-bridge.json` by default; override the path with
`DELTACHAT_BRIDGE_CONFIG`). It never writes or logs the token.

Environment variables:

| Variable | Required | Notes |
| --- | --- | --- |
| `DELTACHAT_BRIDGE_URL` | no | Bridge base URL, default `http://127.0.0.1:4567` |
| `DELTACHAT_BRIDGE_TOKEN` | no | Matches `send_control_token` on the bridge |
| `DELTACHAT_BRIDGE_CHAT_ID` | yes | Mapped Delta Chat chat id (also in `external_chat_ids`) |
| `DELTACHAT_BRIDGE_POLL_MS` | no | Poll interval, default `2000` |
| `DELTACHAT_BRIDGE_NOTIFY` | no | Terminal notification level: `high`, `low` (default), `none` |
| `DELTACHAT_BRIDGE_LONG_RUN_MS` | no | Long terminal run threshold for `low`, default `60000` |
| `DELTACHAT_BRIDGE_CONFIG` | no | Local JSON config path |

Local JSON file (mode `0600`, untracked, never commit it):

```json
{
  "url": "http://127.0.0.1:4567",
  "token": "change-me",
  "chat_id": 43,
  "poll_ms": 2000,
  "notify": "low",
  "long_run_ms": 60000
}
```

`PI_DC_BRIDGE_URL`, `PI_DC_BRIDGE_TOKEN`, `PI_DC_BRIDGE_CHAT_ID`,
`PI_DC_BRIDGE_POLL_MS`, `PI_DC_BRIDGE_NOTIFY`, `PI_DC_BRIDGE_LONG_RUN_MS`,
and `PI_DC_BRIDGE_CONFIG` are accepted as aliases.

### Behavior

- On `session_start` the extension starts polling `GET /inbox` for the mapped
  chat id and stops on `session_shutdown`.
- The poll cursor `after` advances only after a successful injection. If
  `sendUserMessage` throws, the same message is retried on the next poll.
- Polling is idempotent: already-injected sequences are not injected again.
- When the response `epoch` changes, the extension resets `after` to `0` and
  refetches from the new epoch.
- Incoming text is injected into the running interactive session with
  `pi.sendUserMessage(text, { deliverAs: "steer" })` (idle starts a turn,
  busy steers). It does not open a new session or spawn a bridge `Chat`.
- The extension tracks the latest assistant text from `message_end` and, on
  `agent_settled`, posts that text to `/send` for the mapped chat id. Empty
  text is skipped and one settle produces at most one send.
- `notify` controls terminal-originated notifications only. A run that
  received an injected Delta Chat message is always answered, at every level:
  - `high`: post on every settle.
  - `low` (default): post for terminal runs only when the run duration from
    `agent_start` to `agent_settled` is at least `long_run_ms` (default
    `60000`).
  - `none`: never post for terminal runs.
- When the bridge is unavailable or returns an error, the extension does not
  crash the pi session; it writes a redacted message to stderr and retries on
  the next poll interval. Repeated identical poll failures are logged once per
  outage and suppressed until polling recovers, so a long outage does not spam
  the terminal.

### Isolated smoke test

```sh
node scripts/extension_smoke.mjs
```

The script runs a fake control API and a fake pi API and checks inbox
injection order, steer options, idempotent cursor advance, retry after a
failed injection, one-send-per-settle, notify levels (`high`, `low`, `none`),
Delta Chat replies at every level, epoch reset, outage recovery with one log
line per outage, and that the token never appears in stderr. `mix test` also runs it when `node` is on
`PATH`.

### Manual live check (tmux)

1. Configure the bridge with the mapped chat id in `external_chat_ids`, a
   non-zero `send_control_port`, and a `send_control_token`. Start the bridge.
2. Configure the extension on the pi side with the same URL/token and
   `DELTACHAT_BRIDGE_CHAT_ID` (or `~/.pi/agent/deltachat-bridge.json`).
3. Start an interactive pi session in tmux:

   ```sh
   tmux new -s pi-ext -c /path/to/pi-dc-bridge 'pi'
   ```

4. Run `/reload` (or start pi after installing the package) and confirm no
   extension load error is printed.
5. Start a long run that uses tools, for example ask pi to run a slow command
   or work through several files.
6. While it is running, send a Delta Chat message from an allowlisted address
   in the mapped chat. It should reach the same tmux pi session and steer the
   running turn; no new pi session or bridge `Chat` process should appear for
   that chat id.
7. Wait for the run to settle. Delta Chat should receive the assistant's
   final text as a reply for the mapped chat.
8. Send a second Delta Chat message while pi is idle. It should start a new
   turn in the same session (same `sessionId` shown by pi status), and the
   next settle should produce exactly one Delta Chat reply.
