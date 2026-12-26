# Bridge behavior

Runtime details for chat handling, attachments, progress messages, failures
and metrics. See [README.md](../README.md) for setup and configuration, and
[configuration.md](configuration.md) for the full config reference.

## Messages and steering

A message is accepted when its sender address **or** its chat id is on the
allowlist; messages matching neither are ignored.

While a chat is running, a new message goes to pi `steer` (default),
`follow_up`, or the local queue depending on the effective steering mode. With
`ack_enabled` the bridge replies `Queued.` for queued messages.

Commands are gated per chat: a chat uses its `chats` entry's `commands` if
set, otherwise the global `commands`. Unknown commands and known-but-disallowed
commands get distinct replies listing the supported set. The sender allowlist
is unchanged.

`/cd` ignores surrounding whitespace and is refused while running. `/new`
starts a new pi session while idle and is refused while running. `/model`
reapplies the selected model after a restart or `/cd`.

## Attachments

Messages with a file are accepted even with an empty caption. Commands with
attachments are rejected. Attachments are saved under
`<data_dir>/attachments/chat_<chat_id>/<msg_id>_<sanitized-filename>`,
traversal is stripped from the filename, and files larger than
`max_attachment_bytes` are rejected. The prompt gets
`Attachment saved at: <path>` appended. Images are also passed to pi as base64
image payloads, including for queued messages; other files are referenced by
path only.

Attachments in external chats are rejected with
`attachments are not supported in external chats`.

## Progress and failures

One progress message per run is created after the debounce timer from text
deltas and tool call names, then edited at the capped rate and finalized at
`message_end` / `agent_settled`. Runs shorter than the debounce send only the
final reply.

A dead pi process restarts only the chat that owned it; crash and error
messages are surfaced in that chat.

## External pi sessions

A message is routed to an external pi session instead of a bridge chat when
its chat id is in `external_chat_ids`, its sender address is in
`external_chat_addresses`, or the pi extension registered the chat at runtime.
There is no `@session` prefix or `/sessions` chat command. Text is pushed
directly to that chat id's single inbox queue. Runtime registrations via
`POST /inbox/register` expire after 5 minutes without refresh and survive a
bridge restart; static `external_chat_ids` / `external_chat_addresses` are the
fallback. See [control-api.md](control-api.md) for the inbox, registration
and session endpoints.

## Metrics

When `metrics_port` is non-zero the bridge serves Prometheus metrics on
`metrics_bind` (loopback by default):

```sh
curl -sS http://127.0.0.1:9100/metrics
```

Exported series:

- `pi_dc_bridge_run_started_total`
- `pi_dc_bridge_run_completed_total`
- `pi_dc_bridge_run_duration_ms_sum`
- `pi_dc_bridge_run_duration_ms_count`
- `pi_dc_bridge_run_failed_total`
- `pi_dc_bridge_outbound_sends_total`
- `pi_dc_bridge_outbound_chars_total`
- `pi_dc_bridge_outbound_bytes_total`
- `pi_dc_bridge_dc_errors_total`

`GET /metrics` returns HTTP 200 with
`text/plain; version=0.0.4; charset=utf-8`; other methods or paths return 404.
