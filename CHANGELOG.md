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
