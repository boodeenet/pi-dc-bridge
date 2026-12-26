# pi-dc-bridge

Two-way Delta Chat <-> pi bridge as an Elixir/OTP service.

The bridge owns a `deltachat-rpc-server` process and runs one `pi --mode rpc`
process per Delta Chat chat. Each chat keeps its own working directory, queue,
steering mode and run state. A local HTTP control path lets other tools send
Delta Chat messages through the running connection, and a companion pi
extension connects interactive pi sessions to Delta Chat chats or groups.

# Features

- One pi session per Delta Chat chat, with its own working directory, queue
  and steering mode.
- Chat commands: `/cd`, `/pwd`, `/mode`, `/abort`, `/stop`, `/new`, `/model`,
  `/status`, `/help`.
- Attachments and images in both directions, with size limits and sanitized
  file names.
- One progress message per run, edited in the chat while pi works.
- Account linking with address and password, an unencrypted Delta Chat backup,
  or a chatmail `DCACCOUNT:` / `DCLOGIN:` QR code.
- Local HTTP control API for sending messages and for routing external pi
  sessions (`/send`, `/sessions`, `/inbox`, `/health`).
- Prometheus metrics endpoint.
- Companion pi extension: Delta Chat messages are injected into an interactive
  pi session, replies go back to Delta Chat, and one group per session is
  provisioned by default.
- Per-chat config overrides, rotation file logging, and pruning of inactive
  bridge-provisioned groups.
- Deployment as an OTP release, with bundled service scripts for systemd on
  Linux and rc.d on FreeBSD, and a Podman image.

# Quick start

Needs Erlang/OTP 28+ and Elixir 1.19+, `deltachat-rpc-server` and `pi` on
`PATH` (or set `--dc-server` / `--pi`).

Create a config file outside the repository:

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

`default_cwd` must be an existing directory. Start the bridge from the
directory you want it to run in:

```sh
mix run --no-halt -- --config ~/pi-dc-bridge-config.json
```

The first start creates and links a Delta Chat account. Use `addr` with
`password`, or `backup` for an unencrypted Delta Chat backup, or `account_qr`
with a chatmail `DCACCOUNT:` / `DCLOGIN:` QR. The account id is stored in
`data_dir/account.id` and reused on later starts; remove that file (or use a
fresh `data_dir`) to link another account.

Every start logs the account contact SecureJoin QR
(`deltachat account contact securejoin qr=delta://join/...`). Open or scan
that invite once in Delta Chat to exchange keys and create a verified 1:1 chat
with the bridge. Then send a message from an allowlisted address.

```sh
curl -sS http://127.0.0.1:4567/health
```

Keep the starting directory stable: `deltachat-rpc-server` stores its account
database in `accounts/` relative to the process working directory, while
`data_dir` holds `account.id` and other bridge state.

# Installation

## From source

The project has no Hex dependencies. Run it with
`mix run --no-halt -- --config <file>` as in the quick start, or build a
release.

## OTP release

```sh
MIX_ENV=prod mix release pi_dc_bridge --overwrite
```

The archive is `_build/prod/pi_dc_bridge-<version>-<os>-<arch>.tar.gz` and the
unpacked release is `_build/prod/rel/pi_dc_bridge`. It bundles ERTS, so build
it on the platform you deploy to. `RELEASE_TARGET` overrides the detected
platform label.

Run it with the service environment:

```sh
cd /path/to/pi-dc-bridge-run
RELEASE_COOKIE="$(cat /path/to/cookie)" \
PI_DC_CONFIG=/path/to/config.json \
LOG_FILE=/path/to/bridge.log \
/path/to/pi_dc_bridge/bin/pi_dc_bridge start
```

Keep the working directory stable for the same reason as above. Stop it with
`bin/pi_dc_bridge stop` using the same `RELEASE_COOKIE` and node name.

## Platform-specific

- Linux: build the release, then run
  `sudo scripts/install-linux.sh --config ~/pi-dc-bridge-config.json`. The
  script installs the systemd unit and `/etc/pi_dc_bridge/pi_dc_bridge.env`;
  details in [docs/linux.md](docs/linux.md).
- FreeBSD: build the release, then run
  `sudo scripts/install-freebsd.sh --config ~/pi-dc-bridge-config.json`. The
  script installs the rc.d script; details in [docs/freebsd.md](docs/freebsd.md).

## Podman

```sh
podman build -t pi-dc-bridge .
```

Run it with your config, pi credentials, a project directory and a state
volume:

```sh
podman run --rm -it --name pi-dc-bridge \
  --security-opt=no-new-privileges \
  -p 127.0.0.1:4567:4567 \
  -e SEND_CONTROL_BIND=0.0.0.0 \
  -e SEND_CONTROL_TOKEN=change-me \
  -v "$HOME/pi-dc-bridge-config.json:/etc/pi_dc_bridge/config.json:ro" \
  -v "$HOME/.pi:/root/.pi" \
  -v "$PWD:/workspace" \
  -v pi-dc-bridge-state:/var/lib/pi_dc_bridge \
  pi-dc-bridge
```

