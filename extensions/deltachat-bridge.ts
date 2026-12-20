/**
 * Delta Chat bridge extension for pi.
 *
 * Polls the local pi-dc-bridge control API (`GET /inbox`) for messages mapped
 * to this interactive pi session, injects them with
 * `pi.sendUserMessage(text, { deliverAs: "steer" })`, and posts the latest
 * assistant text to `/send` when the run settles.
 *
 * The `notify` level controls terminal-originated notifications:
 * `high` sends on every settle, `low` (default) only for long terminal runs,
 * and `none` never for terminal runs. Runs that received a Delta Chat message
 * are always answered at every level.
 *
 * Configuration comes from environment variables or an untracked local JSON
 * file (`~/.pi/agent/deltachat-bridge.json` by default). The token is never
 * logged or committed.
 */

import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

type NotifyLevel = "high" | "low" | "none";

type BridgeConfig = {
  url: string;
  token?: string;
  chatId?: number;
  address?: string;
  // Normalized explicit session name; undefined = legacy mode (no `session`
  // field is sent anywhere and the bridge treats the inbox as `default`).
  session?: string;
  pollMs: number;
  notify: NotifyLevel;
  longRunMs: number;
};

const SESSION_RE = /^[a-z0-9._-]{1,32}$/;
const SESSION_ENV_NAMES = ["DELTACHAT_BRIDGE_SESSION", "PI_DC_BRIDGE_SESSION"];
const SESSION_FILE_KEYS = ["session", "session_name", "sessionName"];
const DEFAULT_SESSION = "default";

function parseSession(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const normalized = value.trim().toLowerCase();
  if (normalized === "" || !SESSION_RE.test(normalized)) {
    process.stderr.write(
      "[deltachat-bridge] ignoring invalid session name; using legacy mode\n"
    );
    return undefined;
  }
  return normalized;
}

function parseAddress(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const address = value.trim().toLowerCase();
  return address !== "" ? address : undefined;
}

const DEFAULT_URL = "http://127.0.0.1:4567";
const DEFAULT_POLL_MS = 2000;
const DEFAULT_NOTIFY: NotifyLevel = "low";
const DEFAULT_LONG_RUN_MS = 60000;
const REQUEST_TIMEOUT_MS = 5000;
const UNREGISTER_TIMEOUT_MS = 1000;
const REGISTER_REFRESH_MS = 60000;
const CONFIG_FILENAME = ".pi/agent/deltachat-bridge.json";
const STATE_FILENAME = ".pi/agent/deltachat-bridge-state.json";
const STATE_DIR = ".pi/agent";

function defaultStatePath(session: string): string {
  return path.join(
    os.homedir(),
    STATE_DIR,
    `deltachat-bridge-state.${session}.json`
  );
}

function explicitStateEnv(): string | undefined {
  return firstEnv(["DELTACHAT_BRIDGE_STATE", "PI_DC_BRIDGE_STATE"]);
}

type SavedCursor = { epoch: string; after: number };

let stateTmpCounter = 0;

function resolveStatePath(cfg?: BridgeConfig): string {
  return (
    explicitStateEnv() ||
    defaultStatePath(cfg?.session ?? DEFAULT_SESSION)
  );
}

function targetKey(cfg: BridgeConfig): string {
  const target = cfg.address
    ? `address:${cfg.address}`
    : `chat_id:${String(cfg.chatId)}`;
  return `${target}|${cfg.session ?? DEFAULT_SESSION}`;
}

// Legacy cursor keys had no `|session` suffix; they belong to `default`.
// Only a well-formed `|<session>` suffix counts as already normalized;
// a stray `|` elsewhere (e.g. in a hand-edited key) does not.
function normalizeStateKey(key: string): string {
  return /\|[a-z0-9._-]{1,32}$/.test(key) ? key : `${key}|${DEFAULT_SESSION}`;
}

function parseNonNegativeInt(value: unknown): number | undefined {
  if (typeof value === "number" && Number.isInteger(value) && value >= 0) return value;
  if (typeof value === "string" && value.trim() !== "") {
    const n = Number(value.trim());
    if (Number.isInteger(n) && n >= 0) return n;
  }
  return undefined;
}

