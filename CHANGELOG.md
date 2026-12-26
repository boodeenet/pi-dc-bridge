# v0.1.2

- The FreeBSD installer stops a running `pi_dc_bridge` service before
  replacing release files, so updating over a running service no longer
  fails with `Text file busy`, and restarts it unless `--no-start` is
  passed (`--no-start` leaves an active service stopped).

# v0.1.1

- The control API rejects a non-loopback `send_control_bind` without
  `send_control_token` as a config error, validates the `Host` header,
  rejects paths containing a symlink or `..` on `POST /send` files, and compares
  tokens in constant time. A non-loopback `metrics_bind` logs a warning.
- Secret environment variables (`DC_PASSWORD`, `DC_ACCOUNT_QR`, `DC_BACKUP`,
  `SEND_CONTROL_TOKEN`, `PI_DC_CONFIG`, `DELTACHAT_BRIDGE_*`,
  `PI_DC_BRIDGE_*`) are no longer inherited by child `pi` and
  `deltachat-rpc-server` processes.
- `backup` is redacted in logs and `inspect` output, and a group- or
  world-readable config file logs a warning at load.
- The Podman image verifies the `deltachat-rpc-server` download with a pinned
  SHA-256 (`DC_SHA256` build arg). Pass the matching digest when changing
  `DC_VERSION` or `DC_ARCH`.
- FreeBSD rc.d no longer passes `RELEASE_COOKIE` on the command line and no
  longer creates or chowns the log file as root. `RELEASE_TMP` defaults to a
  per-user directory, and the systemd unit adds hardening options.
- `scripts/control_send.sh` validates its port argument and passes the token
  to curl through a stdin config instead of argv.
- The pi extension warns when a token would be sent over plaintext `http` to a
  non-loopback host or when its config file is readable by other users.

# v0.1.0

Initial release.

- pi extension diagnostics (unreachable bridge, invalid config or target,
  malformed state/config, provisioning failures, group invites) are shown
  through pi's UI notifications instead of raw stderr writes that disturbed
  the TUI rendering. Non-TUI sessions keep stderr logging.
- Added `/deltachat` in interactive pi sessions to inspect and edit the
  extension configuration (bridge URL, token, target, group name, notification
  level, lazy group provisioning, poll interval, long-run threshold).
  `/deltachat status` prints the effective configuration with the token
  masked and lists overriding environment variables; saved changes write the
  local config file atomically with mode `0600` and apply immediately.
- Added bridge connection toggles: a global `enabled` setting
  (`DELTACHAT_BRIDGE_ENABLED`/config file/`/deltachat global on|off`) and a
  runtime per-session toggle (`/deltachat session on|off`, reset on a new
  session). Disabling stops polling, unregisters the target, and suppresses
  injections/sends while keeping persisted state for re-enable.
- Two-way Delta Chat to pi bridge: one `pi --mode rpc` process per Delta Chat
  chat, each with its own working directory, queue, and steering mode.
- Account linking with address and password, an unencrypted backup, or a
  chatmail `DCACCOUNT:` / `DCLOGIN:` QR code (`--account-qr`,
  `DC_ACCOUNT_QR`, `account_qr`).
- The bot account contact SecureJoin QR is logged at startup so a contact can
  start a chat with the bot. Group creation falls back to a `join_qr` invite.
- Chat commands: `/cd`, `/pwd`, `/abort`, `/stop`, `/mode`, `/new`, `/model`,
  `/status`, and `/help`.
- Attachments and images in both directions, with size limits and sanitized
  file names.
- Local HTTP control API for sending messages and for routing external pi
  sessions: `/send`, `/sessions`, `/inbox`, `/inbox/register`,
  `/inbox/unregister`, `/health`. See `docs/control-api.md`.
- Prometheus metrics on a configurable port (`metrics_port`, `metrics_bind`).
- pi extension for interactive TUI sessions: Delta Chat notifications are
  injected into the session and replies go back to Delta Chat. A group is
  provisioned per session, lazily by default (`lazy_group`).
- Inactive bridge-provisioned groups are pruned after `group_ttl_ms` (7 days
  by default, `0` disables). Stale pi extension state is pruned after 7 days,
  independent of `group_ttl_ms`.
- Deployment: release plus rc.d script on FreeBSD, systemd unit and install
  script on Linux, and a `Containerfile`/Podman image. Release archives
  include the build platform in the filename
  (`pi_dc_bridge-<version>-<os>-<arch>.tar.gz`, for example
  `pi_dc_bridge-0.1.0-freebsd-amd64.tar.gz`); set `RELEASE_TARGET` to
  override the detected label.
- Configuration via CLI flags, environment variables, and a JSON file, with
  legacy Node bridge config aliases. File logging rotates by size
  (`log_max_no_bytes`, `log_max_no_files`).
