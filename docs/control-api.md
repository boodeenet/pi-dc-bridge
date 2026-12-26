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
returned in responses. A non-loopback `send_control_bind` requires a
`send_control_token`: config validation rejects the combination, and a
listener started directly with one warns at startup.

Requests must carry a `Host` header naming `localhost`, a `*.localhost`
name, or an IP literal; other hosts are rejected with `403` (missing
`Host` with `400`), which blocks DNS-rebinding reads against the loopback
listener.

All `POST` routes (`/inbox/register`, `/inbox/unregister`, `/sessions`,
`/send`) additionally require `content-type: application/json`
(parameters such as `; charset=utf-8` are allowed; otherwise `415`) and
reject any request carrying a non-empty `Origin` header (`403`), before
token auth is checked. `GET /health` and `GET /inbox` are unaffected.
Browsers always send `Origin` on cross-origin POSTs and cannot send a
JSON content-type without a CORS preflight, so these checks prevent
browser simple-request CSRF even when `send_control_token` is unset;
non-browser clients (curl, `scripts/control_send.sh`, the pi extension)
already send JSON content-type and are unaffected.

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
- A `chat_id` target whose allowlist permission is derived from contact
  addresses is permitted only for `chatType` `Single`, `Group`, or
  `VerifiedGroup` (case-insensitive); every other or missing `chatType`
  (`MailingList`, `Broadcast`, unknown, ...) is denied (`403`). A single
  chat needs exactly one non-self contact whose address is allowlisted; a
  group/verified-group needs at least one non-self member where *every*
  non-self member's address is non-empty and allowlisted. Any
  missing/empty/non-allowlisted member address or contact-lookup failure
  denies (`403`). A numeric chat id explicitly in the allowlist is
  permitted directly (this override is checked first).
- `text` is required unless a `file` is given. `file` must be an absolute,
  readable, regular file within `max_attachment_bytes`, and neither the file
  nor any directory in its path may be a symlink (`400` otherwise).
- A legacy `session` request key, if sent by an old client, is ignored:
  it never tags the text and never appears in responses.
- Text longer than `max_reply_chars` is truncated to that many characters
  plus a `… (truncated)` suffix before sending; log lines and the
  `chars` telemetry measurement reflect the truncated text actually sent.
- Responses: `200` with
  `{"ok":true,"chat_id":<id>,"message_id":<id>}` plus `filename` and `bytes`
  for file sends; `400` for malformed requests/files; `401` for bad auth;
  `403` for non-allowlisted targets; `404` for unknown contact addresses;
  `413` for oversized files; `500` for Delta Chat send failures.
- A successful send to a tracked provisioned group (see `POST /sessions`)
  refreshes that chat id's last-activity timestamp.
- Sends are logged with chat id, message id and character count (plus
  `filename`/`bytes`), never with the token, message body, or file contents.
  Control characters in the filename are replaced before logging.
- Telemetry: `[:pi_dc_bridge, :send, :outbound]` with measurements
  `%{chars, bytes}` and metadata `%{chat_id, message_id, source}` plus
  `filename` for file sends. `bytes` is `0` for text-only sends.

### `POST /sessions`

Creates one Delta Chat group for an external pi session, so each pi session
gets its own chat instead of sharing a mapped chat. This is an HTTP control
endpoint (the chat *text* `/sessions` in a group is now ordinary message
text). Auth is required when `send_control_token` is configured.

```sh
curl -sS -H 'content-type: application/json' \
  -H 'authorization: Bearer change-me' \
  -d '{"name":"my-project"}' \
  http://127.0.0.1:4567/sessions
# {"ok":true,"chat_id":43,"name":"my-project","join_qr":"delta://join/..."}
```

`join_qr` is present only when a SecureJoin invite code could be generated;
see below for when it appears.

Request: a JSON object with an optional `name`.

- `name` absent or `null` defaults to `"pi"`. A string is trimmed and must
  be 1..64 characters (`String.length`) with no control characters
  (`\x00`-`\x1f`, `\x7f`); empty/whitespace-only, non-string, longer, or
  control-character values return `400` with `{"ok":false,"error":"invalid name"}`.
- The bridge collects the allowlist entries that are email addresses
  (numeric chat-id entries excluded). If there are none it returns `400`
  with `{"ok":false,"error":"no allowlisted address"}`.