function loadState(statePath: string): Map<string, SavedCursor> {
  const result = new Map<string, SavedCursor>();
  const file = readLocalFile(statePath);
  if (Object.keys(file).length === 0) return result;
  if (file.version !== undefined && file.version !== 1) return result;
  const targets = file.targets;
  if (!targets || typeof targets !== "object" || Array.isArray(targets)) return result;

  let sawInvalid = false;
  for (const [key, entry] of Object.entries(targets as Record<string, unknown>)) {
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) {
      sawInvalid = true;
      continue;
    }
    const record = entry as Record<string, unknown>;
    // Only epoch/after are read; a `token` field, if present in a stale or
    // hand-edited file, is deliberately ignored and never echoed.
    const epoch = record.epoch;
    const after = parseNonNegativeInt(record.after);
    if (typeof epoch !== "string" || epoch.trim() === "" || after === undefined) {
      sawInvalid = true;
      continue;
    }
    result.set(normalizeStateKey(key), { epoch, after });
  }
  if (sawInvalid) {
    process.stderr.write(
      `[deltachat-bridge] ignoring invalid entries in state file: ${statePath}\n`
    );
  }
  return result;
}

function saveState(statePath: string, map: Map<string, SavedCursor>): void {
  let tmpPath: string | null = null;
  try {
    const dir = path.dirname(statePath);
    fs.mkdirSync(dir, { recursive: true });
    tmpPath = `${statePath}.tmp-${process.pid}-${++stateTmpCounter}`;
    const payload = JSON.stringify({
      version: 1,
      targets: Object.fromEntries(map.entries()),
    });
    fs.writeFileSync(tmpPath, payload, { mode: 0o600 });
    try {
      fs.chmodSync(tmpPath, 0o600);
    } catch {
      // Best effort; rename below still only exposes the tmp file's mode.
    }
    fs.renameSync(tmpPath, statePath);
    tmpPath = null;
    try {
      fs.chmodSync(statePath, 0o600);
    } catch {
      // Best effort.
    }
  } catch {
    // Log the path only: exception text could contain file content.
    process.stderr.write(`[deltachat-bridge] failed to save state file: ${statePath}\n`);
    if (tmpPath) {
      try {
        fs.unlinkSync(tmpPath);
      } catch {
        // ignore
      }
    }
  }
}

function firstEnv(names: string[]): string | undefined {
  for (const name of names) {
    const value = process.env[name];
    if (typeof value === "string" && value.trim() !== "") return value.trim();
  }
  return undefined;
}

function readLocalFile(filePath: string): Record<string, unknown> {
  try {
    if (!fs.existsSync(filePath)) return {};
    const raw = fs.readFileSync(filePath, "utf8");
    const parsed = JSON.parse(raw);
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
      return parsed as Record<string, unknown>;
    }
    process.stderr.write(`[deltachat-bridge] invalid config file (expected an object): ${filePath}\n`);
    return {};
  } catch {
    // Do not include the exception message: a malformed file could echo the token.
    process.stderr.write(`[deltachat-bridge] failed to read config file: ${filePath}\n`);
    return {};
  }
}

function parsePositiveInt(value: unknown): number | undefined {
  if (typeof value === "number" && Number.isInteger(value) && value > 0) return value;
  if (typeof value === "string" && value.trim() !== "") {
    const n = Number(value.trim());
    if (Number.isInteger(n) && n > 0) return n;
  }
  return undefined;
}

function parseNotifyLevel(value: unknown): NotifyLevel | undefined {
  if (typeof value !== "string") return undefined;
  const level = value.trim().toLowerCase();
  if (level === "high" || level === "low" || level === "none") return level;
  return undefined;
}

