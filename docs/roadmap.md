# Milestones

Two-way Delta Chat <-> pi bridge as an Elixir/OTP service.

Goals: per-chat isolation, mid-run steering, throttled progress updates in the
chat, and a local send control path. OTP structure follows the work:
supervision tree, one process per child and per chat, telemetry, release
deployment.

## M1 — Config and secrets

- Config read in `config/runtime.exs`: flags/env precedence, validation with
  specific error messages (missing addr, missing password or backup, bad
  path, empty allowlist).
- Never log secrets; `config.json` stays mode 0600.
- Document the config shape in README.

## M2 — Delta Chat client

- GenServer owning the `deltachat-rpc-server` port, LF framing with CR strip,
  request/response correlation by id, `get_next_event` long-poll loop.
- Account setup: `add_account`, `add_or_update_transport`, `import_backup`,
  `start_io`; reuse existing account on restart.
- Fake JSON-RPC server in tests.
- Serialize calls through the GenServer so the account lock is owned in one
  place.

## M3 — pi client

- Port wrapper for `pi --mode rpc` with JSONL framing.
- Commands: `prompt`, `steer`, `follow_up`, `abort`, `clear_queue`.
- Event collection: `message_update` text deltas, `message_end`,
  `agent_settled`; surface `stopReason` / `errorMessage`.
- Fake pi event stream in tests.

## M4 — Per-chat bridge loop

- `Registry` + `DynamicSupervisor`: one chat process per chat id, owning its
  pi port, cwd, queue, and state (`idle`, `running`, `settling`).
- Features: `/cd` (per chat now), `/pwd`, ack, reply truncation, allowlist,
  backup import, error surfacing.
- A dead pi restarts only the chat that owned it; other chats keep running.
- Tests cover queueing, crash/restart, and per-chat cwd isolation.

## M5 — Steering and progress updates

- While a chat is `running`, a new message from that chat goes to `steer`
  (default) or `follow_up` instead of sitting in the queue. Make the choice
  configurable globally or per chat.
- `/abort` and `/stop` map to `abort` and `clear_queue`.
- One progress message per run, rewritten with `send_edit_request` on a
  debounce (about 2s) from text deltas and tool call names, finalized at
  `message_end` / `agent_settled`. Skip progress for runs shorter than the
  debounce; cap edit rate.
- Verify edit behavior against a real chat: ordering and client rendering.

## M6 — Service and smoke test

- `mix release` built in the jail; rc.d script (or `daemon(8)`) running
  `bin/pi_dc_bridge start` with `RELEASE_COOKIE`; Logger writes `bridge.log`.
- Smoke test that drives both real binaries in a loop and checks a reply comes
  back.
- Note the introspection path: `bin/pi_dc_bridge remote`, `:observer` over the
  node, telemetry events for run duration and failures.

## M7 — Outbound send control path

- Local endpoint (Unix socket or HTTP) owned by the bridge, reusing the
  running Delta Chat connection so nothing fights the account lock.
- Target allowlisted address or chat id; validate and log sends without
  exposing secrets or allowing arbitrary recipients.
- Test against a fake Delta Chat server, then smoke-test from another shell
  while the bridge is running.

## M8 — Commands and per-chat routing

- `/new`: while idle, pi RPC `new_session`; reply `new session started` /
  `new session cancelled` per `data.cancelled`; refused while running;
  pi errors reply `pi error (new_session): <error>`.
- `/model`: no args lists `get_available_models` as `provider/modelId` lines;
  `/model <provider> <modelId>` calls `set_model`, stores the model per chat
  (reapplied after pi restart/`/cd`), replies `model: <provider>/<id>`;
  wrong arity shows usage; pi errors are surfaced.
- `/status`: chat id, cwd, mode, pi status, current model (or `unset`), queue
  length, and `sessionId`/`sessionFile`/`sessionName`/`messageCount` from
  pi `get_state` (timeout ≤ 2s); on pi unavailability still replies locally
  with `session: unavailable (<reason>)`.
- `/help`: lists exactly the commands supported for that chat, one line per
  command with a short description.
- Command gating: supported commands = per-chat `chats.<key>.commands` if set,
  else global `commands`, validated as a subset of global `commands`;
  unknown vs known-but-disallowed commands get distinct replies. Sender
  allowlist unchanged.
- Config: optional global `commands` and per-chat `chats` map (numeric chat
  id or address keys; `cwd`/`mode`/`commands` values). Precedence: numeric
  chat-id entry > lowercased address entry > defaults. Existing keys and
  legacy Node aliases keep working.
- PiClient: synchronous request/response API for `new_session`, `get_state`,
  `set_model`, `get_available_models`; async command/event behavior unchanged.

## M9 — Attachments and images

- Config: `max_attachment_bytes` (`--max-attachment-bytes` /
  `MAX_ATTACHMENT_BYTES` / JSON `max_attachment_bytes`, legacy alias
  `maxAttachmentBytes`), default 10485760, positive integer.
- Inbound: messages with a file and empty caption are no longer dropped;
  allowlisted attachments are downloaded (`download_full_message` +
  `save_msg_file`) to `<data_dir>/attachments/chat_<id>/<msg_id>_<sanitized>`
  with size limits and clear in-chat errors; commands with attachments are
  rejected. The saved path is appended to the pi prompt, and `image/*`
  attachments are passed as pi `images` (base64) on prompt/steer/follow_up
  and through the queue.
