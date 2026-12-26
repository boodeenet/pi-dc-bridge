# Milestones and devlog

Two-way Delta Chat <-> pi bridge as an Elixir/OTP service.

Goals: per-chat isolation, mid-run steering, throttled progress updates in the
chat, and a local send control path. OTP structure follows the work:
supervision tree, one process per child and per chat, telemetry, release
deployment.

## Active milestone

### Account provisioning from chatmail DCACCOUNT/DCLOGIN QR (2026-12-22)

Acceptance criteria:

- Config source `account_qr` is available via CLI `--account-qr`, env `DC_ACCOUNT_QR`, and JSON file `account_qr` with precedence CLI > env > file > default (`nil`), using existing `first_present` rules so blank (`""`) and JSON `null`/`nil` fall through to the next source. The legacy nested `dc.account_qr` alias is lifted only when the flat key is absent/blank, and flat keys win.
- `addr` is optional only when `account_qr` is non-blank after trimming; without `account_qr` the existing `missing addr` error remains. `account_qr` counts as a credential alongside `password` and `backup`; missing all three still returns an error containing `missing password or backup`.
- `account_qr` must start with `DCACCOUNT:` or `DCLOGIN:` case-insensitively (after trimming); invalid prefixes are rejected with a token-free error. Combining non-blank `account_qr` with non-blank `password` or `backup` is rejected with a token-free `cannot be combined` error. `account_qr` is redacted as `***` by `Config.redact/1` and `inspect/1`.
- On first start with `account_qr` set (and no `account.id`), `DCClient` calls `add_account` then `add_transport_from_qr(account_id, qr)`, then reads the configured address from `list_transports` (the JSON-RPC `get_config` key `configured_addr` is not exposed and fails; see the Done entry for this fix) and logs it without any QR token, then calls `select_account(account_id)` and `start_io(account_id)`. It does not call `add_or_update_transport` or `import_backup`.
- After account start, QR provisioning best-effort calls `get_chat_securejoin_qr_code(account_id, nil)` and logs the returned account contact SecureJoin QR; an RPC error, timeout, or empty result logs a token-free warning but startup still succeeds, persists `account.id`, and begins polling.
- A failed `add_transport_from_qr` (or reading the configured address via `list_transports`) fails setup with a token-free error, logs no `account_qr` token, and does not persist `account.id`.
- Existing password and backup provisioning behavior, including both set simultaneously, is unchanged. Fake DC server supports `add_transport_from_qr`, `list_transports`, and `nil` chat id for `get_chat_securejoin_qr_code`; config/DC tests cover precedence, blank fallthrough, validation, redaction, RPC order, logs, best-effort QR failure, and setup failure. README config table/Chatmail section/validation notes and devlog are updated.

Out of scope:

- Interactive QR login flows, multiple accounts, migrating existing accounts, encrypted backups, and validating chatmail server reachability.

### Auto-prune inactive provisioned groups and stale session state (2026-12-22)

Acceptance criteria:

- Bridge config `--group-ttl-ms` / `GROUP_TTL_MS` / `group_ttl_ms` defaults to `604800000` (7 days); `0` disables pruning; non-integer/negative values are rejected like other config validation (CLI > env > file > default).
- The bridge tracks only groups it provisions through `POST /sessions` in a persisted store under `data_dir` (chat id + last activity timestamp, mode `0600`-style, no secrets): entries survive bridge restart, malformed/expired store content is ignored safely, and a failed-provisioning rollback removes the tracking entry. Groups created by humans, allowlist-matched chats, and any chat id never provisioned via `POST /sessions` are never eligible for pruning.
- Activity updates last activity for a tracked chat id on `GET /inbox?chat_id=`, `POST /inbox/register`, `POST /inbox/unregister`, and `POST /send` targeting it (persisted frequently enough to survive restart). A periodic sweeper (interval bounded, e.g. at most 1 hour and at most a quarter of the TTL) prunes tracked entries whose last activity is older than the TTL: `delete_chat` via `DCClient`, remove any inbox registration/queue, drop the tracking entry, and log one token-free line. Transient delete failures keep the entry for retry on a later sweep and log throttled/token-free without crashing the sweeper.
- The extension detects a pruned group on its next `/inbox` poll via an explicit bridge response signal for a previously tracked but pruned/deleted chat id (without breaking existing response shapes for active, address, and never-registered targets): it clears that session's stored group and cursor, stops polling the dead id without error spam, and in lazy mode idles until the next `shouldNotify`-passing notification, which silently provisions a fresh group (no user prompt). Explicit address/chat-id targets are unaffected.
- Extension state file pruning (schema v3 stays compatible): session entries carry an optional `updated_at` ms timestamp refreshed on save; at `session_start` under the existing state lock, non-current session entries missing/invalid `updated_at` or older than 7 days are removed, the current session entry is exempt and stamped, and malformed files keep existing preservation behavior; no token is ever written. Existing no-timestamp non-current entries (e.g. subagent keys) are pruned on the first pass.
- Tests cover bridge config validation/TTL boundaries/disable, tracking only provisioned ids, persistence across restart, activity touches from each endpoint, sweeper deletion + inbox cleanup + failure retry, the extension pruned-group signal/clearing/silent re-provision, state `updated_at` stamp/prune/current-exemption/legacy pruning/lock safety; README, `docs/control-api.md`, and config tables documented.