- Order of operations: resolve the current Delta Chat account (failure:
  `500`); for each allowlisted address look up the contact
  (`lookup_contact_id_by_addr`) and, when found, check it with
  `get_contact`. A `lookup_contact_id_by_addr` or `get_contact` RPC error
  returns `500` before any group is created (it is not silently treated as
  a missing contact). Modern Delta Chat core only allows *key-contacts* in
  encrypted groups (`Only key-contacts can be added to encrypted chats`),
  and a contact created by address alone is not a key-contact, so the
  bridge never creates contacts here. A found contact is added only when
  its `isKeyContact` field is not `false` (a missing field is treated as
  addable for older cores); missing and non-key contacts are skipped (see
  `join_qr` below). Create the group (`create_group_chat` with
  `protected=false`); add the addable contacts (`add_contact_to_chat`);
  generate a SecureJoin invite code for the group
  (`get_chat_securejoin_qr_code`, failures/empty results tolerated as "no
  code"); check invite availability; send a short welcome message to the
  group, which also promotes the previously unpromoted group so invited
  members see it; register the group chat id in the external inbox
  (`POST /inbox/register` semantics, 5-minute TTL); respond. Any RPC/inbox
  failure in these steps returns `500` (a QR-generation failure alone does
  not, see below). On any failure *after* the group was created, the bridge
  best-effort cleans up the created group before returning the `500`: it
  unregisters the inbox if registration had succeeded, deletes the group
  (`delete_chat`), and removes any provisioned-group tracking entry (no entry or tombstone left), so no orphaned group, TTL
  registration, or tracking entry is left behind.
- Tracking eligibility: only a group created here is tracked for inactive
  pruning. After provisioning succeeds (and before responding) the bridge records
  the chat id with its last-activity time in
  `<data_dir>/provisioned_groups.json` (mode `0600`, no secrets; format
  `{"version":1,"groups":{"<chat_id>":<last_activity_ms>},"pruned":{"<chat_id>":<pruned_at_ms>}}`).
  Human-created groups, allowlist-matched chats, and any chat id never
  provisioned via `POST /sessions` are never eligible. Entries survive a
  bridge restart; malformed or expired store content is ignored safely on
  load (expired entries are retained so the first sweep deletes and
  tombstones them rather than leaking across downtime; tombstones older
  than `max(group_ttl_ms, 7 days)` are dropped). `group_ttl_ms` (`--group-ttl-ms` / `GROUP_TTL_MS`, default
  `604800000` = 7 days, `0` disables) bounds inactivity: a periodic sweeper
  (interval at most 1 hour, at most a quarter of the TTL with a 1 second floor) prunes tracked
  entries idle longer than the TTL by calling `delete_chat`, dropping the
  inbox queue/registration, removing the tracking entry, recording a
  `pruned` tombstone, and logging one token-free line. Transient delete
  failures keep the entry for retry on a later sweep with throttled
  token-free warnings. Activity (`GET /inbox?chat_id=`,
  `POST /inbox/register`, `POST /inbox/unregister`, `POST /send` for the
  tracked id) refreshes last activity.
- If no contact could be added *and* no SecureJoin code could be generated,
  there is nobody to invite and no invite path, so the request returns
  `500` with `{"ok":false,"error":"group invite unavailable"}`. If at
  least one contact was added, a QR failure is non-fatal.
- Success returns `200` with `{"ok":true,"chat_id":<id>,"name":<name>}`
  plus `"join_qr":<code>` only when a non-empty code was generated. Share
  that code/QR with allowlisted contacts who are not key-contacts yet so
  they can join the group via SecureJoin; alternatively have them send the
  bot a 1:1 message first (that makes them a key-contact in modern core),
  after which a newly provisioned group can add them directly. The caller
  (the pi extension) is responsible for remembering the returned `chat_id`;
  the bridge does not delete groups when a pi session ends (the TTL sweeper
  above is the only automatic deletion, and only for tracked groups idle
  longer than `group_ttl_ms`). The extension
  surfaces a creation-time `join_qr` via pi's UI notification (stderr only
  when no UI is available or the session is non-TUI; never raw stderr in a
  healthy TUI session)
  (when available) with the group name/chat id, never with the token.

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
  (trimmed/lowercased email-style address). A legacy `session` key is
  ignored and never echoed.
- Success returns `200` with `{"ok":true,"chat_id":43}` or
  `{"ok":true,"address":"alice@example.org"}`. For a `chat_id` target that
  is a tracked provisioned group, a successful register also refreshes its
  last-activity timestamp; address targets do not touch any tracked group.
- Missing or ambiguous targets, invalid values, and malformed JSON return
  `400`; wrong/missing token returns `401`; unavailable inbox returns `500`.
- Registrations have a 5 minute TTL, reset on every successful register call.
  They are persisted to `<data_dir>/external_registrations.json` (mode `0600`)
  in flat format v2 — `{"version":2,"chat_ids":{"<id>":<expiry_ms>},"addresses":{"<addr>":<expiry_ms>}}` —
  keyed by target only, and unexpired entries are reloaded across bridge
  restarts. Entries that expired while the bridge was down are ignored.
  Legacy formats migrate on load: v2 session-nested maps flatten to the
  maximum unexpired expiry per target, and the pre-session format (a bare
  integer expiry per target, no `version`, or version 1) loads directly;
  the file is rewritten flat on the next persist. Unknown versions are
  ignored safely.
- Static `external_chat_ids` / `external_chat_addresses` remain useful for the
  first start before the extension has ever registered, or after all
  registrations for the chat/address have expired. The sender allowlist is still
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

