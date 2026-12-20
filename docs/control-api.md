# Control API and external pi session

The bridge serves a small local HTTP API when `send_control_port` is
non-zero. It binds to `send_control_bind` (`127.0.0.1` by default) and reuses
the running `DCClient` process, so callers never touch the Delta Chat account
lock directly.

## Authentication

When `send_control_token` is set, every route except `GET /health` requires one of:

- `Authorization: Bearer <token>`
- `x-bridge-token: <token>`

Missing or wrong credentials return `401` with
`{"ok": false, "error": "unauthorized"}`. The token is never logged or
returned in responses.

## Endpoints

### `GET /health`

Always available without authentication, even when `send_control_token` is set. All other routes require auth when a token is configured.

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

- Target is `chat_id` (integer or numeric string) or `address` — exactly
  one must be supplied. Supplying both returns `400` with
  `ambiguous target: specify exactly one of chat_id or address`.
- Group chats are rejected when allowlisting is derived from a contact
  address: a `chat_id` target must be a single chat (`chatType` `Single` or
  `single`, case-insensitive) whose (non-self) contact address is
  allowlisted. A numeric chat id explicitly in the allowlist is permitted
  directly, including for groups.
- `text` is required unless a `file` is given. `file` must be an absolute,
  readable, regular file within `max_attachment_bytes`.
- Optional `session` names the external pi session the send belongs to:
  trimmed/lowercased, it must match `[a-z0-9._-]{1,32}`; an invalid or
  present-but-empty value (including an explicit JSON `null`) returns `400`
  with `{"ok":false,"error":"invalid session"}`.
  When a session is supplied and the text is non-empty after trimming, the
  text is tagged `[session] ` before truncation (file-only sends with empty
  or whitespace-only text are not tagged). Omitting `session` keeps the
  legacy unprefixed behavior.
- Text longer than `max_reply_chars` is truncated to that many characters
  plus a `… (truncated)` suffix before sending; log lines and the
  `chars` telemetry measurement reflect the truncated text actually sent
  (including any `[session] ` tag).
- Responses: `200` with
  `{"ok":true,"chat_id":<id>,"message_id":<id>}` plus `filename` and `bytes`
  for file sends, and `session` only when one was supplied; `400` for malformed requests/files; `401` for bad auth;
  `403` for non-allowlisted targets; `404` for unknown contact addresses;
  `413` for oversized files; `500` for Delta Chat send failures.
- Sends are logged with chat id, message id and character count (plus
  `filename`/`bytes`), never with the token, message body, or file contents.
- Telemetry: `[:pi_dc_bridge, :send, :outbound]` with measurements
  `%{chars, bytes}` and metadata `%{chat_id, message_id, source}` plus
  `filename` for file sends. `bytes` is `0` for text-only sends.

### `POST /inbox/register`

Registers or refreshes an external target at runtime so matching allowlisted
messages route to the inbox without editing or restarting the bridge config.
The pi extension calls this automatically for its mapped target after the first
successful poll, refreshes it at most once per minute, and re-registers
immediately after a bridge restart.

```sh
curl -sS -H 'content-type: application/json' \
  -H 'authorization: Bearer change-me' \
  -d '{"chat_id":43}' \
  http://127.0.0.1:4567/inbox/register

curl -sS -H 'content-type: application/json' \
  -H 'authorization: Bearer change-me' \
  -d '{"address":"alice@example.org"}' \
  http://127.0.0.1:4567/inbox/register
```

- Body must contain exactly one of `chat_id` (positive integer) or `address`
  (trimmed/lowercased email-style address), plus an optional `session`
  (trimmed/lowercased `[a-z0-9._-]{1,32}`; absent means the legacy
  `default` session; present-but-blank/invalid — including an explicit
  JSON `null` — returns `400` with `{"ok":false,"error":"invalid session"}`).
- Success returns `200` with `{"ok":true,"chat_id":43,"session":"default"}` or
  `{"ok":true,"address":"alice@example.org","session":"default"}` (the
  `session` always echoes the effective, normalized session).
- Missing or ambiguous targets, invalid values, and malformed JSON return
  `400`; wrong/missing token returns `401`; unavailable inbox returns `500`.
- Registrations are per session: the same target may be registered by
  several sessions at once, each with its own TTL, and unregistering one
  session never removes another's registration.
- Registrations have a 5 minute TTL, reset on every successful register call.
  They are persisted to `<data_dir>/external_registrations.json` (mode `0600`)
  in format v2 — `{"version":2,"chat_ids":{"<id>":{"<session>":<expiry_ms>}},"addresses":{"<addr>":{"<session>":<expiry_ms>}}}` —
  and unexpired entries are reloaded across bridge restarts. Entries that
  expired while the bridge was down are ignored. The pre-session format
  (a bare integer expiry per target, no `version`) is migrated on load to
  the `default` session and rewritten as v2 on the next persist; unknown
  versions are ignored safely.