Out of scope:

- One-time cleanup of groups already provisioned before this feature (chat ids 13-24 in the live account); they are not in the new tracking store and remain manual.
- Removing groups from contacts' devices.

### TUI-only extension sessions and lazy group default (2026-12-22)

Acceptance criteria:

- The extension only activates in interactive TUI sessions: `ctx.mode` is captured at `session_start` (trimmed/lowercased) and a non-empty string mode other than `tui` (`json`, `print`, `rpc`) makes the extension inert for that session, issuing no `GET /inbox`, no `POST /inbox/register` or `/inbox/unregister`, no `POST /sessions`, no `/send`, no state load/migration/write, and logging one token-free stderr line explaining it is inactive; a missing, blank/whitespace, or non-string `ctx.mode` counts as missing and keeps the previous active behavior, and `tui` is unchanged. An active→inert transition invalidates in-flight polls (no cursor/state write while inert) while late provisioning/registration cleanup from the prior active generation still unregisters.
- Subagent sessions spawned as `pi --mode json -p --no-session` therefore create no Delta Chat groups and send no notifications.
- Lazy group provisioning becomes the default in group mode: with no `lazy_group`/`lazyGroup` setting or env value, group mode idles until the first `shouldNotify`-passing notification. Explicit falsy values (`0`/`false`/`no`/`off` env, or file boolean `false`/string falsy values) opt back into eager provisioning at session start; existing precedence, blank/`null` fallthrough, and invalid-value handling stay unchanged.
- Extension smoke tests cover non-tui modes (`json`, `print`, `rpc`) doing nothing (zero bridge requests, no state file/migration), `tui` and missing-mode active behavior, lazy default on, eager opt-out via env and file, and the existing lazy/eager matrices updated for the new default; README and `docs/control-api.md` document the TUI-only activation, lazy default, and opt-out.

Out of scope:

- A TUI slash command to edit extension configuration.
- Cleaning up groups already created by earlier subagent sessions.

### Lazy group provisioning in the pi extension (2026-12-22) — superseded default

> Superseded by the TUI-only milestone above: lazy provisioning is now the default (explicit falsy opts back into eager). The "default off" wording in the first criterion below is historical; all other criteria (precedence, blank/`null` fallthrough, invalid handling, idle/first-notify/retry/races) remain in effect.

Acceptance criteria:

- Opt-in config in group mode only: `DELTACHAT_BRIDGE_LAZY_GROUP`/`PI_DC_BRIDGE_LAZY_GROUP` env or file `lazy_group`/`lazyGroup` (boolean or strings `1`/`true`/`yes`/`on` truthy, `0`/`false`/`no`/`off` falsy, trimmed/case-insensitive); env wins over file, first present file alias wins within the file, default off keeps eager provisioning at session start. Blank and JSON `null` values are treated as absent and fall through (blank env to the file/next env alias, blank/`null` first file alias to the next alias), with no warning. Any other invalid non-blank value from the winning source (including non-string/non-boolean file values such as numbers) is logged (`invalid lazy group setting`, once per `loadConfig`/session start, never echoing the raw value or the bridge token) and disables lazy provisioning without falling through to the other source.
- Lazy idle: with lazy enabled and no stored group, the poll loop makes no `POST /sessions`, `GET /inbox`, or `POST /inbox/register` request and writes no state itself (legacy state-file migration at `session_start` keeps its existing behavior), until a group exists. Explicit address/chat-id targets are unaffected and never call `POST /sessions`.
- First notification: the first outbound notification passing the existing `notify`/`shouldNotify` gating (`high` always; `low` only for long terminal runs; `none` never for terminal runs; Delta Chat-originated/external runs always) provisions the group via the existing `ensureGroup`/`POST /sessions` path, persists it, surfaces `join_qr` as in eager mode, and then sends to the returned chat id. Stored-group reuse on reload is unchanged and does not re-surface the invite.
- Provisioning failure: a failed lazy provisioning logs once per distinct token-redacted error (including a token echoed in the server error detail, shown as `***`), discards that notification's send without throwing and writes no state (the same discard semantics as a failed `/send`); provisioning itself is retried on later notifications, whose own text is then sent.
- Concurrency/races: concurrent `ensureGroup` callers in the same generation (overlapping `agent_settled` handlers, or a poll racing a settle) share a single in-flight `POST /sessions` request, so no duplicate/orphan group is created or overwritten. The existing generation/shutdown guards are preserved: a shutdown/reload during in-flight provisioning unregisters the late-arriving group and writes no state for the stopped session.
- Tests/docs: extension smoke tests (Scenario I3) cover the config parsing/precedence matrix (env/file truthy/falsy/invalid/blank/`null`/numeric values, alias fallthrough, token-bearing invalid values), lazy idle, `low` short/long and `none` gating, external-run and address-target combinations, first-notify provision/persist/invite/send, token-redacted deduped failure and recovery, concurrent single-flight provisioning, shutdown/reload races, and stored-group reuse; README and `docs/control-api.md` updated.

