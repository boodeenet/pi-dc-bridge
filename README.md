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

## Configuration

Precedence: CLI flags > environment variables > JSON config file > defaults.
The config file is read from `--config` or `PI_DC_CONFIG`. `config.json` is
written with mode `0600` and secrets are redacted from `inspect/1` output and
logs.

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
| `--steer-mode` | `STEER_MODE` | `steer_mode` | `steer` | `steer`, `follow_up`, or `queue` |
| `--send-control-port` | `SEND_CONTROL_PORT` | `send_control_port` | `4567` | `0` disables the local control endpoint |
| `--send-control-bind` | `SEND_CONTROL_BIND` | `send_control_bind` | `127.0.0.1` | Bind address for the control endpoint |
| `--send-control-token` | `SEND_CONTROL_TOKEN` | `send_control_token` | | Optional bearer/`x-bridge-token` secret |
| `--log-level` | `LOG_LEVEL` | `log_level` | `info` | Logger level |
| `--ack` / `--no-ack` | `ACK_ENABLED` | `ack_enabled` | `true` | Replies `Queued.` for queued messages |
| `--config` | `PI_DC_CONFIG` | | | JSON config file path |

Example `config.json` (keep it mode `0600`; it may contain the password):

```json
{
  "addr": "bridge@example.org",
  "password": "secret",
  "allowlist": "alice@example.org,42",
  "data_dir": "/var/db/pi_dc_bridge",
  "dc_server": "/usr/local/bin/deltachat-rpc-server",
  "pi_bin": "/usr/local/bin/pi",
  "pi_args": ["--mode", "rpc"],
  "default_cwd": "/home/djinn/work",
  "steer_mode": "steer",
  "progress_debounce_ms": 2000,
  "progress_min_interval_ms": 1000,
  "max_reply_chars": 4000,
  "send_control_port": 4567,
  "send_control_bind": "127.0.0.1",
  "send_control_token": "change-me",
  "log_level": "info"
}
```

Validation fails with specific messages for missing `addr`, missing
`password`/`backup`, bad executable/backup/cwd/data paths, and an empty
allowlist. On first run the bridge creates an account, calls
`add_or_update_transport`, optionally imports a backup, and calls `start_io`.
The account id is persisted in `data_dir/account.id` (`0600`) and reused on
restart.

Run locally:

```sh
mix run --no-halt -- --addr bridge@example.org --password '...' --allowlist alice@example.org
```

## Chat behavior

- `/cd <path>` changes the working directory for that chat only (restarts that
  chat's pi process; refused while running), `/pwd` shows it.
- `/mode steer|follow_up|queue` overrides the global steering mode for that
  chat. While a chat is running, a new message goes to pi `steer` (default),
  `follow_up`, or the local queue.
- `/abort` maps to pi `abort`; `/stop` maps to pi `clear_queue` and clears the
  local queue.
- Messages from addresses (or numeric chat ids) not in the allowlist are
  ignored. Allowed messages are marked seen. Replies are truncated to
  `max_reply_chars`.
- Progress: one message per run is created on the debounce timer from text
  deltas and tool call names, then updated with `send_edit_request` at the
  capped edit rate and finalized at `message_end` / `agent_settled`. Runs
  shorter than the debounce skip progress and send only the final reply.
- A dead pi process restarts only the chat that owned it; other chats keep
  their own pi processes and state. Crash and error messages are surfaced in
  the chat.

## Release and service

Build the release in the jail:

```sh
MIX_ENV=prod mix release pi_dc_bridge
```

The release includes `bin/pi_dc_bridge`, `rel/env.sh.eex` defaults for a named
node and `RELEASE_COOKIE`, and the rc.d script at
`_build/prod/rel/pi_dc_bridge/etc/rc.d/pi_dc_bridge` (overlay source:
`rel/overlays/etc/rc.d/pi_dc_bridge`). Install the release (for example under
`/usr/local/pi_dc_bridge`), copy the rc.d script to `/usr/local/etc/rc.d/`,
create the config and cookie files, and enable it:

```sh
mkdir -p /usr/local/etc/pi_dc_bridge /var/log/pi_dc_bridge
install -m 600 config.json /usr/local/etc/pi_dc_bridge/config.json
# cookie used for distributed Erlang remote access
openssl rand -hex 32 > /usr/local/etc/pi_dc_bridge/cookie
chmod 600 /usr/local/etc/pi_dc_bridge/cookie

cp _build/prod/rel/pi_dc_bridge/etc/rc.d/pi_dc_bridge /usr/local/etc/rc.d/
sysrc pi_dc_bridge_enable=YES
sysrc pi_dc_bridge_dir=/usr/local/pi_dc_bridge
sysrc pi_dc_bridge_config=/usr/local/etc/pi_dc_bridge/config.json
sysrc pi_dc_bridge_cookie_file=/usr/local/etc/pi_dc_bridge/cookie
sysrc pi_dc_bridge_log=/var/log/pi_dc_bridge/bridge.log
service pi_dc_bridge start
```

The rc.d script runs `bin/pi_dc_bridge start` in the foreground under
`daemon(8)`, exports `RELEASE_COOKIE` from the cookie file, and sets
`LOG_FILE` so Logger writes `bridge.log`. Without the rc.d script, the
equivalent manual command is:

```sh
cd /usr/local/pi_dc_bridge
RELEASE_COOKIE="$(cat /usr/local/etc/pi_dc_bridge/cookie)" \
PI_DC_CONFIG=/usr/local/etc/pi_dc_bridge/config.json \
LOG_FILE=/var/log/pi_dc_bridge/bridge.log \
bin/pi_dc_bridge start
```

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

`scripts/control_send.sh <port> <chat_id> <text>` wraps the same call. Targets
must be in the allowlist: numeric chat ids only when that id is allowlisted or
the chat is a single chat whose contact address is allowlisted; addresses only
when listed in the allowlist and known as a contact. Groups are rejected unless
their numeric chat id is explicitly allowlisted. Sends are logged with the
chat id, message id and character count, never with the token or message body.

## Tests

```sh
mix test
```

The suite uses fake Delta Chat JSON-RPC and fake pi JSONL servers in
`test/support/` and covers config validation, DC setup/polling/serialization,
pi events and commands, per-chat isolation/queueing/steering/crash restart,
progress edits, telemetry, and the send control endpoint.