- Body and response shape are the same as `POST /inbox/register`.
  Unregistering a target that is not registered is idempotent and returns `200`.
- Persisted state is updated immediately; invalid/missing targets return `400`,
  wrong/missing token `401`, unavailable inbox `500`. For a `chat_id` target
  that is a tracked provisioned group, a successful unregister also refreshes
  its last-activity timestamp (address targets do not).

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
- Legacy `session` query parameters are ignored (queues are per chat id).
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

- Optional `"pruned": true` is present only on the `chat_id` form when
  that chat id was previously tracked as a provisioned group and has since
  been pruned by the TTL sweeper (a `pruned` tombstone in
  `<data_dir>/provisioned_groups.json`). Active tracked ids,
  never-registered ids, and the `address` form omit the key entirely, so
  existing response shapes are unchanged. A successful `chat_id` fetch (or
  an address fetch resolving to an existing chat id) refreshes a tracked
  group's last activity; an unresolved address never touches.
- Each pushed message gets a globally monotonically increasing `seq`
  (across chats); `after` returns only messages with `seq > after` from the
  requested chat's queue, in order.
- Every chat queue retains only the most recent 100 messages; oldest
  messages are dropped first.
- `epoch` is a bridge-instance id. A bridge restart resets sequences and
  changes `epoch`; clients must reset `after` to `0` when `epoch` changes.
- The `address` form uses existing-only lookup (`lookup_contact_id_by_addr`,
  then `get_chat_id_by_contact_id`): it never calls
  `create_chat_by_contact_id` (only `POST /send` by address may create a
  chat). If no contact/chat exists for the address yet, it returns `200`
  with `{"chat_id": null, "epoch": <epoch>, "messages": []}`
  so clients can keep polling before the first message arrives.
- Missing/invalid parameters return `400` with `ok: false` and a specific
  error (`missing chat_id or address`, `invalid chat_id`, `invalid address`,
  `missing after`, `invalid after`, or an
  ambiguous-target error when both `chat_id` and `address` are given).
- Wrong/missing token returns `401` when `send_control_token` is configured.
- An unavailable inbox process returns `500` (`inbox unavailable`) without
  killing the listener.
- Attachments to external chats are not pushed to the inbox: the router
  marks the message seen and replies `attachments are not supported in
  external chats`. Progress edits/streaming for external chats remain out
  of scope.

### External chat routing (one chat per pi session)

There is one Delta Chat chat/group per external pi session (see
`POST /sessions` above). The router pushes allowlisted external-chat text
directly to that chat id's single inbox queue: there is no `@<session>`
prefix syntax, no `/sessions` chat command, and no active-session notices.
Messages whose text is `/sessions` or starts with `@foo` are ordinary text.
Static `external_chat_ids`/`external_chat_addresses` and runtime
registrations both route to the same per-chat queue.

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
| `DELTACHAT_BRIDGE_ENABLED` | no | Global bridge connection toggle, default `true`; env strings (and file booleans/strings): truthy `1`/`true`/`yes`/`on` enable, falsy `0`/`false`/`no`/`off` disable polling/registration/sends; env wins over file `enabled` (file aliases `bridge_enabled`/`bridgeEnabled`); invalid non-blank values warn and disable (alias `PI_DC_BRIDGE_ENABLED`) |
| `DELTACHAT_BRIDGE_CHAT_ADDRESS` | no (target optional) | Mapped sender address (also in bridge `external_chat_addresses`); preferred over the chat id within a source. Omit both target vars for group auto-provisioning |
| `DELTACHAT_BRIDGE_CHAT_ID` | no (target optional) | Mapped Delta Chat chat id (also in `external_chat_ids`); fallback when no address is configured |
| `DELTACHAT_BRIDGE_POLL_MS` | no | Poll interval, default `2000` |
| `DELTACHAT_BRIDGE_NOTIFY` | no | Terminal notification level: `high`, `low` (default), `none` |
| `DELTACHAT_BRIDGE_LONG_RUN_MS` | no | Long terminal run threshold for `low`, default `60000` |
| `DELTACHAT_BRIDGE_CONFIG` | no | Local JSON config path |
| `DELTACHAT_BRIDGE_STATE` | no | Local state file path for the persisted inbox cursor and provisioned group (alias `PI_DC_BRIDGE_STATE`); default `~/.pi/agent/deltachat-bridge-state.json` (schema v3, see Behavior) |
| `DELTACHAT_BRIDGE_GROUP_NAME` | no | Group-name override used only in group mode (no explicit target): trimmed, blank ignored, clamped to 64 chars (alias `PI_DC_BRIDGE_GROUP_NAME`) |
| `PI_DC_BRIDGE_GROUP_NAME` | no | Alias of `DELTACHAT_BRIDGE_GROUP_NAME` |
| `DELTACHAT_BRIDGE_LAZY_GROUP` | no | Lazy group provisioning in group mode, on by default: truthy `1`/`true`/`yes`/`on` (trimmed, case-insensitive) enables it, explicit falsy `0`/`false`/`no`/`off` (env, or file boolean/string) opts back into eager provisioning at session start; env wins over file `lazy_group`/`lazyGroup`; blank/`null` values are treated as absent (leaving the lazy default), invalid non-blank values are logged and treated as disabled (-> eager) (alias `PI_DC_BRIDGE_LAZY_GROUP`) |