Out of scope:

- Retrying a discarded notification's text after a provisioning or `/send` failure (later notifications send their own text instead).
- Provisioning a group for a session that never notifies, deleting Delta Chat groups, and any bridge-side (Elixir) changes.

### Consolidate extension state into one locked file (2026-12-21)

Acceptance criteria:

- Replace per-pi-session default state files with one `~/.pi/agent/deltachat-bridge-state.json` (and the same schema for explicit `DELTACHAT_BRIDGE_STATE`), schema v3 `{version:3,sessions:{<sanitized-session-id>:{targets,group}}}`; reload/resume with the same pi session id still reuses its group/cursor and a new pi session id still gets a new group.
- Guard read-modify-write with a lock file (stale-lock recovery, bounded wait, path-only failure logs) so concurrent pi sessions merge only their own session entry instead of clobbering; atomic temp+rename mode `0600`, no token, lock/tmp cleaned up.
- Migrate legacy state: old shared v1/v2 `deltachat-bridge-state.json` converts in place to v3 for the current session; existing `deltachat-bridge-state.<component>.json` sibling files (including `.default.json`) import into the sessions map and are removed after a successful v3 write; malformed/unsupported files are ignored safely.
- Extension smoke tests cover v3 roundtrip, multi-session merge/no clobber, legacy shared and per-session/`.default.json` migration with cleanup, lock cleanup, mode `0600`/no token; README and control API docs updated.

Out of scope:

- Age-based deletion of inactive session entries inside the single state file.

### Idempotent Linux install script (2026-12-21)

Acceptance criteria:

- Add `scripts/install-linux.sh` POSIX `sh` idempotent installer for systemd Linux with `--release DIR`, `--config PATH`, `--no-start`, `--help`, neutral env-overridable defaults matching the unit (`pi_dc_bridge` user/group, `/usr/local/pi_dc_bridge`, `/etc/pi_dc_bridge/config.json`, `/etc/pi_dc_bridge/pi_dc_bridge.env`, `/var/log/pi_dc_bridge/bridge.log`, `/etc/systemd/system`), root/systemd/system-account/path pre-flight validation (no reserved system dirs, no whitespace/unsafe template values, no self-copy), creating group/user/home idempotently, `0700` release/log/accounts/data dirs with root-owned `0750` config/env dir and root-only env file, copying the release without deleting `accounts/`/`data/`, installing config/cookie env only when missing (validating the last cookie assignment), templating unit paths/user/group, stopping an active service before updating files with failure recovery, `systemctl daemon-reload`/enable/start unless `--no-start`, and preserving config/cookie/accounts/data on rerun.
- `docs/linux.md` leads with the one-command script (build release, `scripts/install-linux.sh --config ...`) and documents env overrides/update/checks, with detailed manual steps kept as reference; README references the installer.
- Add tests covering script existence/executable/`sh -n`, POSIX/neutral defaults and flags, validation/guards/unit templating/service ordering, help/unknown flags, and docs/README references.

Out of scope:

- Distro packages, non-systemd init, and installing `pi`, Node or `deltachat-rpc-server`.

### Linux systemd deployment docs and unit (2026-12-21)

Acceptance criteria:

- Add a bundled systemd unit at `rel/overlays/etc/systemd/system/pi_dc_bridge.service` using neutral paths/user (`pi_dc_bridge`, `/usr/local/pi_dc_bridge`, `/etc/pi_dc_bridge/config.json`, `/var/log/pi_dc_bridge/bridge.log`), foreground release `start`, release `stop`, `/etc/pi_dc_bridge/pi_dc_bridge.env` environment file for `RELEASE_COOKIE` and optional overrides such as `PATH`, stable `WorkingDirectory`, `Restart=on-failure`, and a graceful stop timeout.
- Add `docs/linux.md` with general systemd-based Linux install, configure, start, log/health, update, service-user `PATH`/local `pi`/Node, and epmd guidance consistent with the FreeBSD docs (release build, stable accounts dir, config/cookie not overwritten on update).
- Link the Linux deployment doc from README.md and add tests verifying the unit file path/content, docs coverage, and links.

Out of scope:

- Distro packages (deb/rpm), non-systemd init systems, and installing `pi`, Node or `deltachat-rpc-server`.

### Group-per-session external pi sessions (2026-12-21)

Acceptance criteria:

- Replace named-session multiplexing with one Delta Chat chat/group per external pi session: remove `@<session>` routing, `/sessions`, session-keyed Inbox queues/registrations, `session` control-API params, `[session]` outbound tags, and `PiDcBridge.Session`.
- Inbox is keyed by chat id only for queues and registrations, with no session field in responses; persisted registrations migrate from the v2 session-nested format to flat per-target expiries.
- The bridge exposes `POST /sessions` to create a Delta Chat group for an external pi session: optional validated name, look up allowlisted address contacts, add existing key-contacts (never create address-contacts that modern core rejects), create the group, register the group as external, promote it so invited members see it, and return the new `chat_id` plus a SecureJoin `join_qr` when available for non-key/non-contact allowlisted addresses. Missing allowlisted addresses or invalid names return `400`; if no member can be added and no join QR can be generated return `500`.
- `/send` permits group chats whose non-self members are all allowlisted (at least one member), in addition to existing single-chat and explicit numeric-allowlist rules.
- The extension config target (`chat_id`/`address`) becomes optional: with a bridge URL but no target it obtains or reuses its group through `POST /sessions`, storing the group chat id with the inbox cursor in the local mode-`0600` state file (no token). The default state file is per pi session id so concurrent sessions do not clobber each other; `/reload`/resume reuses the group and cursor, a new pi session gets a new group. Explicit targets keep working without group provisioning. Group name defaults from the pi session name or cwd basename with an optional env/file override; the named-session config is removed.
- Tests cover Inbox flattening/migration, Router single-queue external routing, SendControl session-group creation/group send authorization/no session tagging, fake DC group RPCs, extension smoke auto-provision/reuse/state wiring, and docs updated.

Out of scope:

- Deleting Delta Chat groups when a pi session ends, external attachments, and progress streaming/edits.

## Deferred

- Type annotations once Elixir 1.20+ is available in the target package set.
- External sessions: progress edits/streaming and attachments.

## Done

### 2026-12-26

- Platform-labeled release archives: `mix release` now renames its tarball to
  `pi_dc_bridge-<version>-<os>-<arch>.tar.gz` (for example `freebsd-amd64`,
  `linux-amd64`), validates an optional `RELEASE_TARGET` override before
  assembly, reuses the validated label after `:tar`, supports custom release
  paths and overwrite/rename errors, and keeps the helper in `mix.exs` so it is
  not shipped. Unit tests cover detection/fallbacks, validation, label
  storage, path handling, overwrite/error branches and step order;
  README/FreeBSD/Linux docs and changelog updated.

### 2026-12-25

