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

## Deferred (after M9)

- Optional LiveDashboard or Prometheus endpoint for telemetry.
- Type annotations once Elixir 1.20+ lands in the jail packages (deferred for
  Elixir 1.20+).