Local JSON file (mode `0600`, untracked, never commit it):

```json
{
  "url": "http://127.0.0.1:4567",
  "token": "change-me",
  "enabled": true,
  "address": "alice@example.org",
  "group_name": "my-project",
  "lazy_group": true,
  "poll_ms": 2000,
  "notify": "low",
  "long_run_ms": 60000
}
```

The file may use `address`, `chat_address`, or `chatAddress` for the mapped
address, or `chat_id` for the fallback chat-id form. Precedence: environment
over file (as a source), and within a source an address wins over a chat id.
Configured addresses are trimmed/lowercased before polling and sending.
The target is optional. With a bridge URL but no explicit `address`/`chat_id`
the extension runs in group mode: it reuses the group stored in its state
file, or calls `POST /sessions` to create one, then polls/registers/sends by
that chat id. The group name resolves as configured env/file override
(`DELTACHAT_BRIDGE_GROUP_NAME`/`PI_DC_BRIDGE_GROUP_NAME` or file
`group_name`/`groupName`, trimmed, blank ignored) > pi session name
(`sessionManager.getSessionName()`) > cwd basename (`ctx.cwd` or process cwd)
> `"pi"`, trimmed and clamped to 64 characters. Explicit targets never call
`POST /sessions`. A present-but-invalid explicit target (e.g.
`DELTACHAT_BRIDGE_CHAT_ID=abc`, `0`, non-decimal or above-safe-integer
values, or an invalid file `chat_id`/`address`)
is distinguished from an omitted target: the extension logs a clear
`invalid explicit bridge target` warning through pi's UI notification
(stderr only with no UI, in non-TUI/inert modes, or if notify fails) and disables polling
(no `POST /sessions` group provisioning, no `/send`) until the configuration
is fixed or the invalid target is removed.

`PI_DC_BRIDGE_URL`, `PI_DC_BRIDGE_TOKEN`, `PI_DC_BRIDGE_CHAT_ADDRESS`,
`PI_DC_BRIDGE_CHAT_ID`, `PI_DC_BRIDGE_POLL_MS`, `PI_DC_BRIDGE_NOTIFY`,
`PI_DC_BRIDGE_LONG_RUN_MS`, `PI_DC_BRIDGE_CONFIG`,
`PI_DC_BRIDGE_STATE`, `PI_DC_BRIDGE_GROUP_NAME`, and
`PI_DC_BRIDGE_LAZY_GROUP` are accepted as aliases. The local file may also
set `lazy_group`/`lazyGroup` (boolean, or a truthy/falsy string as above);
env wins over file, an invalid non-blank value from the winning source
(including a non-string/non-boolean file value such as a number) is
logged (`invalid lazy group setting`, on each session start and never
echoing the raw value or token) and treated as disabled without falling
through to the other source; within the file the first present alias
wins. Blank and `null` values are treated as absent and fall through (a
blank env value to the file, a blank/`null` first file alias to the next
alias). Default is on (lazy provisioning); an explicit falsy value
(`0`/`false`/`no`/`off` env, or a file boolean `false` or string
`"0"`/`"false"`/`"no"`/`"off"`) opts back into eager provisioning at
session start, while an invalid value is still logged
and treated as disabled (-> eager).

### TUI configuration command

`/deltachat` with no arguments opens an interactive menu (`ctx.ui.select` /
`ctx.ui.input`) for the bridge URL, token, global and per-session connection
toggles, target (group auto-provisioning, address, or chat id), group name,
notification level, lazy group provisioning, poll interval, and long-run
threshold. Direct subcommands are `/deltachat session on|off` and
`/deltachat global on|off`; the session toggle is runtime-only and resets on
the next session start, while the global toggle persists `enabled` in the
config file (and triggers the same unregister/restart handling as other
saved changes). While disabled globally or for the current session the
extension makes no poll/register/provision/send requests and ignores settle
replies; re-enabling resumes polling with the persisted cursor/group.
Editing is available only in interactive TUI sessions; `/deltachat status`
(or `show`) works elsewhere and prints the effective configuration, the
config file path, `connection (global)` and `connection (session)` states,
the token as `set`/`not set`, and any environment variables overriding file
values. Entering `-` as the token clears it; leaving the token, URL, address,
chat-id, or numeric interval prompt blank keeps the current value, while a
blank group-name prompt clears the override. URLs with embedded credentials,
query strings, or fragments are rejected in the menu. Config/env URLs are
validated centrally too: parseable `http(s)` URLs with credentials have the
userinfo stripped with a warning, while malformed, query/fragment, empty-
userinfo, or non-http(s) URLs emit a warning and disable polling; the raw
invalid or credentialed value is never echoed in status or error messages. Poll intervals must not exceed Node's 32-bit timer maximum
(`2147483647` ms); larger file/env values emit a warning and fall back to the
default, and larger menu inputs are rejected without writing. Group-name
overrides apply to groups provisioned after the change; an already-stored
session group keeps its current name until pruned/re-provisioned. pi's
input dialog echoes what is typed while entering the token; the command never
displays the token in notifications, confirmations, saved errors, or logs.