- Added global `enabled` bridge toggle (`DELTACHAT_BRIDGE_ENABLED`/`PI_DC_BRIDGE_ENABLED`, file `enabled`, `/deltachat global on|off`, menu `Set global bridge connection`) and runtime per-session toggle (`/deltachat session on|off`, dynamic menu disable/enable session item, reset on session_start). Disabled states suppress polling/registration/provisioning/sends and ignore state loading; disabling unregisters the active target while preserving persisted cursor/group state, re-enabling restarts polling. `/deltachat status` reports `connection (global)` and `connection (session)`; env override listing and docs/changelog updated; smoke tests cover file/env/invalid enabled parsing, global/session toggles via direct commands and menu, unregister/stop/resume behavior, send suppression, stale run-state clearing, in-flight injection drain across off/on, cursor preservation, and new-session reset; review fixes drain pending polls/replies/settles before session disable unregister, guard session enable idempotency, clear disabled run snapshots before early return, honor hasUI for direct toggles, support enabled aliases, reset session toggle on shutdown, and report actual enable state; subsequent pass adds sessionBridgeDisabled guards to ensureGroup/registerExternal/pollOnce and post-restart settles, serializes session toggles with config-restart coordination, restores abort predicate in pending-operation wait, quiets duplicate status reads, renames generic boolean parser sets, and adds tests for aliases, null-config status, invalid URL/target session messages, and global off/on cursor preservation; next pass guards stale queued session-off generation before mutation, silences disabled request failures, returns runtime config on enable no-op, falls back to quiet enabled read in menu globals, shares operation queue across config/toggles, removes duplicate blank line, documents file aliases, adds truthy env override and stale-queued-off replacement-session tests; final hardening ignores agent_start/message_end while disabled, tracks failed unregister targets for retry on shutdown/enable/restart, removes unreachable restart waits (shared queue), extracts effectiveGlobalEnabled helper, resolves enabled before blank-URL return, clarifies boolean values in docs, and tests disabled-period runs after re-enable; last pass tracks pending unregisters per url/token/target (capturing group chat ids), retries all pending plus current target on shutdown and pending before re-enable, suppresses disabled-start runs through re-enable/late message_end with runSuppressed, sets config on session enable early return, removes duplicate session reset, shows inactive session status, and adds regression tests for late message_end and pending old-target unregister shutdown retry; final pass retries pending unregisters on global re-enable, records failed orphan cleanup unregisters as pending, caps pending list at 16 and drops permanent HTTP 4xx unregister failures, updates menu cached config after session enable, removes serializeSessionToggle alias, JSON-stringifies pending keys, wraps status ternary, and adds session-off failed-unregister retry-on-enable test; final pass matches permanent 4xx only at status prefix, gates pending retries out of inert shutdown, mutates pending list per target during shutdown, suppresses mid-run disables, adds spanning-disable test, global-off failed-unregister retry test, permanent-401 drop test, and cleans devlog spacing; subsequent pass extracts suppressCurrentRun for global disable parity, adds abort predicate to pending retries and shutdown loop, uses rememberPendingUnregister for shutdown failures, renames unregister settled result, adds tests for 5xx body with HTTP 404 still retried, inert shutdown pending untouched, and hasUI false direct toggle rejection, and clarifies enabled env/file value wording; final pass guards shutdown session-toggle reset by generation, bounds pending-unregister retry passes to 5s, makes session enable a full no-op when already enabled, reflows docs, and adds replacement-session shutdown-race test; final fix remembers all shutdown unregister targets before bounded attempts so deadline/generation breaks retain active and unattempted targets, forgets pending targets on successful orphan cleanup, renames unregister result vars, and adds interrupted-shutdown pending-target test; final nits silence poll error diagnostics during disable drain, collapse inert disable branch, and re-remember shutdown failures under the pending cap.
- pi extension diagnostics now route through pi UI notifications (`ctx.ui.notify`) in TUI sessions instead of raw `process.stderr.write`, fixing outage/config/invite messages drawing outside the TUI window; stderr remains the fallback only for non-TUI/inert sessions, messages stay token-redacted, and repeated poll failures remain deduped per outage.
- Added `/deltachat` TUI command (interactive `ctx.ui.select`/`ctx.ui.input` menu plus `/deltachat status`) to configure bridge URL, token, target (group/address/chat id), group name, notify level, lazy group, poll interval, and long-run threshold. Saves atomically with mode `0600`, preserves unknown keys, refuses malformed config files, never displays the token, reports env overrides, and restarts polling/unregisters the old target immediately. Smoke tests cover status masking/env warnings, interactive edits for all fields including new-file creation and env override non-echo, validation/cancel/malformed/non-object cases, hasUI-false/non-TUI paths, immediate new-target polling, in-flight poll cursor preservation across config restart, and no stderr diagnostics in TUI; review follow-ups reset failure dedupe on reload, clear/reinstall the diagnostic sink around shutdown/session_start, guard config read-modify-write with an async directory lock and stale-temp cleanup, tighten only newly created config dirs to 0700, distinguish unreadable from malformed config, cancel config restarts when shutdown/session changes race the awaits, unregister only when URL/token/target actually change, cache effective config during the menu and treat blank prompts as keep-current, reject URL credentials without echoing, fall back to stderr when `ctx.hasUI` is false or `notify` throws, and add unreadable/dedupe-reset regression tests; final pass adds a session-generation guard established at command start (cancelling saves/restarts after shutdown/session replacement, including during menu/lock awaits), bounded in-flight poll wait (5s) and a final agent_settled send guard, central URL credential stripping in `loadConfig` with no echo in status/errors, hasUI-aware diagnostic sink, canonical config-dir tightening, and tests for parent-dir mode preservation, non-routing unregister avoidance, notify-throw stderr fallback, real RPC hasUI rejection, async config lock responsiveness/stale recovery, and credential stripping; final re-review adds fallback userinfo stripping for unparseable URLs, stale-session guards around nested target prompts and post-restart notifications, in-flight reply tracking during config restart plus stale-send diagnostic guard, 32-bit timer cap for poll intervals, and shutdown-race tests for menu/lock/poll-wait paths; another pass hardens userinfo stripping for unparseable/scheme-less URLs and passwords containing `@`, emits warnings for invalid/oversized poll intervals with default fallback, preserves send-failure diagnostics across live config restarts while suppressing stale-session ones, adds uniform stale-session checks after every prompt, clears the sink before shutdown unregister awaits, tightens integer parsing, clarifies group-name override and env-precedence wording, and adds regression tests for unparseable/scheme-less credentials, oversized file/env poll intervals, and hex chat ids; subsequent pass queues settles during config restart behind a restart promise and waits for in-flight settles/groups before stopping polling (fixing dropped replies from concurrent agent_settled/lazy provisioning), broadens userinfo stripping for protocol-relative and slash-containing malformed URLs with tests, enforces safe-integer chat ids, resets session capture state on each session_start, aborts the async config lock on session change, tightens state integer parsing, uses the resolved config path in the not-configured message, and updates docs for timeout tradeoffs/softened stderr wording; last pass resets assistant run capture state on session_start (preventing previous-session text/timestamps leaking into a new session), serializes overlapping config commits/restarts, restricts malformed-URL userinfo fallback to before `?`/`#`, shows group_name separately in status, avoids a double UI-notify throw, and adds regression tests for stale run state, overlapping saves, query-@ malformed URLs, and status group_name; final pass clears a session's stored group/cursors when the bridge URL changes (with regression test; token rotation unaffected) and preserves sessionMode when a captured ctx omits mode; final review fixes URL-change state clear for null previous config and across stale/shutdown aborts (suppressing old-config saves during transition), records bridge URL per persisted session entry and ignores mismatched-URL entries on load, resets sessionMode at session_start (with absent-mode active test), adds token-rotation retention tests, and updates schema docs; final pass handles malformed-URL credentials containing `?`/`#` without retargeting query @, scopes configRestartPromise to its owning session generation, clears stale mismatched-URL entries on load (preventing reactivation on URL revert), fails async config lock promptly on non-EEXIST errors, resets sessionContext at session_start, and adds tests for ?/# credential passwords, mismatched-URL state, actual token rotation, and persisted url field; final re-review avoids falling back to raw trimmed URL when syntactic userinfo was already stripped (tests for malformed port + query/fragment @ added), records presented auth tokens in smoke server to assert actual token rotation unregister/re-register/poll usage, and aligns URL-change ordering docs; next pass captures queued-settle run snapshots before awaiting restartPromise, refreshes statePath/stateBridgeUrl before invalid-target return, rejects menu URLs with query/fragment/empty userinfo, avoids retargeting malformed path+query @, removes duplicate URL-change save, updates env-override wording, adds delayed /send wait and queued-settle snapshot tests plus a global UI-notification token assertion; final security pass replaces unparseable-URL stripping heuristics with centralized `http(s)` base-URL validation (strip credentials only when parseable; reject malformed/query/fragment/empty-userinfo/non-http(s) URLs with warning and disabled polling, never echoing or retargeting), adds regression cases for malformed ports/query @/slash passwords/scheme-less URLs and a no-request invalid-URL session test; final pass requires explicit http(s):// base URLs, rejects backslashes/extra-slash/empty-authority/empty-userinfo variants, normalizes accepted URLs through URL parsing, adds pollOnce invalidUrl defense, and expands config/menu URL regression matrices; final fix skips unregister for invalid/empty URL configs (with smoke assertion that invalid-URL shutdown makes zero requests and no stderr) and cleans commit callback indentation; last pass rejects ASCII control characters in URLs before parsing (tests for tab/CR/LF retarget attempts), puts current non-secret values into prompt titles and select-dialog current labels (with regression assertions that token prompt never shows current token), resets polling state before early returns, clarifies preloaded config wording in docs, and applies final nits (stderr fallback guard, fire-and-forget poll catch, Cancel entries in remaining select dialogs, long-run bound message); README/docs updated.

