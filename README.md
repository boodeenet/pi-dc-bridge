# pi-dc-bridge

Two-way Delta Chat <-> pi bridge as an Elixir/OTP service.

The bridge owns a `deltachat-rpc-server` process over JSON-RPC, runs one
`pi --mode rpc` process per Delta Chat chat, and keeps each chat's working
directory, queue, steering mode and run state isolated. It also exposes a
local HTTP control path for outbound sends that reuses the running Delta Chat
connection.

## Requirements

- Erlang/OTP 28+ and Elixir 1.19+ (stdlib JSON, no Hex dependencies)
- `deltachat-rpc-server` on `PATH` or set `--dc-server` / `DC_SERVER`
- `pi` (the pi coding agent) on `PATH` or set `--pi` / `PI_BIN`

## Getting started

From the repository root, create a config file outside the repo:

```sh
cat > ~/pi-dc-bridge-config.json <<'JSON'
{
  "addr": "bridge@example.org",
  "password": "secret",
  "allowlist": "alice@example.org",
  "default_cwd": "/path/to/your/project",
  "send_control_port": 4567,
  "send_control_token": "change-me"
}
JSON
chmod 600 ~/pi-dc-bridge-config.json
```

Use `"backup": "/path/to/profile.backup"` instead of `"password"` for
chatmail profiles. Then start the bridge:

```sh
mix run --no-halt -- --config ~/pi-dc-bridge-config.json
```

On first start the bridge creates a Delta Chat account (or imports the backup),
persists the account id under `data_dir`, and logs
`deltachat rpc server ready account_id=...`. Check the local control endpoint:

```sh
curl -sS http://127.0.0.1:4567/health
```

Send a Delta Chat message to `bridge@example.org` from an allowlisted address
and the bridge replies in the same chat. The bot only answers allowlisted
addresses or numeric chat ids.

Keep the directory you start the bridge from stable: `deltachat-rpc-server`
stores its account database in `accounts/` under the process current
directory. `data_dir` stores `account.id`; it does not move the Delta Chat
account database. `accounts/` is ignored by git.

## Configuration

Precedence: CLI flags > environment variables > JSON config file > defaults.
The config file is read from `--config` or `PI_DC_CONFIG`. `config.json` is
written with mode `0600` and secrets are redacted from `inspect/1` output and
logs.

The old Node bridge config shape (`dc: {addr, password|backup}`, `allow`,
`projectCwd`, `piBin`, `piArgs`, `ack`, `maxReplyChars`) is accepted as
aliases. Legacy `dc.send_control_port` / `dc.send_control_bind` /
`dc.send_control_token` are likewise lifted to the flat keys. Flat snake_case
keys above take precedence; legacy `piArgs` are extra arguments after
`--mode rpc`.