function loadConfig(): BridgeConfig | null {
  const configPath =
    firstEnv(["DELTACHAT_BRIDGE_CONFIG", "PI_DC_BRIDGE_CONFIG"]) ||
    path.join(os.homedir(), CONFIG_FILENAME);

  const file = readLocalFile(configPath);

  const fileUrl =
    (typeof file.url === "string" && file.url) ||
    (typeof file.bridge_url === "string" && file.bridge_url) ||
    (typeof file.bridgeUrl === "string" && file.bridgeUrl) ||
    undefined;

  const fileToken =
    (typeof file.token === "string" && file.token) ||
    (typeof file.bridge_token === "string" && file.bridge_token) ||
    undefined;

  const fileChatId = file.chat_id ?? file.chatId ?? file.chatID;

  const filePollMs = file.poll_ms ?? file.pollMs;

  const rawUrl =
    firstEnv(["DELTACHAT_BRIDGE_URL", "PI_DC_BRIDGE_URL"]) || fileUrl || DEFAULT_URL;

  const token =
    firstEnv(["DELTACHAT_BRIDGE_TOKEN", "PI_DC_BRIDGE_TOKEN"]) ||
    fileToken ||
    undefined;

  const envAddress = parseAddress(
    firstEnv(["DELTACHAT_BRIDGE_CHAT_ADDRESS", "PI_DC_BRIDGE_CHAT_ADDRESS"])
  );
  const envChatIdRaw = firstEnv(["DELTACHAT_BRIDGE_CHAT_ID", "PI_DC_BRIDGE_CHAT_ID"]);
  const fileAddress =
    parseAddress(file.address) ??
    parseAddress(file.chat_address) ??
    parseAddress(file.chatAddress);

  // Env takes precedence over the file as a source; within a source an
  // address target wins over a chat-id target. Falling back to the file
  // chat id happens only when env supplies neither target.
  let address: string | undefined;
  let chatId: number | undefined;
  if (envAddress !== undefined) {
    address = envAddress;
  } else if (envChatIdRaw !== undefined) {
    chatId = parsePositiveInt(envChatIdRaw);
  } else if (fileAddress !== undefined) {
    address = fileAddress;
  } else {
    chatId = parsePositiveInt(fileChatId);
  }
  if (address === undefined && chatId === undefined) return null;

  const pollMs =
    parsePositiveInt(firstEnv(["DELTACHAT_BRIDGE_POLL_MS", "PI_DC_BRIDGE_POLL_MS"])) ??
    parsePositiveInt(filePollMs) ??
    DEFAULT_POLL_MS;

  const notifyRaw =
    firstEnv(["DELTACHAT_BRIDGE_NOTIFY", "PI_DC_BRIDGE_NOTIFY"]) ??
    file.notify ??
    file.notify_level ??
    file.notifyLevel;

  let notify = DEFAULT_NOTIFY;
  if (notifyRaw !== undefined && notifyRaw !== null && notifyRaw !== "") {
    const parsedNotify = parseNotifyLevel(notifyRaw);
    if (parsedNotify) {
      notify = parsedNotify;
    } else {
      process.stderr.write(
        `[deltachat-bridge] invalid notify level; using ${DEFAULT_NOTIFY}\n`
      );
    }
  }

  const fileLongRunMs = file.long_run_ms ?? file.longRunMs;

  const longRunMs =
    parsePositiveInt(
      firstEnv(["DELTACHAT_BRIDGE_LONG_RUN_MS", "PI_DC_BRIDGE_LONG_RUN_MS"])
    ) ??
    parsePositiveInt(fileLongRunMs) ??
    DEFAULT_LONG_RUN_MS;

  const url = String(rawUrl).trim().replace(/\/+$/, "");
  if (!url) return null;

  // Env takes precedence over file keys; an invalid explicit value falls
  // back to legacy mode (no session) rather than to the other source.
  const sessionEnv = firstEnv(SESSION_ENV_NAMES);
  let session: string | undefined;
  if (sessionEnv !== undefined) {
    session = parseSession(sessionEnv);
  } else {
    for (const key of SESSION_FILE_KEYS) {
      if (file[key] !== undefined) {
        session = parseSession(file[key]);
        break;
      }
    }
  }

  return {
    url,
    token: token || undefined,
    chatId,
    address,
    session,
    pollMs,
    notify,
    longRunMs,
  };
}

function redact(message: string, token?: string): string {
  if (!token) return message;
  return message.split(token).join("***");
}

function errorMessage(error: unknown): string {
  if (!(error instanceof Error)) return String(error);

  const cause = (error as { cause?: unknown }).cause;
  let suffix = "";

  if (cause && typeof cause === "object" && "code" in cause) {
    const code = (cause as { code?: unknown }).code;
    if (typeof code === "string" && code !== "") suffix = ` (${code})`;
  } else if (cause instanceof Error && cause.message) {
    suffix = ` (${cause.message})`;
  }

  return `${error.message}${suffix}`;
}