Each saved change is written through the same directory-lock protocol as the
state file, atomically, to the resolved local JSON config file
(`DELTACHAT_BRIDGE_CONFIG` / `PI_DC_BRIDGE_CONFIG` or
`~/.pi/agent/deltachat-bridge.json`) with mode `0600`, preserving unknown
keys and cleaning stale config temp files. A malformed, non-object, or
unreadable config file is reported and left byte-for-byte untouched. As with
the state file, a symlink at the config path is replaced by the atomically
renamed regular file rather than written through. After a successful save
the extension pauses poll ticks, waits (bounded to 5s) for in-flight polls,
replies, and settles to finish on the old config, then stops polling,
unregisters the previous target only when the URL, token, target, enabled
state, or invalid-target state changed, applies the reloaded configuration
(loaded once before the restart waits), and starts polling again with the new
settings unless session shutdown/replacement raced the command.
A settle arriving during the restart waits for the new generation instead of
being dropped; if an operation exceeds the 5s bound, its late completion is
treated as stale (for example a cursor advance or orphan cleanup may be
skipped), favoring UI responsiveness. Changing the bridge URL persists the
clear of this session's stored group and cursors before the restart/unregister
awaits (so a shutdown race cannot leave old state reusable), then unregisters
the old target, so a numeric chat id is never reused against a different
bridge/account; each
saved session entry also records its bridge URL (`url`), and a mismatched
current entry is ignored and cleared when that session loads (other
sessions' mismatched entries are likewise ignored/cleared when those
sessions load or age out). Token-only rotation keeps the stored group. An identical failure after the change is
reported again because the failure dedupe baseline resets. Environment
variables keep precedence over file values; the command lists any that are
overriding the saved file without echoing their values. Invalid inputs (bad
URL, address, chat id, or intervals) are rejected without writing.

### Behavior

- On `session_start` (handler receives `(event, ctx)`) the extension captures
  the pi session id (`sessionManager.getSessionId()`, fallback `default`;
  the state `sessions` key is derived from it as described below), session
  name, cwd, and `ctx.mode` from `ctx`, then starts
  polling `GET /inbox` for the mapped target (`?address=...` when
  address-configured, otherwise `?chat_id=...` — the explicit chat id, or in
  group mode the provisioned group chat id) and stops on `session_shutdown`.
  Activation is TUI-only: a non-empty string `ctx.mode` (trimmed/
  lowercased) other than `tui` (`json`, `print`, `rpc`) makes the
  extension inert for that session — no `GET /inbox`, no
  register/unregister, no `POST /sessions`, no `/send`, no state
  load/migration/write, and one token-free stderr line explaining it is
  inactive — while a missing, blank/whitespace, or non-string
  `ctx.mode` counts as missing and keeps the previous active behavior.
  In-flight requests from a prior active generation that resolve after
  an active→inert transition still clean up (a late-arriving group or
  registration is unregistered) but write no state.
  In group mode with lazy provisioning disabled (explicit falsy or
  invalid), a missing stored group is provisioned first via
  `POST /sessions` with `{name: <resolved group name>}` and auth headers; the
  returned `chat_id`/`name` are persisted immediately, and provisioning is
  retried on later poll ticks after a (once-logged, token-redacted) failure
  without polling an undefined target. If a creation response contains a
  string `join_qr`, the extension surfaces it (group name, chat id, and the
  SecureJoin invite code) via pi's UI notification (stderr only when no UI
  is available) — share it with
  allowlisted contacts who are not key-contacts yet so they can join; the
  bridge token is never included. Reusing a stored group does not
  re-surface a code. If `session_shutdown` happens while a `POST /sessions`
  request is in flight and its response then arrives with a valid
  `chat_id`, the extension calls `POST /inbox/unregister` for that chat id
  before returning (the bridge registered the new group server-side) and
  writes no state file for the orphaned group; the group is neither used
  nor registered by the stopped session. A `200` response with
  `"chat_id": null` (address not seen yet) is accepted and simply yields no
  messages. The not-configured log line is printed only when no usable
  bridge URL is configured, never merely because the target is absent.