| Flag | Env | Config key | Default | Notes |
| --- | --- | --- | --- | --- |
| `--addr` | `DC_ADDR` | `addr` | required | Delta Chat email address |
| `--password` | `DC_PASSWORD` | `password` | | Required unless `--backup` is set |
| `--backup` | `DC_BACKUP` | `backup` | | Path to a Delta Chat backup to import |
| `--allowlist` | `DC_ALLOWLIST` | `allowlist` | required | Comma separated addresses, or numeric chat ids |
| `--allow` | `DC_ALLOW` | | | Alias for `--allowlist` |
| `--data-dir` | `DATA_DIR` | `data_dir` | `data` | Stores `account.id`; created if missing |
| `--dc-server` | `DC_SERVER` | `dc_server` | `deltachat-rpc-server` | Executable path or name |
| `--pi` | `PI_BIN` | `pi_bin` | `pi` | Executable path or name |
| `--pi-args` | `PI_ARGS` | `pi_args` | `--mode rpc` | Quoted args string in env/flag/config |
| `--cwd` | `DEFAULT_CWD` | `default_cwd` | `.` | Default per-chat working directory |
| `--progress-debounce-ms` | `PROGRESS_DEBOUNCE_MS` | `progress_debounce_ms` | `2000` | Delay before the first progress message |
| `--progress-min-interval-ms` | `PROGRESS_MIN_INTERVAL_MS` | `progress_min_interval_ms` | `1000` | Minimum gap between progress edits |
| `--max-reply-chars` | `MAX_REPLY_CHARS` | `max_reply_chars` | `4000` | Replies longer than this are truncated |
| `--max-attachment-bytes` | `MAX_ATTACHMENT_BYTES` | `max_attachment_bytes` | `10485760` | Positive integer max size for inbound attachments and outbound `/send` files (legacy alias `maxAttachmentBytes`) |
| `--steer-mode` | `STEER_MODE` | `steer_mode` | `steer` | `steer`, `follow_up`, or `queue` |
| `--send-control-port` | `SEND_CONTROL_PORT` | `send_control_port` | `4567` | `0` disables the local control endpoint |
| `--send-control-bind` | `SEND_CONTROL_BIND` | `send_control_bind` | `127.0.0.1` | Bind address for the control endpoint |
| `--send-control-token` | `SEND_CONTROL_TOKEN` | `send_control_token` | | Optional bearer/`x-bridge-token` secret |
| `--metrics-port` | `METRICS_PORT` | `metrics_port` | `0` | Prometheus metrics port; `0` disables the metrics endpoint |
| `--metrics-bind` | `METRICS_BIND` | `metrics_bind` | `127.0.0.1` | Bind address for the metrics endpoint (loopback by default) |
| `--log-level` | `LOG_LEVEL` | `log_level` | `info` | Logger level |
| `--ack` / `--no-ack` | `ACK_ENABLED` | `ack_enabled` | `true` | Replies `Queued.` for queued messages |
| `--config` | `PI_DC_CONFIG` | | | JSON config file path |
| | | `commands` | all built-ins | Global command allowlist: `/cd`, `/pwd`, `/abort`, `/stop`, `/mode`, `/new`, `/model`, `/status`, `/help` |
| | | `chats` | `{}` | Per-chat routing map keyed by numeric chat id or sender address; values may set `cwd`, `mode`, `commands` |
| `--external-chat-ids` | `EXTERNAL_CHAT_IDS` | `external_chat_ids` | empty | Comma separated string or list of numeric chat ids routed to the external pi session inbox instead of spawning a `Chat`/pi process |
| `--external-chat-addresses` | `EXTERNAL_CHAT_ADDRESSES` | `external_chat_addresses` | empty | Comma/newline separated string or list of sender addresses (trimmed/lowercased) whose allowlisted messages are routed to the external pi session inbox regardless of chat id |

Example `config.json` (keep it mode `0600`; it may contain the password):

```json
{
  "addr": "bridge@example.org",
  "password": "secret",
  "allowlist": "alice@example.org,42",
  "data_dir": "./data",
  "dc_server": "deltachat-rpc-server",
  "pi_bin": "pi",
  "pi_args": ["--mode", "rpc"],
  "default_cwd": "/path/to/your/project",
  "steer_mode": "steer",
  "progress_debounce_ms": 2000,
  "progress_min_interval_ms": 1000,
  "max_reply_chars": 4000,
  "max_attachment_bytes": 10485760,
  "send_control_port": 4567,
  "send_control_bind": "127.0.0.1",
  "send_control_token": "change-me",
  "metrics_port": 9100,
  "metrics_bind": "127.0.0.1",
  "log_level": "info",
  "commands": ["/cd", "/pwd", "/abort", "/stop", "/mode", "/new", "/model", "/status", "/help"],
  "external_chat_ids": [43],
  "external_chat_addresses": ["alice@example.org"],
  "chats": {
    "42": {"cwd": "/path/to/group-work", "mode": "queue", "commands": ["/pwd", "/mode", "/abort", "/stop", "/help"]},
    "alice@example.org": {"cwd": "/path/to/alice-work", "mode": "follow_up"}
  }
}
```

Validation fails with specific messages for missing `addr`, missing
`password`/`backup`, bad executable/backup/cwd/data paths, and an empty
allowlist. `commands` may be a list or a comma/newline string; each token is
lowercased, must start with `/`, must be a built-in command, and the list must
be non-empty. `chats` must be an object keyed by a numeric chat id or an
address (trimmed/lowercased); each value may only set `cwd` (an existing
directory), `mode` (`steer`, `follow_up`, or `queue`), and `commands` (a
subset of the global `commands`). Per-chat precedence is numeric chat-id
entry, then address entry, then `default_cwd`/`steer_mode`/global `commands`
(per field). `external_chat_ids` accepts a comma/newline string or a list and
rejects non-integer entries. `external_chat_addresses` accepts a
comma/newline string (or JSON list string) or a list, trims/lowercases and
deduplicates entries, and rejects invalid entries with
`invalid external chat address: ...`. Editing
`chats`/`commands`/`external_chat_ids`/`external_chat_addresses` requires a
restart. Unknown top-level
keys are ignored, so the legacy Node config shape (including `runTimeoutMs`)
still loads unchanged. On first run the bridge creates an account, calls
`add_or_update_transport`, optionally imports a backup, and calls `start_io`.
The account id is persisted in `data_dir/account.id` (`0600`) and reused on
restart.