- Outbound: `/send` accepts an optional absolute readable regular `file`
  (within `max_attachment_bytes`) with optional `text`; logging/telemetry
  gain `bytes` (and `filename` metadata).

## M10 — Prometheus metrics

- Config: `metrics_port` (`--metrics-port` / `METRICS_PORT` / JSON
  `metrics_port`, default 0 = disabled, range 0..65535) and `metrics_bind`
  (`--metrics-bind` / `METRICS_BIND` / JSON `metrics_bind`, default
  `127.0.0.1`, must be a valid IP address).
- Supervised `PiDcBridge.Metrics` GenServer (only when `metrics_port > 0`,
  started after `Telemetry`) owning a loopback HTTP listener, ETS counters,
  and a telemetry handler attached with a unique id.
- `GET /metrics` returns Prometheus text format (HTTP 200,
  `text/plain; version=0.0.4; charset=utf-8`) with HELP/TYPE lines and values
  in stable order, single trailing newline; other methods/paths return 404;
  malformed requests and client disconnects must not kill the listener.
- Exported counters: `pi_dc_bridge_run_started_total`,
  `pi_dc_bridge_run_completed_total`, `pi_dc_bridge_run_duration_ms_sum`,
  `pi_dc_bridge_run_duration_ms_count`, `pi_dc_bridge_run_failed_total`,
  `pi_dc_bridge_outbound_sends_total`, `pi_dc_bridge_outbound_chars_total`,
  `pi_dc_bridge_outbound_bytes_total`, `pi_dc_bridge_dc_errors_total`;
  fed by `[:pi_dc_bridge, :run, :start/:stop/:failure]`,
  `[:pi_dc_bridge, :send, :outbound]`, and `[:pi_dc_bridge, :dc, :error]`
  telemetry (missing/non-integer/negative measurements default to 0).
- Telemetry handler updates ETS directly (never `GenServer.call`), tolerates
  a dead server/table; `terminate/2` closes the listener, detaches the
  handler, and deletes the ETS table.
- Legacy config shape still loads with metrics defaults; existing
  `send_control_*` behaviour unchanged.

## M11 — External pi session integration (tmux/TUI extension)

- Config: `external_chat_ids` (`--external-chat-ids` / `EXTERNAL_CHAT_IDS` /
  JSON `external_chat_ids`, comma separated string or list, default empty) of
  numeric chat ids; legacy Node config shape still loads. Validation rejects
  non-integer entries. Allowlist and command gating are unchanged.
- Routing: an allowed `IncomingMsg` for an external chat id is marked seen and
  pushed into a bounded in-memory inbox keyed by chat id with a monotonically
  increasing sequence number. The router must not start a `Chat`, pi port or
  new session for those messages; normal chat ids keep existing behavior.
- Inbox HTTP API on the existing local control server:
  `GET /inbox?chat_id=<id>&after=<seq>` returns
  `{"chat_id": id, "epoch": "<id>", "messages": [{"seq": n, "msg_id": ...,
  "text": "...", "sender": "..."}]}`. It uses `send_control_token` when
  configured, returns 400 for missing/invalid parameters, and retains only a
  bounded number of recent messages per chat (oldest dropped). Bridge restart
  resets sequences and changes `epoch`; clients must reset `after` on epoch
  change. `/health` and `/send` keep their current behavior.
- Extension packaging: `extensions/deltachat-bridge.ts` lives in this repo
  with a `package.json` pi manifest (`keywords: ["pi-package"]`,
  `pi.extensions`, host package in `peerDependencies`) so users can install
  the bridge repo as a pi package (`pi install ./pi-dc-bridge` or
  `pi install git:<repo>@<ref>`) and `/reload`. Personal `~/.pi/agent` config
  references the install source; the extension is not duplicated there.
- Extension behavior: configured through env vars or an untracked local JSON
  file (bridge URL, optional token, mapped chat id); never commits or logs the
  token. It polls `/inbox` idempotently, advances `after` only after a
  successful injection, and resets on epoch change. Incoming text is injected
  into the running interactive session with
  `pi.sendUserMessage(text, { deliverAs: "steer" })` (idle starts a turn,
  busy steers). The extension tracks the latest assistant text from
  `message_end` and, on `agent_settled`, posts that text to `/send` for the
  mapped chat id as the reply or completion notification; empty text is
  skipped and one settle produces one send.
- Fallback when the bridge is unavailable: the extension must not crash the
  pi session; it retries on the next poll interval and surfaces the failure
  only in stderr/log output without secrets.
- Docs/tests: document `external_chat_ids`, `/inbox`, `/send`, and extension
  install/config/reload in README plus `docs/control-api.md`. Elixir tests
  with the fake DC server cover external routing (no `Chat`/pi spawn),
  inbox ordering/`after`/retention/epoch/auth/errors, and `/send` regression.
  Extension has an isolated smoke test and a manual live check: a long tmux
  pi run settles and notifies Delta Chat, and a Delta Chat reply reaches the
  same interactive session without opening a new session.
- Out of scope for M11: progress edits/streaming from external sessions,
  attachments, and address-based external mapping (chat id mapping only).

## Deferred

- Type annotations once Elixir 1.20+ lands in the jail packages (deferred for
  Elixir 1.20+).