- Lazy group provisioning (default in group mode, group mode only;
  explicit falsy opts back into eager): with no explicit setting (the
  default), or with `DELTACHAT_BRIDGE_LAZY_GROUP`/`PI_DC_BRIDGE_LAZY_GROUP`
  or file `lazy_group`/`lazyGroup` enabled, and no stored group, the poll loop idles
  silently — no `POST /sessions`, `GET /inbox`, or `POST /inbox/register`
  request and no state write from the poll loop itself — until a group
  exists (legacy state-file migration at `session_start` is unchanged and
  may still convert/import a legacy file). The first outbound
  notification that passes the `notify`/`shouldNotify` gating provisions the
  group via `POST /sessions`, persists it, surfaces `join_qr` as above, and
  then sends with the returned chat id; concurrent notifications share a
  single in-flight provisioning request. Provisioning failures are logged
  once per distinct token-redacted error (a token echoed in the server
  error detail is redacted) and discard that notification's send without
  throwing, like a failed `/send`; provisioning itself is retried on
  later notifications, whose own text is then sent. Stored groups/cursors are
  reused on reload exactly as in eager mode. The generation/shutdown guards
  above also cover this path: a shutdown/reload during an in-flight lazy
  `POST /sessions` unregisters the late-arriving group and writes no state
  for the stopped session. Tradeoff: a session that never notifies has no
  group and therefore cannot receive Delta Chat messages.
- Pruned groups (group mode only): when a poll response carries
  `"pruned": true`, the extension clears that session's stored group and
  `group` cursor (persisted, so the dead id is removed from state), resets
  its epoch/cursor/register state, and returns without injecting that
  response's messages or logging a poll error. In lazy mode the poll loop
  then idles with zero bridge requests until the next `shouldNotify`-passing
  notification silently provisions a fresh group via `POST /sessions` (no
  user prompt; `join_qr` surfacing is the existing creation-time semantics)
  and sends to the new chat id. In eager mode the next poll tick provisions
  a fresh group through the existing `ensureGroup` path. Explicit
  address/chat-id targets ignore `pruned` entirely.
- After a successful poll the extension calls `POST /inbox/register` for the
  mapped target when no successful registration happened in the last 60
  seconds, and re-registers immediately after an epoch change. On
  `session_shutdown` it calls `POST /inbox/unregister`. If pi crashes, the
  registration expires after 5 minutes without refresh. Static
  `external_chat_ids` / `external_chat_addresses` remain the fallback
  (`default`) before the extension has ever registered or after all
  registrations expire.
- The poll cursor `after` advances only after a successful injection —
  immediately on success, even if `session_shutdown` raced the injection, so
  a restarted session does not reinject it. If `sendUserMessage` throws, the
  same message is retried on the next poll. A registration that completes
  after shutdown is unregistered again before the poll returns, so shutdown
  cannot leave a lingering registration.