### 2026-12-23

- Contact SecureJoin QR on every startup: `DCClient` now logs the bot account contact SecureJoin QR best-effort for password, backup and existing `account.id` accounts too (previously only `account_qr` provisioning); regression tests cover password creation and repeated existing-account startup, README documents the invite step.
- Removed automatic allowlist startup bootstrap: Delta Chat core v2.73.0 refuses `send_msg` to keyless single chats (`MissingKey`), so the temporary `PiDcBridge.Bootstrap` task, its `DCClient` RPC wrappers, fake handlers and tests were removed; the contact SecureJoin QR and group `join_qr` invite flows are the supported first-contact path.
- Fix chatmail QR provisioning against deltachat-rpc-server v2.73.0: read the configured address from `list_transports` (the JSON-RPC `get_config` key `configured_addr` is not exposed and fails with rpc_error -1) and delete a failed new account with `remove_account` (not `delete_account`); fake DC server and regression tests updated, including cleanup-failure logging.
- README rework: Quick start now explains the three account-linking paths (new address/password account, unencrypted backup, DCACCOUNT:/DCLOGIN: QR) and absorbs Chatmail details; removed validation and Legacy Node sections, renamed the pi extension section with TUI-only activation wording, and preserved test-asserted deployment strings.
- Container image: added multi-stage `Containerfile` and `.containerignore` (Debian runtime with release, `deltachat-rpc-server`, Node, `pi`, console logging, state volume, control port env), README Podman build/run section, and static Containerfile/README tests.
- Slimmed the container image: replaced the Node base image and npm-installed `pi` with the checksum-verified standalone `pi-linux-${PI_ARCH}` release binary on pinned `debian:bookworm-slim` (`BASE_IMAGE`, new `PI_ARCH` build arg), added a build-time `pi --version` smoke check, and updated the Containerfile tests and README build arg docs.
- Containerfile base images are fully qualified (`docker.io/...`) so hosts without unqualified-search registries can build; regression test added.

### 2026-12-22