The image reads `/etc/pi_dc_bridge/config.json` (an empty `{}` by default, so
environment-only configuration also works), keeps `accounts/` and `data/` in
`/var/lib/pi_dc_bridge`, and logs to the container console. Point
`default_cwd` at `/workspace` (or pass `-e DEFAULT_CWD=/workspace`). The
control API stays loopback-bound unless you set `SEND_CONTROL_BIND=0.0.0.0`,
and `SEND_CONTROL_TOKEN` should be set whenever it is published. The bundled
`deltachat-rpc-server` and `pi` versions are `Containerfile` build args.

# Pi extension

The repository is also a pi package (`pi.extensions` in `package.json`) for
interactive pi sessions. Install it and reload the session:

```sh
pi install ./pi-dc-bridge
# or: pi install git:<repo>@<ref>
```

Then run `/reload` in pi. The extension activates in `tui` sessions and stays
inert in `json`, `print` and `rpc` modes.

Point it at the bridge, then configure it in the TUI with `/deltachat`:

```sh
export DELTACHAT_BRIDGE_URL=http://127.0.0.1:4567
export DELTACHAT_BRIDGE_TOKEN=change-me        # optional
export DELTACHAT_BRIDGE_ENABLED=1              # 0 disables the connection
```

With no explicit target, the extension provisions a Delta Chat group per pi
session and returns a `join_qr` invite to share. Set
`DELTACHAT_BRIDGE_CHAT_ADDRESS` or `DELTACHAT_BRIDGE_CHAT_ID` for a fixed
target. `/deltachat status` shows the effective configuration with the token
masked, and `/deltachat session on|off` and `/deltachat global on|off` toggle
the connection. Settings are read from the environment first, then from
`~/.pi/agent/deltachat-bridge.json`. Full extension configuration is in
[docs/control-api.md](docs/control-api.md).

# Configuration

Precedence: CLI flags > environment variables > JSON config file > defaults.
The config file is read from `--config` or `PI_DC_CONFIG`; keep it mode `0600`
because it may contain secrets, which are redacted from logs and `inspect`
output.

## Core

| Flag | Env | Config key | Default |
| --- | --- | --- | --- |
| `--addr` | `DC_ADDR` | `addr` | required unless `account_qr` is set |
| `--password` | `DC_PASSWORD` | `password` | |
| `--backup` | `DC_BACKUP` | `backup` | |
| `--account-qr` | `DC_ACCOUNT_QR` | `account_qr` | |
| `--allowlist` | `DC_ALLOWLIST` | `allowlist` | required; addresses or chat ids, comma separated |
| `--data-dir` | `DATA_DIR` | `data_dir` | `data` |
| `--dc-server` | `DC_SERVER` | `dc_server` | `deltachat-rpc-server` |
| `--pi` | `PI_BIN` | `pi_bin` | `pi` |
| `--pi-args` | `PI_ARGS` | `pi_args` | `--mode rpc` |
| `--cwd` | `DEFAULT_CWD` | `default_cwd` | `.` |
| `--steer-mode` | `STEER_MODE` | `steer_mode` | `steer` (`steer`, `follow_up`, `queue`) |
| `--config` | `PI_DC_CONFIG` | | JSON config file path |

`password`, `backup` and `account_qr` are credentials: `password` needs `addr`,
`backup` needs `addr`, and `account_qr` makes `addr` optional and cannot be
combined with the other two. `--allow` / `DC_ALLOW` is an allowlist alias.

## Chat and pi behavior

| Flag | Env | Config key | Default |
| --- | --- | --- | --- |
| `--progress-debounce-ms` | `PROGRESS_DEBOUNCE_MS` | `progress_debounce_ms` | `2000` |
| `--progress-min-interval-ms` | `PROGRESS_MIN_INTERVAL_MS` | `progress_min_interval_ms` | `1000` |
| `--max-reply-chars` | `MAX_REPLY_CHARS` | `max_reply_chars` | `4000` |
| `--max-attachment-bytes` | `MAX_ATTACHMENT_BYTES` | `max_attachment_bytes` | `10485760` |
| `--ack` / `--no-ack` | `ACK_ENABLED` | `ack_enabled` | `true` |
| | `COMMANDS` | `commands` | all built-ins |
| | `CHATS` | `chats` | `{}` |

`commands` is the global command allowlist. `chats` maps a chat id or sender
address to per-chat `cwd`, `mode` and `commands`; both need a restart to
apply.

## Control API and metrics

| Flag | Env | Config key | Default |
| --- | --- | --- | --- |
| `--send-control-port` | `SEND_CONTROL_PORT` | `send_control_port` | `4567` (`0` disables) |
| `--send-control-bind` | `SEND_CONTROL_BIND` | `send_control_bind` | `127.0.0.1` |
| `--send-control-token` | `SEND_CONTROL_TOKEN` | `send_control_token` | |
| `--metrics-port` | `METRICS_PORT` | `metrics_port` | `0` (`0` disables) |
| `--metrics-bind` | `METRICS_BIND` | `metrics_bind` | `127.0.0.1` |

