# v0.1.0

Initial release.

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
  script on Linux, and a `Containerfile`/Podman image.
- Configuration via CLI flags, environment variables, and a JSON file, with
  legacy Node bridge config aliases. File logging rotates by size
  (`log_max_no_bytes`, `log_max_no_files`).