function failureDetail(error: unknown, token?: string): string {
  return redact(errorMessage(error), token);
}

function logFailure(prefix: string, error: unknown, token?: string): void {
  process.stderr.write(`[deltachat-bridge] ${prefix}: ${failureDetail(error, token)}\n`);
}

function shouldNotify(
  cfg: BridgeConfig,
  runExternal: boolean,
  runStartedAt: number | null
): boolean {
  if (runExternal) return true;
  if (cfg.notify === "none") return false;
  if (cfg.notify === "high") return true;
  if (runStartedAt === null) return false;
  return Date.now() - runStartedAt >= cfg.longRunMs;
}

function extractAssistantText(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  const parts: string[] = [];
  for (const block of content) {
    if (
      block &&
      typeof block === "object" &&
      (block as { type?: unknown }).type === "text" &&
      typeof (block as { text?: unknown }).text === "string"
    ) {
      parts.push((block as { text: string }).text);
    }
  }
  return parts.join("\n");
}

async function fetchJson(
  url: string,
  init: RequestInit,
  label: string,
  timeoutMs: number = REQUEST_TIMEOUT_MS
): Promise<any> {
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const response = await fetch(url, { ...init, signal: controller.signal });
    if (!response.ok) {
      throw new Error(`${label} HTTP ${response.status}`);
    }
    return await response.json();
  } finally {
    clearTimeout(timeout);
  }
}