## Chat behavior

- `/cd <path>` changes the working directory for that chat only (restarts that
  chat's pi process; refused while running), `/pwd` shows it.
- `/mode steer|follow_up|queue` overrides the global steering mode for that
  chat. While a chat is running, a new message goes to pi `steer` (default),
  `follow_up`, or the local queue.
- `/abort` maps to pi `abort`; `/stop` maps to pi `clear_queue` and clears the
  local queue.
- `/new` starts a new pi session while idle (refused while running), `/model` lists models or sets one for that chat only (`/model <provider> <modelId>`, reapplied after pi restart/`/cd`), `/status` shows chat id, cwd, mode, status, model, queue length and pi session info, and `/help` lists the commands supported in that chat.
- Commands are gated per chat: a chat's supported commands are its `chats` entry's `commands` if set, otherwise the global `commands` (validated as a subset). Unknown commands and known-but-disallowed commands get distinct replies listing the supported set. The sender allowlist is unchanged.
- Messages from addresses (or numeric chat ids) not in the allowlist are
  ignored. Allowed messages are marked seen. Replies are truncated to
  `max_reply_chars`.
- Attachments: messages with a `file` are accepted even with an empty caption
  (commands with attachments are rejected with `commands do not accept attachments`).
  Allowlisted attachments are downloaded via `download_full_message`/`save_msg_file`
  and stored under `<data_dir>/attachments/chat_<chat_id>/<msg_id>_<sanitized-filename>`
  (traversal in the original filename is stripped; only `[A-Za-z0-9._-]` remains).
  Files larger than `max_attachment_bytes` are rejected in chat
  (`attachment too large: ...`) and download failures reply
  `attachment download failed: ...` without crashing the chat. The prompt text
  gets `Attachment saved at: <path>` appended; image attachments
  (`image/*`) are also passed to pi as `images` (base64 `data` + `mimeType`)
  on `prompt`, `steer`, and `follow_up`, including queued messages. Non-images
  are referenced by path only.
- External chats: allowlisted messages for a chat id in `external_chat_ids`
  or from a sender address in `external_chat_addresses` are marked seen and
  pushed into a bounded in-memory inbox keyed by the actual chat id instead
  of starting a `Chat`, pi port or session. The allowlist (checked first) and
  command gating are unchanged for normal chats. See
  [docs/control-api.md](docs/control-api.md) for `GET /inbox` (by `chat_id` or
  by `address`) and the pi extension that consumes it.
- Progress: one message per run is created on the debounce timer from text
  deltas and tool call names, then updated with `send_edit_request` at the
  capped edit rate and finalized at `message_end` / `agent_settled`. Runs
  shorter than the debounce skip progress and send only the final reply.
- A dead pi process restarts only the chat that owned it; other chats keep
  their own pi processes and state. Crash and error messages are surfaced in
  the chat.

## Release

Build the release:

```sh
MIX_ENV=prod mix release pi_dc_bridge
```

Start it with the same kind of environment the service uses:

```sh
cd /path/to/pi-dc-bridge-run
RELEASE_COOKIE="$(cat /path/to/cookie)" \
PI_DC_CONFIG=/path/to/config.json \
LOG_FILE=/path/to/bridge.log \
/path/to/pi_dc_bridge/bin/pi_dc_bridge start
```

The release includes `bin/pi_dc_bridge` and `rel/env.sh.eex` defaults for a
named node and `RELEASE_COOKIE`. Stop it with `bin/pi_dc_bridge stop` using the
same `RELEASE_COOKIE` and node name. Keep the release working directory stable
for the same reason as above: `accounts/` is created relative to it.

Platform-specific service instructions are in
[docs/freebsd.md](docs/freebsd.md) for the bundled FreeBSD rc.d script and
`daemon(8)`.

### Introspection

- Attach a shell to the running node: `bin/pi_dc_bridge remote` (same node
  name and `RELEASE_COOKIE`). From there `:observer.start()` opens the OTP
  observer if a GUI is available, or use `:observer_backend` / `:sys.get_state`
  on `PiDcBridge.Supervisor` children.
- Per-chat process state: `Registry.lookup(PiDcBridge.ChatRegistry, {:chat,
  chat_id})` then `PiDcBridge.Chat.info(pid)`.
- Telemetry events (local bus in `PiDcBridge.Telemetry`, attach with
  `PiDcBridge.Telemetry.attach(id, fn event, measurements, metadata -> ... end)`):
  - `[:pi_dc_bridge, :run, :start]`
  - `[:pi_dc_bridge, :run, :stop]` with `%{duration_ms: ...}`
  - `[:pi_dc_bridge, :run, :failure]`
  - `[:pi_dc_bridge, :dc, :error]`
  - `[:pi_dc_bridge, :send, :outbound]`

### Smoke test

`scripts/smoke.exs` drives the real `deltachat-rpc-server` and real
`pi --mode rpc` through the bridge clients, sends pi's reply through Delta
Chat to `SMOKE_CHAT_ID`, and reads the message back:

```sh
SMOKE_CHAT_ID=42 DC_ADDR=bridge@example.org DC_PASSWORD='...' \
  DC_ALLOWLIST=alice@example.org mix run scripts/smoke.exs
```

## Outbound send control path

When `send_control_port` is non-zero the bridge serves a small HTTP endpoint on
the bind address (`127.0.0.1` by default). It reuses the running `DCClient`
process, so it never fights the Delta Chat account lock.

```sh
curl -sS http://127.0.0.1:4567/health

# Target by allowlisted chat id or allowlisted address
curl -sS -H 'content-type: application/json' \
  -H 'authorization: Bearer change-me' \
  -d '{"chat_id":42,"text":"hello from another shell"}' \
  http://127.0.0.1:4567/send

curl -sS -H 'content-type: application/json' \
  -d '{"address":"alice@example.org","text":"hi Alice"}' \
  http://127.0.0.1:4567/send
```

While `send_control_port` is non-zero the same server also exposes
`GET /inbox?chat_id=<id>&after=<seq>` or, for address-keyed external chats,
`GET /inbox?address=<addr>&after=<seq>` (exactly one target) for external pi
sessions. It uses `send_control_token` when configured and returns the chat's
epoch plus fields `seq`, `msg_id`, `text`, `sender` for each message. The
address form resolves to the sender's existing chat only — it never creates
a chat — and returns `200` with `"chat_id": null` and no messages until that
chat exists. See [docs/control-api.md](docs/control-api.md).

With an optional file (absolute, readable, regular file within
`max_attachment_bytes`; `text` optional when a file is given):

```sh
curl -sS -H 'content-type: application/json' \
  -d '{"chat_id":42,"file":"/path/to/report.pdf","text":"see attached"}' \
  http://127.0.0.1:4567/send
```

Relative, missing, non-regular or unreadable files are rejected with 400;
oversize files with 413 (`file exceeds max_attachment_bytes`). The filename
sent is the file's basename.

## External pi session extension (tmux/TUI)

The repo is a pi package (`keywords: ["pi-package"]`, `pi.extensions` in
`package.json`). Install it from the repo or a git ref and reload:

```sh
pi install ./pi-dc-bridge
# or: pi install git:<repo>@<ref>
```

Then run `/reload` in the interactive pi session. The personal
`~/.pi/agent/settings.json` only references the install source; do not copy
the extension into `~/.pi/agent/extensions/`.

Configure the extension with env vars or an untracked local JSON file
(`~/.pi/agent/deltachat-bridge.json`, override path with
`DELTACHAT_BRIDGE_CONFIG`):

```sh
export DELTACHAT_BRIDGE_URL=http://127.0.0.1:4567
export DELTACHAT_BRIDGE_TOKEN=change-me        # optional
export DELTACHAT_BRIDGE_CHAT_ADDRESS=alice@example.org  # mapped sender address (preferred)
# or: export DELTACHAT_BRIDGE_CHAT_ID=43        # mapped Delta Chat chat id (fallback)
export DELTACHAT_BRIDGE_NOTIFY=low             # high, low (default), none
export DELTACHAT_BRIDGE_LONG_RUN_MS=60000      # low-level terminal threshold
```

```json
{
  "url": "http://127.0.0.1:4567",
  "token": "change-me",
  "address": "alice@example.org",
  "poll_ms": 2000,
  "notify": "low",
  "long_run_ms": 60000
}
```

The file may also use `chat_address` or `chatAddress` for the address, or
`chat_id` instead of an address. Environment variables take precedence over
the file, and within either source an address wins over a chat id; the
`PI_DC_BRIDGE_CHAT_ADDRESS` / `PI_DC_BRIDGE_CHAT_ID` aliases work too. When
address-targeted, the extension polls `/inbox?address=...` and replies with
`POST /send {"address": ..., "text": ...}`; otherwise it uses the `chat_id`
forms.

Keep the local config private and untracked; the token is never logged or
committed. The extension polls `/inbox` on the configured interval, advances
`after` only after a successful injection, and resets its cursor when the
inbox `epoch` changes after a bridge restart. Incoming text is injected with
`pi.sendUserMessage(text, { deliverAs: "steer" })`, so it starts a turn when
idle and steers a busy run. It tracks the latest assistant text from
`message_end` and, on `agent_settled`, posts that text to `/send` for the
mapped chat id once per settle; empty text is skipped.

The `notify` level applies to terminal-originated runs only. Runs that
received a Delta Chat message are always answered at every level.

- `high`: notify on every settle.
- `low` (default): notify for terminal runs only when they last at least
  `long_run_ms` (default 60000).
- `none`: never notify for terminal runs.

When the bridge is unavailable the extension keeps the pi session alive,
retries on the next poll interval, and logs the failure to stderr without
secrets. Repeated identical poll failures are suppressed until polling
recovers, so a long outage does not spam the terminal.

Isolated smoke test (fake control API and fake pi, no real Delta Chat/model):

```sh
node scripts/extension_smoke.mjs
```

The manual live check and the full HTTP API are documented in
[docs/control-api.md](docs/control-api.md).

## Metrics

When `metrics_port` is non-zero the bridge serves Prometheus metrics on the
bind address (`127.0.0.1` by default, so loopback only unless you change
`metrics_bind`). The endpoint is fed by the local telemetry events and
exports these counters:

- `pi_dc_bridge_run_started_total`
- `pi_dc_bridge_run_completed_total`
- `pi_dc_bridge_run_duration_ms_sum`
- `pi_dc_bridge_run_duration_ms_count`
- `pi_dc_bridge_run_failed_total`
- `pi_dc_bridge_outbound_sends_total`
- `pi_dc_bridge_outbound_chars_total`
- `pi_dc_bridge_outbound_bytes_total`
- `pi_dc_bridge_dc_errors_total`

```sh
curl -sS http://127.0.0.1:9100/metrics
```

`GET /metrics` returns HTTP 200 with content type
`text/plain; version=0.0.4; charset=utf-8`; any other method or path returns
404. `metrics_port: 0` (the default) disables the endpoint entirely.

`scripts/control_send.sh <port> <chat_id> <text>` wraps the same call. Targets
must be in the allowlist: numeric chat ids only when that id is allowlisted or
the chat is a single chat whose contact address is allowlisted; addresses only
when listed in the allowlist and known as a contact. Groups are rejected unless
their numeric chat id is explicitly allowlisted. Sends are logged with the
chat id, message id and character count (plus `filename`/`bytes` for file sends),
never with the token, message body, or file contents. Outbound telemetry
`[:pi_dc_bridge, :send, :outbound]` measurements are `%{chars, bytes}` (bytes is
0 for text-only sends) with metadata `%{chat_id, message_id, source}` plus
`filename` for file sends.

## Tests

```sh
mix test
```

The suite uses fake Delta Chat JSON-RPC and fake pi JSONL servers in
`test/support/` and covers config validation, DC setup/polling/serialization,
pi events and commands, per-chat isolation/queueing/steering/crash restart,
progress edits, telemetry, metrics, the send control endpoint, external chat
routing and inbox retention/ordering/epoch/auth/errors, plus the isolated
extension smoke test when `node` is available.