- Static `external_chat_ids` / `external_chat_addresses` remain useful for the
  first start before the extension has ever registered, or after all
  registrations for the chat/address have expired (the fallback applies only
  while no runtime session is registered). The sender allowlist is still
  checked first, so registration never bypasses it.

### `POST /inbox/unregister`

Removes a runtime registration so matching messages return to normal per-chat
`Chat` handling. The pi extension calls this on `session_shutdown`; if pi dies
without shutting down, the registration expires after the 5 minute TTL.

```sh
curl -sS -H 'content-type: application/json' \
  -H 'authorization: Bearer change-me' \
  -d '{"address":"alice@example.org"}' \
  http://127.0.0.1:4567/inbox/unregister
```

- Body and response shape are the same as `POST /inbox/register`, including
  the optional per-session `session` (absent means `default`). Unregistering
  only removes that session's registration; unregistering a target/session
  that is not registered is idempotent and returns `200`.
- Persisted state is updated immediately; invalid/missing targets return `400`,
  wrong/missing token `401`, unavailable inbox `500`.

### `GET /inbox?chat_id=<id>&after=<seq>` or `GET /inbox?address=<addr>&after=<seq>`

Returns messages queued for an external chat. External chats can be mapped by
numeric chat id (`external_chat_ids`, `--external-chat-ids` /
`EXTERNAL_CHAT_IDS` / JSON `external_chat_ids`: a comma/newline separated
string or list of numeric ids) or by sender email address
(`external_chat_addresses`, `--external-chat-addresses` /
`EXTERNAL_CHAT_ADDRESSES` / JSON `external_chat_addresses`: a comma/newline
separated string or list, trimmed/lowercased and deduplicated; invalid
entries are rejected at startup with `invalid external chat address: ...`).

For an allowlisted incoming message whose chat id is in `external_chat_ids`
or whose sender address is in `external_chat_addresses`, the router marks
the message seen and pushes it into a bounded in-memory inbox keyed by the
actual chat id instead of starting a `Chat` process, pi port, or session.
Normal chats keep the existing per-chat `Chat` behavior. The sender
allowlist is always checked first; an address match never bypasses it, and
command gating is unchanged.

Request parameters — exactly one target is required:

- `chat_id`: positive integer chat id, or
- `address`: sender email address (trimmed/lowercased before lookup).
- `after` (required): non-negative integer sequence cursor. Use `0` for the
  first poll.
- `session` (optional): trimmed/lowercased `[a-z0-9._-]{1,32}` naming the
  external session whose queue to poll. Absent means the legacy `default`
  session; present-but-blank/invalid (including an explicit JSON `null` or
  empty query value) returns `400` with
  `{"ok":false,"error":"invalid session"}`. Each session has its own queue
  and cursor, so poll per session.

Supplying both `chat_id` and `address`, neither, an empty/malformed address,
or an invalid `after` returns `400`.

```sh
curl -sS -H 'authorization: Bearer change-me' \
  'http://127.0.0.1:4567/inbox?chat_id=43&after=0'

curl -sS -H 'authorization: Bearer change-me' \
  'http://127.0.0.1:4567/inbox?address=alice%40example.org&after=0'
```

Response (`200`) shape:

```json
{
  "chat_id": 43,
  "session": "default",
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

- Each pushed message gets a globally monotonically increasing `seq`
  (across chats and sessions); `after` returns only messages with
  `seq > after` from the requested session's queue, in order. The response
  always carries `session` (`default` when omitted).
- Every `(chat_id, session)` queue retains only the most recent 100
  messages; oldest messages are dropped first.
- `epoch` is a bridge-instance id. A bridge restart resets sequences and
  changes `epoch`; clients must reset `after` to `0` when `epoch` changes.
- The `address` form uses existing-only lookup (`lookup_contact_id_by_addr`,
  then `get_chat_id_by_contact_id`): it never calls
  `create_chat_by_contact_id` (only `POST /send` by address may create a
  chat). If no contact/chat exists for the address yet, it returns `200`
  with `{"chat_id": null, "session": <session>, "epoch": <epoch>, "messages": []}`
  so clients can keep polling before the first message arrives.
- Missing/invalid parameters return `400` with `ok: false` and a specific
  error (`missing chat_id or address`, `invalid chat_id`, `invalid address`,
  `missing after`, `invalid after`, `invalid session`, or an
  ambiguous-target error when both `chat_id` and `address` are given).
- Wrong/missing token returns `401` when `send_control_token` is configured.
- An unavailable inbox process returns `500` (`inbox unavailable`) without
  killing the listener.
- Attachments to external chats are not pushed to the inbox: the router
  marks the message seen and replies `attachments are not supported in
  external chats`. Progress edits/streaming for external chats remain out
  of scope.

### Routing between named sessions in one chat

Several named external sessions can share one Delta Chat chat. The router
computes the chat's active sessions from unexpired runtime registrations
for the chat id or sender address, sorted ascending. Static
`external_chat_ids` / `external_chat_addresses` entries are a fallback
only: they count as the legacy `default` session solely when no runtime
session is registered for the chat/address. Once any runtime session is
registered, only the runtime sessions are active (register `default`
explicitly to keep legacy routing alongside named sessions), and then:

- `@<session> <text>` pushes the stripped text to that session's queue
  (no `Chat`/pi process is started). Legacy sessions are addressed as
  `@default`. A `@<token>` with no following text replies
  `Usage: @<session> <text>`.
- An unknown `@<session>` (including a malformed leading `@token`) is not
  guessed at: the bridge replies
  `Unknown session "<name>". Active sessions: <list>.`
- Exact `/sessions` replies `Active sessions: default, work` and pushes
  nothing. (`Active sessions: none` is a defensive/race-only reply: routing
  here normally implies a static fallback or a live registration, so an
  empty active list can only occur if registrations expire between the
  external-chat check and routing, or the inbox is unavailable.)
- Unprefixed text is pushed only when exactly one session is active. With
  none (defensive/race-only, as above) it replies `No active sessions. Prefix messages with @<session> <text> or send /sessions.`;
  with several it replies `Multiple active sessions: <list>. Prefix messages with @<session> <text>.`
  and pushes nothing.

Replies to `@<session>` sends are tagged by the bridge, not the extension:
`POST /send` with a `session` prefixes non-empty text `[session] ` before
truncation, logging and telemetry.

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
| `DELTACHAT_BRIDGE_CHAT_ADDRESS` | one of address/chat id | Mapped sender address (also in bridge `external_chat_addresses`); preferred over the chat id within a source |
| `DELTACHAT_BRIDGE_CHAT_ID` | one of address/chat id | Mapped Delta Chat chat id (also in `external_chat_ids`); fallback when no address is configured |
| `DELTACHAT_BRIDGE_POLL_MS` | no | Poll interval, default `2000` |
| `DELTACHAT_BRIDGE_NOTIFY` | no | Terminal notification level: `high`, `low` (default), `none` |
| `DELTACHAT_BRIDGE_LONG_RUN_MS` | no | Long terminal run threshold for `low`, default `60000` |
| `DELTACHAT_BRIDGE_CONFIG` | no | Local JSON config path |
| `DELTACHAT_BRIDGE_STATE` | no | Local state file path for the persisted inbox cursor (alias `PI_DC_BRIDGE_STATE`); default `~/.pi/agent/deltachat-bridge-state.<session>.json` (see Behavior) |
| `DELTACHAT_BRIDGE_SESSION` | no | Named external session for this pi process: trimmed/lowercased `[a-z0-9._-]{1,32}` (alias `PI_DC_BRIDGE_SESSION`); unset keeps legacy `default` behavior and sends no `session` field |
| `PI_DC_BRIDGE_SESSION` | no | Alias of `DELTACHAT_BRIDGE_SESSION` |

Local JSON file (mode `0600`, untracked, never commit it):

```json
{
  "url": "http://127.0.0.1:4567",
  "token": "change-me",
  "address": "alice@example.org",
  "session": "work",
  "poll_ms": 2000,
  "notify": "low",
  "long_run_ms": 60000
}
```

The file may use `address`, `chat_address`, or `chatAddress` for the mapped
address, or `chat_id` for the fallback chat-id form. Precedence: environment
over file (as a source), and within a source an address wins over a chat id.
Configured addresses are trimmed/lowercased before polling and sending.
The optional session name uses the file keys `session`, `session_name`, or
`sessionName`, or the `DELTACHAT_BRIDGE_SESSION` / `PI_DC_BRIDGE_SESSION`
environment variables (environment wins over file). It is trimmed and
lowercased and must match `[a-z0-9._-]{1,32}`; an invalid name logs
`ignoring invalid session name; using legacy mode` to stderr and falls back
to legacy (unnamed/`default`) behavior. An explicitly configured `"default"`
is still sent as a session.

`PI_DC_BRIDGE_URL`, `PI_DC_BRIDGE_TOKEN`, `PI_DC_BRIDGE_CHAT_ADDRESS`,
`PI_DC_BRIDGE_CHAT_ID`, `PI_DC_BRIDGE_POLL_MS`, `PI_DC_BRIDGE_NOTIFY`,
`PI_DC_BRIDGE_LONG_RUN_MS`, `PI_DC_BRIDGE_CONFIG`,
`PI_DC_BRIDGE_STATE`, and `PI_DC_BRIDGE_SESSION` are accepted as aliases.

### Behavior

- On `session_start` the extension starts polling `GET /inbox` for the mapped
  target (`?address=...` when address-configured, otherwise `?chat_id=...`)
  and stops on `session_shutdown`. A `200` response with `"chat_id": null`
  (address not seen yet) is accepted and simply yields no messages.
- After a successful poll the extension calls `POST /inbox/register` for the
  mapped target when no successful registration happened in the last 60
  seconds, and re-registers immediately after an epoch change. On
  `session_shutdown` it calls `POST /inbox/unregister`. If pi crashes, the
  registration expires after 5 minutes without refresh. Static
  `external_chat_ids` / `external_chat_addresses` remain the fallback
  (`default`) before the extension has ever registered or after all
  registrations expire — only while no runtime session is registered.
- The poll cursor `after` advances only after a successful injection —
  immediately on success, even if `session_shutdown` raced the injection, so
  a restarted session does not reinject it. If `sendUserMessage` throws, the
  same message is retried on the next poll. A registration that completes
  after shutdown is unregistered again before the poll returns, so shutdown
  cannot leave a lingering registration.
- Polling is idempotent: already-injected sequences are not injected again.
- The extension persists the per-target inbox `epoch`/`after` cursor to a
  local state file (`DELTACHAT_BRIDGE_STATE` / `PI_DC_BRIDGE_STATE`, default
  `~/.pi/agent/deltachat-bridge-state.<session>.json`, where `<session>` is
  the configured session or `default`), keyed by the mapped address
  (preferred) or chat id plus `|<session>` (e.g. `chat_id:42|work`; legacy
  keys without a suffix load as `|default`). The default per-session state
  files are safe for concurrent sessions. An explicit state path is used
  verbatim but still keys per session; however, processes sharing one
  explicit file can clobber each other (each writes its whole in-memory
  map), so a shared explicit path is only safe for sequential use — give
  concurrent processes distinct paths. Writes are
  atomic (temp file + rename in the same directory) with mode `0600` and
  never contain the token. On reload the first poll resumes the saved cursor
  when the bridge epoch is unchanged, so already-seen messages are not
  refetched or reinjected; a missing, malformed, or incompatible state file
  is ignored safely and polling starts from `after=0`. When the new default
  per-session file is missing but the legacy
  `~/.pi/agent/deltachat-bridge-state.json` exists, it is migrated once
  into `...state.default.json` (keys rewritten with `|default`).
- When a session is configured the extension sends it on every request —
  `GET /inbox?...&session=...`, register/unregister bodies, and every
  `/send` (replies and terminal notifications) — without ever prefixing
  text itself (the bridge applies the `[session] ` tag). Without a
  configured session no `session` field is sent anywhere (legacy mode).
- When the response `epoch` changes, the extension resets `after` to `0` and
  refetches from the new epoch (including when the epoch changed while the
  extension was reloaded).
- Incoming text is injected into the running interactive session with
  `pi.sendUserMessage(text, { deliverAs: "steer" })` (idle starts a turn,
  busy steers). It does not open a new session or spawn a bridge `Chat`.
- The extension tracks the latest assistant text from `message_end` and, on
  `agent_settled`, posts that text to `/send` for the mapped target (`address`
  or `chat_id`). Empty text is skipped and one settle produces at most one
  send.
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
failed injection, no reinjection when shutdown races an injection, cleanup
of a registration that completes after shutdown, one-send-per-settle,
notify levels (`high`, `low`, `none`), Delta Chat replies at every level,
registration, re-registration after an
epoch change, unregister on shutdown, epoch reset, cursor persistence across
an extension reload with the same epoch (no reinjection) and after an epoch
change (refetch from 0), state-file mode `0600` with no token, safe fallback
on malformed state, outage recovery with one log
line per outage, named-session wiring (env/file keys, normalization,
invalid-name legacy fallback, `session` on register/unregister/inbox/send),
per-session default state files that do not clobber each other, legacy
state-file migration to `...state.default.json`, an explicit shared state
file keeping per-session cursor keys under sequential use, and that the
token never appears in stderr. `mix test` also runs it when `node` is on `PATH`.

### Manual live check (tmux)

1. Configure the bridge with a non-zero `send_control_port` and a
   `send_control_token`. Optionally preconfigure the mapped chat id in
   `external_chat_ids` (or address in `external_chat_addresses`) as a
   cold-start fallback; otherwise the extension registers the target at
   runtime. Start the bridge.
2. Configure the extension on the pi side with the same URL/token and
   `DELTACHAT_BRIDGE_CHAT_ADDRESS` (or `DELTACHAT_BRIDGE_CHAT_ID`), or
   `~/.pi/agent/deltachat-bridge.json`.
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