- Polling is idempotent: already-injected sequences are not injected again.
- The extension persists the per-target inbox `epoch`/`after` cursor (and, in
  group mode, the group chat id/name with that cursor) to one local state file
  (`DELTACHAT_BRIDGE_STATE` / `PI_DC_BRIDGE_STATE`, default
  `~/.pi/agent/deltachat-bridge-state.json`). Schema v3 (each session entry
also carries an optional `updated_at` ms timestamp, refreshed on every
save; a missing/invalid `updated_at` is treated as absent and never makes
the file blocked, and no token field is ever read or written; the optional
`url` records the bridge base URL the entry belongs to and an entry whose
`url` differs from the current bridge URL is ignored on load):
  `{"version":3,"sessions":{"<session-key>":{"targets":{"address:<addr>":{epoch,after},"chat_id:<id>":{epoch,after},"group":{epoch,after,chat_id,name}},"group":{chat_id,name,epoch,after},"updated_at":<ms>,"url":<bridge-url>}}}`
  At `session_start`, under the state lock and after `inspectMainState` and
  sibling/legacy migration, non-current entries with missing/invalid
  `updated_at` or older than 7 days are removed (including legacy
  no-timestamp entries such as subagent keys and imported non-current
  siblings on the first pass); the current session entry is exempt from
  age/validity pruning and is stamped with the current time when present
  (an absent current entry is not created at load). Blocked/malformed files
  and lock timeouts keep the existing no-pruning/no-write behavior.
  (a session entry's `group` is present only in group mode), where the key is
  derived from `sessionManager.getSessionId()`: the raw trimmed id unchanged
  when already safe (`[A-Za-z0-9._-]`, no leading dots, at most 64 chars, so
  UUIDs are untouched); otherwise the sanitized form (`[^A-Za-z0-9._-]` -> `_`,
  leading dots stripped, prefix clamped to 51 chars) plus `-` and the first
  12 hex chars of the SHA-256 of the raw id, so ids that sanitize alike
  (e.g. `a/b` vs `a_b`) never collide; empty becomes `default`. Sessions are
  held in a map and serialized with null-prototype objects, so a key such as
  `__proto__` round-trips safely. Reload/resume with the same pi session id
  reuses its stored group and cursor; a new pi session id gets a new group
  under its own `sessions` key. An explicit `DELTACHAT_BRIDGE_STATE` path
  uses the same v3 schema and the same lock-guarded merge, so concurrent
  processes may safely share one file; sibling migration is gated on the
  state path being exactly the default path (even when set explicitly to
  that same path), so an explicit custom path only converts its own legacy
  main file and never scans, imports, or deletes siblings.
  Every read-modify-write is guarded by an atomic directory lock
  `<state>.lock` (created with `mkdir`, mode `0700`) containing an `owner`
  file (created `wx` mode `0600`, containing `nonce pid timestamp`): waiters
  retry every 25ms up to a bounded 5s. A lock is stale only when its owner
  pid is dead (`ESRCH`; `EPERM` counts as alive) or its owner file is
  missing/unreadable for more than a 2s grace period; a live pid's lock is
  never stolen merely because it is old. A stale lock is taken by atomically
  renaming it to a unique stale path (only one waiter wins) and removing it.
  The lock is released only when the owner nonce still matches (owner file
  removed, then the directory); a foreign lock is left untouched. On lock
  timeout no unlocked write happens: saves are skipped with a path-only log,
  and loads fall back to a read-only snapshot (no migration, write, or
  deletion). Writes are atomic: a temp file in the same directory created
  `wx` with a random suffix (never following a pre-planted symlink), written,
  `fchmod`ed and `fsync`ed to mode `0600`, then renamed over the state file;
  stale `<state>.tmp-*` files are cleaned up while holding the lock,
  failures log the path only and clean up the temp file, and the final file
  is mode `0600` and never contains the token. Normal completion leaves no
  lock directory or temp files behind; a crash may leave a stale lock
  directory or temp file, which a later locked access recovers/cleans up
  under the rules above. Concurrent sessions merge only their own session
  entry instead of clobbering each other. On reload the first poll resumes
  the saved cursor when the bridge epoch is unchanged, so already-seen
  messages are not refetched or reinjected; missing state starts from
  `after=0`, and a malformed or unsupported main state file (invalid JSON,
  not an object, version > 3 or otherwise unsupported, or an unsupported
  shape/invalid entries) loads as empty read-only state and is never
  overwritten on save (path-only logs, file left untouched) — only missing,
  valid v1/v2, and valid v3 main files are writable/converted. Legacy state
  migrates automatically on load (default path only), with this precedence
  for the current session: (1) an existing v3 entry, (2) an explicit
  current-session sibling `deltachat-bridge-state.<key>.json` (matching
  either the current v3 key or the original sanitized component key),
  (3) the legacy shared v1/v2 `deltachat-bridge-state.json` (including
  unversioned files, with any `|<session>` key suffixes stripped) converted
  in place to v3 for the current session, then (4)
  `deltachat-bridge-state.default.json` only if the current key is still
  absent. Other sibling components import under their (original sanitized)
  component key only when that key is absent (existing v3 wins). Siblings
  are processed in that deterministic precedence order, independent of
  filename sort. Every successfully parsed sibling is unlinked after a
  successful v3 write — including skipped/duplicate ones — so handled
  siblings are never rescanned or reimported; `*.migrated` files are not
  scanned, and malformed/unsupported siblings are ignored and left
  untouched. A `token` field in a legacy entry is ignored and never
  rewritten or logged. A generation token (incremented on every
  start/stop) is captured at poll start and re-checked after every await
  before injection, registration, provisioning, persistence, or other
  state mutation, so an in-flight poll from a previous session cannot
  mutate a reloaded/new session's state; `stopPolling` persists only for
  its matching current generation. The extension never sends a `session`
  field on any request (inbox/register/unregister/send/`POST /sessions`);
  the bridge does not tag outbound text. Explicit targets poll/register/send with the
  configured address or chat id exactly as before.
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
  crash the pi session; it reports a redacted warning through pi's UI
  notification (`ctx.ui.notify`) and retries on the next poll interval. In
  an interactive TUI session it does not write raw stderr during normal
  operation (the only fallbacks are a failing UI notify or a post-shutdown
  unregister), so outage messages stay inside pi's rendering context; stderr
  is used only when no UI is available or the session is non-TUI/inert. Repeated identical
  poll failures are reported once per outage and suppressed until polling
  recovers, so a long outage does not spam notifications.

### Isolated smoke test

```sh
node scripts/extension_smoke.mjs
```

The script runs a fake control API and a fake pi API and checks inbox
injection order, steer options, idempotent cursor advance, retry after a
failed injection, no reinjection when shutdown races an injection, cleanup
of a registration that completes after shutdown, one-send-per-settle,
notify levels (`high`, `low`, `none`), Delta Chat replies at every level,
registration, re-registration after an epoch change, unregister on shutdown,
epoch reset, cursor persistence across an extension reload with the same
epoch (no reinjection) and after an epoch change (refetch from 0), state-file
mode `0600` with no token, safe fallback on malformed state, outage recovery
with one log line per outage, group auto-provisioning (auth, resolved group
name, poll/register/send by returned chat id), lazy group provisioning
(config parsing/precedence, idle poll with no group requests, first-notify
provision/persist/send, failure dedupe/retry, shutdown/reload races,
stored-group reuse), pruned-group signal handling (lazy clear/idle/silent
re-provision, eager fresh provisioning, explicit chat-id/address targets
unaffected), state `updated_at` pruning (stamp on save/load, recent kept,
old/missing/invalid non-current removed, current exempt, lock timeout
untouched, invalid timestamp not blocking), group reuse on reload with
the same pi session id, a new group for a new pi session id,
explicit targets never calling `POST /sessions`, invalid explicit targets
disabling polling without group provisioning, creation-time `join_qr`
surfacing (`ctx.ui.notify` with no stderr write in TUI, token redacted, not
re-surfaced on reuse),
all TUI diagnostics going through `ctx.ui.notify` without stderr writes
(outage, invalid target, malformed state/config, provisioning failures,
invites), the `/deltachat` TUI configuration command (status summary with
masked token and env overrides, interactive edits for all fields persisted
mode `0600` with unknown keys preserved, new-file/parent-dir creation,
immediate re-polling, in-flight poll/reply/group-settle preservation and
queued settles across a config restart (including run-snapshot isolation and
delayed /send reply waits), token-only group retention with actual token rotation, URL change clearing
including null previous config and shutdown-abort persistence, mismatched-URL
stored entries ignored/cleared, mode reset/absent-mode activation, cancel and
invalid input non-writes,
hasUI-false/non-TUI handling,
malformed/non-object config non-overwrite, unreadable-directory config path,
parseable credential stripping, malformed/query/fragment/empty-userinfo URL
rejection with polling disabled and no echo/retarget, failure dedupe reset after save, and blocking-poll await before
restart),
group-name precedence
(env/file override > session name > cwd basename > `pi`), TUI-only
activation (non-empty non-`tui` string modes inert: zero bridge
requests, no state file/migration/write, one token-free stderr line;
`tui`, missing, blank, and non-string modes active; active→inert races
during injection/provisioning/registration), the lazy default with
explicit eager opt-out via env and file,
provisioning
failure retry and shutdown-during-provisioning (orphaned group
unregistered, no state file), a reload/new session during in-flight
provisioning (old poll cannot mutate the new session), the single default
v3 state file with raw-safe-or-hashed session keys (`__proto__`, and
`a/b` vs `a_b` distinct) and distinct groups per pi session id,
multi-session merge/no-clobber on default and explicit paths, malformed or
unsupported main files preserved and never overwritten, explicit custom
paths converting only their own legacy v1/v2 main file, legacy shared
v1/v2 conversion in place and `deltachat-bridge-state.<component>.json`
sibling migration by the documented precedence (existing v3 > current
sibling > legacy shared > `.default.json` fallback), with every handled
sibling (including skipped duplicates) deleted after a successful v3
write, malformed/unsupported siblings ignored and left untouched, and no
reimport, the directory-lock protocol (fresh empty-owner grace, live-pid
locks never stolen on age, dead-pid stale recovery, bounded timeout with
no save/clobber even when provisioning succeeds, foreign-nonce release
ownership, atomic-temp cleanup/mode, no lock/temp leftovers normally), and
that the token never appears in stderr or UI notifications. `mix test` runs it and fails when
`node` is not on `PATH`; set `ALLOW_MISSING_NODE=1` to skip explicitly.

### Manual live check (tmux)

1. Configure the bridge with a non-zero `send_control_port` and a
   `send_control_token`. Optionally preconfigure the mapped chat id in
   `external_chat_ids` (or address in `external_chat_addresses`) as a
   cold-start fallback; otherwise the extension registers the target at
   runtime. Start the bridge.
2. Configure the extension on the pi side with the same URL/token. Either
   set `DELTACHAT_BRIDGE_CHAT_ADDRESS` (or `DELTACHAT_BRIDGE_CHAT_ID`) for a
   fixed target, or omit both: the extension then provisions its own group
   via `POST /sessions` (optionally set `DELTACHAT_BRIDGE_GROUP_NAME`), or
   use `/deltachat` inside pi / `~/.pi/agent/deltachat-bridge.json`. The interactive tmux session
   below is a TUI session, which is the mode the extension activates in;
   in group mode the group is created on the first notification by
   default (lazy provisioning) — set `DELTACHAT_BRIDGE_LAZY_GROUP=0` to
   provision it eagerly at session start instead.
3. Start an interactive pi session in tmux:

   ```sh
   tmux new -s pi-ext -c /path/to/pi-dc-bridge 'pi'
   ```

4. Run `/reload` (or start pi after installing the package) and confirm no
   extension load error is printed.
5. Start a long run that uses tools, for example ask pi to run a slow command
   or work through several files.
6. While it is running, send a Delta Chat message from an allowlisted address
   in the mapped/provisioned group chat. It should reach the same tmux pi session and steer the
   running turn; no new pi session or bridge `Chat` process should appear for
   that chat id.
7. Wait for the run to settle. Delta Chat should receive the assistant's
   final text as a reply for the mapped chat.
8. Send a second Delta Chat message while pi is idle. It should start a new
   turn in the same session (same `sessionId` shown by pi status), and the
   next settle should produce exactly one Delta Chat reply.