- RC fix batch (A-E): control API POSTs require JSON content-type (415) and reject Origin (403) before token auth, plus strict content-length (400/413); config treats whitespace-only values as blank across CLI/env/file (token -> nil, legacy alias lifting, non-binaries preserved) and rejects unknown CLI flags; DC setup logs existing-account check failures, deletes only newly created accounts on provisioning failure without masking the token-free dc_setup_failed error, and checks select_account; extension smoke test fails without node unless ALLOW_MISSING_NODE=1; rc.d sets umask 077; release rebuild docs/scripts use --overwrite and FreeBSD docs consistently name scripts/install-freebsd.sh; control_send.sh validates chat_id/token CR-LF and awk-escapes JSON; /cd trims its argument; dead provisioned-groups file mode option removed. Regression tests and docs updated.
- README table of contents: added a `Table of contents` section after the intro linking all README headings (with GitHub-style anchors).
- Account QR validation hardening: `parse_account_qr/1` now runs first in `normalize_types/1` so `validate_addr/1`/`validate_account_qr/1`/`validate_credentials/1` only see nil or a trimmed binary, and `validate_account_qr/1` defensively rejects non-string values (`invalid account_qr: expected a string`, token-free) and treats whitespace-only as absent instead of crashing in `String.upcase/1`; regression tests for non-string and whitespace-only file values added.
- Chatmail QR account provisioning: added `account_qr` config (`--account-qr`/`DC_ACCOUNT_QR`/`account_qr`, blank fallthrough, legacy `dc.account_qr` alias, redacted) with `addr` optional and token-free validation rejecting invalid prefixes and combinations with `password`/`backup`; `DCClient` calls `add_account` + `add_transport_from_qr`, logs `get_config(account_id, "configured_addr")` token-free, starts the account, and best-effort logs the contact SecureJoin QR (`get_chat_securejoin_qr_code(account_id, nil)`) without failing startup; fake DC RPCs, config/DC tests, README config table/Chatmail/validation notes updated.
- README rework: reorganized into quick start, purpose-grouped config tables, chat commands table, concise external-session/extension and control API sections linking `docs/control-api.md`, plus release/deployment and development sections; deep internals now live only in the linked docs.
- Auto-prune inactive provisioned groups and stale session state: bridge `group_ttl_ms` config (default 7 days, `0` disables, CLI > env > file), persisted `data_dir/provisioned_groups.json` (mode `0600`) tracking only `POST /sessions` groups (rollback removes the entry, activity touches from inbox/register/unregister/send), bounded sweeper deleting idle groups via `delete_chat` + inbox cleanup with retry and `pruned` tombstones/`GET /inbox` signal; extension clears a pruned group/cursor, idles lazily until the next notification silently provisions a fresh group (eager provisions on next tick, explicit targets unaffected), and prunes state v3 entries by `updated_at` (7 days, current exempt/stamped, malformed preserved); tests and README/`docs/control-api.md` updated. Review fixes: expired-on-load entries are retained for the first sweep, tombstones are GC'd after `max(group_ttl_ms, 7 days)`, the sweep interval has a 1s floor, sweeps run in a monitored task with a pre-delete re-check, the tracker traps exits so `terminate/2` flushes on supervisor shutdown, persist failures retry via a dirty flag, tracking happens after provisioning and surfaces tracker failure as `500`, and the extension re-stamps `updated_at` on successful registration.
- TUI-only extension sessions and lazy group default: extension captures `ctx.mode` at `session_start` and is inert for non-empty non-`tui` string modes (`json`/`print`/`rpc` — zero bridge requests, no state load/migration/write, one token-free stderr line; missing/blank/non-string mode stays active, so `pi --mode json -p --no-session` subagents create no groups/notifications; active→inert races invalidate in-flight polls but still unregister late groups/registrations); lazy group provisioning is now the group-mode default with explicit falsy (`0`/`false`/`no`/`off` env, or file boolean/string falsy) opting back into eager provisioning (precedence/blank/`null`/invalid handling unchanged). Smoke tests (Scenario S + updated I3 matrix and eager opt-outs), README and `docs/control-api.md` updated.
- Lazy group provisioning (opt-in, group mode): `DELTACHAT_BRIDGE_LAZY_GROUP`/`PI_DC_BRIDGE_LAZY_GROUP` env or file `lazy_group`/`lazyGroup` (truthy `1`/`true`/`yes`/`on`, env wins over file, blank/`null` treated as absent with fallthrough, invalid logged+disabled, default off=eager); with no stored group the poll loop idles with no `/sessions`/`/inbox`/`/inbox/register` requests, and the first `shouldNotify`-passing notification provisions/persists/surfaces the invite then sends (failure deduped/redacted, discards that send, provisioning retried on later notifications); concurrent provisioning is single-flight per generation; generation/shutdown guards unregister late groups with no state; stored-group reuse unchanged; smoke tests (Scenario I3) and README/control API docs updated (tradeoff: a never-notifying session has no group to receive messages).

### 2026-12-21

- Extension state consolidation: single default `~/.pi/agent/deltachat-bridge-state.json` schema v3 keyed by collision-resistant pi session id (same schema for explicit state paths), directory lock with owner nonce/dead-pid recovery and timeout-safe read-only/no-write behavior, atomic `wx` temp+fsync write mode `0600`, legacy shared v1/v2 conversion and sibling `deltachat-bridge-state.<component>.json`/`.default.json` import with deterministic precedence and cleanup, malformed/unsupported main files preserved, session/proto key safety, reload generation guards; smoke tests and README/control API docs updated.

- Linux install script: added idempotent `scripts/install-linux.sh` (root/systemd/path pre-flight, idempotent user/group/home, non-destructive release copy with stop-before-copy and failure restart recovery, root-owned `0750` config/env dir with service-owned config and root-only cookie env, guarded config/cookie validation, templated systemd unit, `--no-start` semantics), rewrote `docs/linux.md` script-first with manual reference, README mention, static/behavioral installer tests.

- Linux systemd deployment: bundled `pi_dc_bridge.service` overlay (neutral user/paths, env-file cookie/overrides, foreground release start, tolerant RPC stop, `UMask=0077`, runtime dir, restart/timeout settings), `docs/linux.md` general systemd install/update/log/health/PATH/epmd guidance, README links, generalized executable PATH hint, and unit/docs regression tests.

- Test stability: `FakeDcServer` now ignores incomplete `.tmp` incoming files so atomic writes from `TestHelpers.write_incoming/2` no longer race ingestion and cause sporadic `File.RenameError` failures; regression test added.

