# Milestones and devlog

Two-way Delta Chat <-> pi bridge as an Elixir/OTP service.

Goals: per-chat isolation, mid-run steering, throttled progress updates in the
chat, and a local send control path. OTP structure follows the work:
supervision tree, one process per child and per chat, telemetry, release
deployment.

## Active milestone

### Release candidate hardening (2026-12-20)

Acceptance criteria:

- rc.d script defines commands before `run_rc_command`; public docs use neutral service user.
- Router startup does not block on slow DC setup; DC and pi client exits return errors instead of crashing Chat; DC queued calls are failed on exit.
- Send control rejects address-derived group chats, rejects ambiguous targets, and bounds outbound text; `/health` auth behavior matches docs.
- External attachments produce clear feedback instead of silent drop.
- Config has no atom leak, accepts `--ack`, validates `send_control_bind`, and rejects non-positive external chat ids.
- Pi non-text updates do not duplicate message text; tool-only runs finalize progress; poll errors back off.
- Extension stops in-flight work after shutdown; inbox persistence creates private temp files before writing.
- All regressions covered by tests; `mix test` and extension smoke pass.

Out of scope:

- Address-keyed external routing for group chats (needs product decision).
- Attachment support or progress streaming for external sessions.
- Log rotation and release deployment automation.

## Deferred

- Type annotations once Elixir 1.20+ is available in the target package set.
- External sessions: progress edits/streaming and attachments.

## Done

### 2026-12-20

- Runtime external registrations: 5 minute TTL refreshed by `POST /inbox/register`, persisted to `data_dir/external_registrations.json` (mode `0600`) and reloaded across bridge restarts; `POST /inbox/unregister`; extension refreshes at most once per minute and unregisters on `session_shutdown`.

### 2026-12-19

- M11: external tmux/TUI pi session integration: external chat routing into
  bounded `PiDcBridge.Inbox` (chat id and sender address), control API
  `GET /inbox` and `POST /inbox/register`, pi package
  `extensions/deltachat-bridge.ts` with notification levels and smoke test,
  README and `docs/control-api.md`. Live check verified Delta Chat to mapped
  pi session injection and reply back to Delta Chat.
- Extension notify levels `high`/`low`/`none` for terminal-originated runs
  with long-run threshold; Delta Chat replies are always sent.
- Extension: suppress repeated identical poll failure logs until recovery;
  include fetch cause code.
- Address-keyed external chats: bridge `external_chat_addresses`
  (flag/env/JSON), router matching by sender address after the allowlist,
  `GET /inbox?address=` with existing-only resolution (`chat_id: null` before
  any chat exists, never creating one), extension
  `DELTACHAT_BRIDGE_CHAT_ADDRESS`/`address` config with chat-id fallback, and
  legacy `dc.send_control_*` config lifting; docs and smoke coverage updated.
- Runtime external chat registration: `POST /inbox/register`,
  `Inbox.register/2`/`registered_external?/3`, router runtime matching,
  extension auto-registration after the first successful poll and on epoch
  change; static config remains cold-start fallback.
- Docs: chatmail profile and password-vs-backup explanation, canonical config
  cleanup, legacy Node config compatibility moved to its own subsection.

### 2026-12-18

- M1-M7: config and secrets, Delta Chat and pi RPC clients, per-chat bridge
  loop, steering and progress edits, release/rc.d service, local send control.
- Gitflow history rewritten: implementation moved to feature/m1-m7, merged to dev.
- README: added getting started; moved FreeBSD deployment notes to docs/freebsd.md.
- Config: accept legacy Node bridge config shape as aliases.
- Fix long pi runs: ignore intermediate toolUse message_end and non-text deltas.
- M8: /new, /model, /status, /help, per-chat chats/commands config via pi RPC.
- M9: attachments/images inbound (download, sanitize, size limit, pi images) and outbound /send file support.
- M10: Prometheus metrics: config `metrics_port`/`metrics_bind`, supervised `PiDcBridge.Metrics` endpoint fed by telemetry, tests/docs.