export default function (pi: ExtensionAPI) {
  let config: BridgeConfig | null = null;
  let timer: ReturnType<typeof setInterval> | null = null;
  let polling = false;
  let lastEpoch: string | null = null;
  let after = 0;
  let latestAssistantText = "";
  let runStartedAt: number | null = null;
  let runExternal = false;
  let lastPollError: string | null = null;
  let lastInjectError: string | null = null;
  let lastRegisterAt: number | null = null;
  let lastRegisterError: string | null = null;
  let stopped = false;
  let savedByTarget = new Map<string, SavedCursor>();
  let statePath = resolveStatePath();

  const loadStateForConfig = (cfg: BridgeConfig): Map<string, SavedCursor> => {
    const resolved = resolveStatePath(cfg);
    const loaded = loadState(resolved);
    // One-time legacy migration: the old default state file
    // (`deltachat-bridge-state.json`) is adopted into the per-session
    // `...state.default.json` file (keys normalized to `|default` by
    // loadState) so reloading does not lose the cursor and reinject.
    if (
      !explicitStateEnv() &&
      (cfg.session ?? DEFAULT_SESSION) === DEFAULT_SESSION &&
      !fs.existsSync(resolved)
    ) {
      const legacyPath = path.join(os.homedir(), STATE_FILENAME);
      if (legacyPath !== resolved && fs.existsSync(legacyPath)) {
        const legacy = loadState(legacyPath);
        // Only write the migrated file when there is actually a cursor
        // to migrate; an empty/malformed legacy file creates nothing.
        if (legacy.size > 0) saveState(resolved, legacy);
        return legacy;
      }
    }
    return loaded;
  };
  let stateTargetKey = "";

  const persistCursor = (): void => {
    if (lastEpoch === null || stateTargetKey === "") return;
    savedByTarget.set(stateTargetKey, { epoch: lastEpoch, after });
    saveState(statePath, savedByTarget);
  };

  const advanceCursor = (seq: number): void => {
    after = seq;
    persistCursor();
  };

  const authHeaders = (cfg: BridgeConfig): Record<string, string> => {
    const headers: Record<string, string> = {};
    if (cfg.token) headers["authorization"] = `Bearer ${cfg.token}`;
    return headers;
  };

  const fetchInbox = async (cfg: BridgeConfig, afterSeq: number): Promise<any> => {
    const target = cfg.address
      ? `address=${encodeURIComponent(cfg.address)}`
      : `chat_id=${encodeURIComponent(String(cfg.chatId))}`;
    const sessionParam =
      cfg.session !== undefined
        ? `&session=${encodeURIComponent(cfg.session)}`
        : "";
    const url = `${cfg.url}/inbox?${target}&after=${afterSeq}${sessionParam}`;
    const headers = authHeaders(cfg);
    return await fetchJson(url, { method: "GET", headers }, "inbox");
  };

  const registerExternal = async (cfg: BridgeConfig): Promise<void> => {
    if (stopped) return;
    const now = Date.now();
    if (lastRegisterAt !== null && now - lastRegisterAt < REGISTER_REFRESH_MS) return;

    const headers = authHeaders(cfg);
    headers["content-type"] = "application/json";
    const body: Record<string, unknown> = cfg.address
      ? { address: cfg.address }
      : { chat_id: cfg.chatId };
    if (cfg.session !== undefined) body.session = cfg.session;

    try {
      await fetchJson(
        `${cfg.url}/inbox/register`,
        { method: "POST", headers, body: JSON.stringify(body) },
        "register"
      );
      if (stopped) {
        // Shutdown raced this registration: the server may now hold a
        // registration whose response landed after session_shutdown
        // already unregistered. Undo it (idempotent) before returning so
        // shutdown cannot leave a lingering 5-minute registration.
        await unregisterExternal(cfg);
        return;
      }
      lastRegisterAt = Date.now();
      lastRegisterError = null;
    } catch (error) {
      const detail = failureDetail(error, cfg.token);
      if (detail !== lastRegisterError) {
        lastRegisterError = detail;
        logFailure("register failed", error, cfg.token);
      }
    }
  };

  const unregisterExternal = async (cfg: BridgeConfig): Promise<void> => {
    const headers = authHeaders(cfg);
    headers["content-type"] = "application/json";
    const body: Record<string, unknown> = cfg.address
      ? { address: cfg.address }
      : { chat_id: cfg.chatId };
    if (cfg.session !== undefined) body.session = cfg.session;

    try {
      await fetchJson(
        `${cfg.url}/inbox/unregister`,
        { method: "POST", headers, body: JSON.stringify(body) },
        "unregister",
        UNREGISTER_TIMEOUT_MS
      );
    } catch (error) {
      logFailure("unregister failed", error, cfg.token);
    }

    lastRegisterAt = null;
  };

  const postReply = async (cfg: BridgeConfig, text: string): Promise<void> => {
    const headers = authHeaders(cfg);
    headers["content-type"] = "application/json";
    const body: Record<string, unknown> = cfg.address
      ? { address: cfg.address, text }
      : { chat_id: cfg.chatId, text };
    // The bridge applies the `[session] ` tag; never prefix text here.
    if (cfg.session !== undefined) body.session = cfg.session;
    await fetchJson(
      `${cfg.url}/send`,
      { method: "POST", headers, body: JSON.stringify(body) },
      "send"
    );
  };

  const pollOnce = async (): Promise<void> => {
    const cfg = config;
    if (!cfg || polling || stopped) return;
    polling = true;

    try {
      let response: any = null;

      for (let attempt = 0; attempt < 2; attempt++) {
        response = await fetchInbox(cfg, after);
        if (stopped) return;
        const epoch = response && typeof response.epoch === "string" ? response.epoch : "";
        if (!epoch) {
          throw new Error("inbox response missing epoch");
        }

        if (lastEpoch === null) {
          const saved = savedByTarget.get(stateTargetKey);
          if (saved && saved.epoch === epoch) {
            // Reload with the same bridge epoch: the first poll already
            // used the persisted cursor optimistically (see startPolling),
            // so this response only contains unseen messages.
            lastEpoch = epoch;
            after = saved.after;
            await registerExternal(cfg);
            break;
          }
          if (saved) {
            // Epoch changed while away: discard this response (fetched
            // with the stale cursor) and refetch from 0 in the new epoch.
            lastEpoch = epoch;
            after = 0;
            persistCursor();
            response = null;
            lastRegisterAt = null;
            await registerExternal(cfg);
            continue;
          }
          lastEpoch = epoch;
          after = 0;
          await registerExternal(cfg);
          break;
        }

        if (epoch !== lastEpoch) {
          // Bridge restarted: reset the cursor and refetch from the new epoch.
          lastEpoch = epoch;
          after = 0;
          persistCursor();
          response = null;
          lastRegisterAt = null;
          await registerExternal(cfg);
          continue;
        }

        await registerExternal(cfg);
        break;
      }

      if (!response || stopped) return;

      lastPollError = null;

      const messages = Array.isArray(response.messages) ? response.messages.slice() : [];
      messages.sort((a: any, b: any) => (a?.seq ?? 0) - (b?.seq ?? 0));

      for (const message of messages) {
        if (stopped) return;
        const seq = typeof message?.seq === "number" ? message.seq : null;
        if (seq === null || seq <= after) continue;

        const text = typeof message.text === "string" ? message.text : "";

        if (text.trim() !== "") {
          if (stopped) return;
          try {
            await Promise.resolve(pi.sendUserMessage(text, { deliverAs: "steer" }));
          } catch (error) {
            // Keep `after` unchanged so the same message is retried next poll.
            const detail = failureDetail(error, cfg.token);
            if (detail !== lastInjectError) {
              lastInjectError = detail;
              logFailure("inject failed", error, cfg.token);
            }
            return;
          }

          // Advance the cursor immediately after a successful injection,
          // before any stopped guard, so a shutdown during injection does
          // not cause the same message to be reinjected after a restart.
          advanceCursor(seq);
          lastInjectError = null;
          runExternal = true;
          if (stopped) return;
        } else {
          if (stopped) return;
          advanceCursor(seq);
        }
      }
    } catch (error) {
      const detail = failureDetail(error, cfg.token);
      if (detail !== lastPollError) {
        lastPollError = detail;
        logFailure("inbox poll failed", error, cfg.token);
      }
    } finally {
      polling = false;
    }
  };

  const startPolling = (): void => {
    stopped = false;
    if (timer) {
      clearInterval(timer);
      timer = null;
    }

    config = loadConfig();

    if (config) {
      statePath = resolveStatePath(config);
      stateTargetKey = targetKey(config);
      savedByTarget = loadStateForConfig(config);
      lastEpoch = null;
      // Optimistically resume the persisted cursor: the first poll then
      // carries it directly when the epoch is unchanged. If the epoch
      // turns out to have changed, pollOnce discards that response and
      // refetches from 0 (see the `lastEpoch === null` branch there).
      after = savedByTarget.get(stateTargetKey)?.after ?? 0;
      lastRegisterAt = null;
    }

    if (!config) {
      process.stderr.write(
        "[deltachat-bridge] not configured: set DELTACHAT_BRIDGE_CHAT_ADDRESS or DELTACHAT_BRIDGE_CHAT_ID and DELTACHAT_BRIDGE_URL or create ~/.pi/agent/deltachat-bridge.json\n"
      );
      return;
    }

    const interval = setInterval(() => {
      void pollOnce();
    }, config.pollMs);

    if (typeof (interval as any).unref === "function") {
      (interval as any).unref();
    }

    timer = interval;
    void pollOnce();
  };

  const stopPolling = (): void => {
    // Flush the current cursor before stopping (best effort; saveState
    // already logs path-only on failure and never throws).
    try {
      persistCursor();
    } catch {
      // persistCursor/saveState are best-effort by design.
    }
    stopped = true;
    if (timer) {
      clearInterval(timer);
      timer = null;
    }
  };

  pi.on("session_start", async () => {
    startPolling();
  });

  pi.on("session_shutdown", async () => {
    stopPolling();
    const cfg = config;
    if (cfg) await unregisterExternal(cfg);
  });

  pi.on("agent_start", async () => {
    if (runStartedAt === null) runStartedAt = Date.now();
  });

  pi.on("message_end", async (event: any) => {
    const message = event?.message;
    if (!message || message.role !== "assistant") return;
    latestAssistantText = extractAssistantText(message.content);
  });

  pi.on("agent_settled", async () => {
    const text = latestAssistantText.trim();
    const startedAt = runStartedAt;
    const external = runExternal;
    latestAssistantText = "";
    runStartedAt = null;
    runExternal = false;

    if (stopped) return;
    if (!text) return;

    const cfg = config ?? loadConfig();
    if (!cfg) return;
    if (!shouldNotify(cfg, external, startedAt)) return;

    try {
      await postReply(cfg, text);
    } catch (error) {
      logFailure("send failed", error, cfg.token);
    }
  });
}