A non-loopback `send_control_bind` requires `send_control_token`; the metrics
endpoint is unauthenticated and warns when bound off loopback.

## Logging, groups and external routing

| Flag | Env | Config key | Default |
| --- | --- | --- | --- |
| `--log-level` | `LOG_LEVEL` | `log_level` | `info` |
| `--log-max-no-bytes` | `LOG_MAX_NO_BYTES` | `log_max_no_bytes` | `5242880` |
| `--log-max-no-files` | `LOG_MAX_NO_FILES` | `log_max_no_files` | `5` |
| `--group-ttl-ms` | `GROUP_TTL_MS` | `group_ttl_ms` | `604800000` |
| `--external-chat-ids` | `EXTERNAL_CHAT_IDS` | `external_chat_ids` | empty |
| `--external-chat-addresses` | `EXTERNAL_CHAT_ADDRESSES` | `external_chat_addresses` | empty |

File logging rotates only when `LOG_FILE` is set. `group_ttl_ms` is the
inactivity TTL for bridge-provisioned groups (`0` disables pruning).
`external_chat_ids` and `external_chat_addresses` route those chats to an
external pi session; see [docs/control-api.md](docs/control-api.md).

## Example config

Keep the file mode `0600`; it may contain the password.

```json
{
  "addr": "bridge@example.org",
  "password": "secret",
  "allowlist": "alice@example.org,42",
  "default_cwd": "/path/to/your/project",
  "send_control_port": 4567,
  "send_control_token": "change-me",
  "commands": ["/cd", "/pwd", "/abort", "/stop", "/mode", "/new", "/model", "/status", "/help"],
  "chats": {
    "42": {"cwd": "/path/to/group-work", "mode": "queue"},
    "alice@example.org": {"cwd": "/path/to/alice-work", "mode": "follow_up"}
  }
}
```

Optional settings, validation rules and aliases: [docs/configuration.md](docs/configuration.md).

# Chat commands

Commands are gated per chat: a chat uses its `chats` entry's `commands` if
set, otherwise the global `commands`. While a chat is running, a new message
is steered, followed up or queued depending on the steering mode.

| Command | What it does |
| --- | --- |
| `/cd <path>` | Changes the working directory for that chat and restarts its pi process |
| `/pwd` | Shows the chat working directory |
| `/mode steer\|follow_up\|queue` | Overrides the steering mode for that chat |
| `/abort` | Sends `abort` to pi |
| `/stop` | Sends `clear_queue` to pi and clears the local queue |
| `/new` | Starts a new pi session while idle |
| `/model` | Lists models, or sets one for that chat (`/model <provider> <modelId>`) |
| `/status` | Shows chat id, cwd, mode, status, model, queue length and pi session info |
| `/help` | Lists commands supported in that chat |

Attachments, progress message behavior and failure handling:
[docs/behavior.md](docs/behavior.md).

# Development

## Requirements

Erlang/OTP 28+ and Elixir 1.19+. No Hex dependencies. Node is only needed for
the isolated extension smoke test.

## Tests

```sh
mix test
```

`mix test` also runs the isolated extension smoke test with a fake control API
and fake pi, and fails if `node` is not on `PATH`; set `ALLOW_MISSING_NODE=1`
to skip it explicitly:

```sh
node scripts/extension_smoke.mjs
```

Live smoke test through real `deltachat-rpc-server` and `pi --mode rpc`:

```sh
SMOKE_CHAT_ID=42 DC_ADDR=bridge@example.org DC_PASSWORD='...' \
  DC_ALLOWLIST=alice@example.org mix run scripts/smoke.exs
```

## Dialyzer

```sh
mix dialyzer
```

It builds a cached PLT under `_build/dialyzer/` on first use and exits nonzero
on any warning. `mix dialyzer -- --rebuild-plt` rebuilds the PLT from scratch.
`mix dialyzer -- --help` shows the script usage.

## Introspection and telemetry

Attach a shell to the running node with `bin/pi_dc_bridge remote` (same node
name and `RELEASE_COOKIE`). From there `:observer.start()` opens the OTP
observer when a GUI is available, or use `:sys.get_state` on
`PiDcBridge.Supervisor` children. Per-chat state:
`Registry.lookup(PiDcBridge.ChatRegistry, {:chat, chat_id})` then
`PiDcBridge.Chat.info(pid)`.

Telemetry events use the local bus in `PiDcBridge.Telemetry`; attach with
`PiDcBridge.Telemetry.attach(id, fn event, measurements, metadata -> ... end)`:

- `[:pi_dc_bridge, :run, :start]`
- `[:pi_dc_bridge, :run, :stop]` with `%{duration_ms: ...}`
- `[:pi_dc_bridge, :run, :failure]`
- `[:pi_dc_bridge, :dc, :error]`
- `[:pi_dc_bridge, :send, :outbound]`

Metrics are served on `metrics_port` at `/metrics` when non-zero; the exported
series are listed in [docs/behavior.md](docs/behavior.md).