- Group-per-session external sessions: removed named-session multiplexing (`PiDcBridge.Session`, `@<session>`/`/sessions`, session params/tags, session-keyed Inbox) and flattened Inbox queues/registrations/persistence with v2 migration; added `POST /sessions` to provision a DC group per pi session from allowlisted key-contacts (or SecureJoin `join_qr` fallback, with best-effort cleanup on failure), extended `/send` to authorize fully allowlisted Single/Group/VerifiedGroup chats, made the extension target optional with per-pi-session state files, one-time legacy/`.default.json` migration, group reuse on reload/new group per session, invite surfacing, and invalid-target guards; tests and docs updated.

- Group-per-session reviewer fixes: `/send` address-derived authorization only for case-insensitive `Single`/`Group`/`VerifiedGroup` chats (other/missing types denied, `get_contact`/`get_chat_contacts` failures deny); `POST /sessions` halts 500 on contact lookup/`get_contact` RPC errors, rejects control characters in group names, orders welcome before registration, and best-effort deletes (`delete_chat` + unregister if registered) a group created before a later step fails; Bearer auth uses `secure_compare`. Extension: invalid explicit targets warn and disable polling instead of provisioning a group, legacy/`.default.json` state migration is one-time (source renamed `.migrated`), and a group arriving after shutdown is unregistered with no state written. Smoke/Elixir regression tests and docs updated.

### 2026-12-20

- Flaky test cleanup: added `TestHelpers.stop_if_alive/1` (alive check +
  `GenServer.stop` wrapped in `try/catch :exit`) and switched all `on_exit`
  `if Process.alive?(x), do: GenServer.stop(x)` cleanup to it, so a linked
  process already dying no longer fails the test in `on_exit`.

- Named external sessions: shared session normalizer (`default` legacy);
  Inbox queues/registrations keyed by session with v2 persistence and
  legacy-format migration; control API `session` params on
  register/unregister/inbox/send (400 `invalid session`), `[session] `
  outbound prefix before truncation/log/telemetry; Router `@<session>`
  routing, `/sessions`, ambiguity/unknown replies; extension session
  config/env, per-session state file (`...state.<session>.json`) with
  legacy state migration, target+session cursor keys, session on all
  requests. Smoke and Elixir regression tests added; docs updated.

- Named-session review fixes: static external entries are now only a
  `default` fallback when no runtime session is registered; explicit
  `session: null` is 400; re-registration after expiry force-persists;
  bare/unknown `@` tokens reply usage/unknown correctly; whitespace-only
  file sends stay untagged; shared explicit state files documented as
  sequential-only. Regression tests added.

- rc.d restart stop wait: `pi_dc_bridge_stop` now waits (0.2s polls up to `pi_dc_bridge_stop_timeout`, default 15s) for the pid to exit and clears stale pidfile before returning, with SIGTERM/SIGKILL fallback, so `service pi_dc_bridge restart` (as root) no longer races `daemon(8)`'s pidfile lock or the control port; `start` removes dead/invalid stale pidfiles but never a live one. Tests cover wait/cleanup/invalid-pid safety and `sh -n`; FreeBSD docs updated.

- Extension cursor persistence: per-target inbox epoch/`after` saved to an atomic mode-`0600` state file (`DELTACHAT_BRIDGE_STATE`/`PI_DC_BRIDGE_STATE`, default `~/.pi/agent/deltachat-bridge-state.json`, no token) so a reload with the same epoch resumes without reinjection, while an epoch change resets to `0`; malformed state falls back safely. Smoke coverage added; docs updated.

- FreeBSD deployment: idempotent `scripts/install-freebsd.sh` (POSIX `sh`; release/config/cookie/service user/dirs/rc.d/sysrc, `--config`/`--release`/`--no-start`), `docs/freebsd.md` condensed around it with local `pi`/Node-under-service-user `pi_dc_bridge_user` and `pi_dc_bridge_env="PATH=..."` guidance, and config executable errors now mention `PATH`/current environment and `pi_dc_bridge_env`; tests cover script syntax/content/help and the error hint.

- Log rotation: file logging rotates by size via OTP `logger_std_h` (`max_no_bytes`/`max_no_files`), bounded by `log_max_no_bytes` (default `5242880`, positive integer; no `infinity`) and `log_max_no_files` (default `5`, non-negative; `0` keeps no archives, `.0` newest), configurable via CLI/env/JSON (plus `log_max_bytes`/`log_max_files` aliases) and applied only when `LOG_FILE`/prod `bridge.log` enables file logging. Tests cover parsing/validation and real rotation with capped archives; README/FreeBSD docs updated.

- Reviewer follow-ups on release candidate hardening: head-keeping
  truncated stream buffer, tool-only `Done.` edit retry, Router monitor
  demonitor on resubscribe, single-chmod inbox persist, case-insensitive
  single-chat `/send` check, extension cursor advance/cleanup on races
  with shutdown. Regression tests added.

- Release candidate hardening: rc.d ordering/neutral service user; DC/pi
  client exit safety with queued-caller failures and poll backoff; async
  Router subscription; pi non-text delta filtering, capped buffers,
  tool-only finalization, and queue preservation; external attachment
  feedback; send-control ambiguous/group rejection and outbound truncation
  (`/health` stays unauthenticated); config atom-leak removal, `--ack`,
  `send_control_bind` validation, and positive external chat ids; extension
  shutdown gates; private inbox temp files. Regression tests added.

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
