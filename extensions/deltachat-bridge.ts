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
  // True when an explicit address/chat-id target was configured but is
  // invalid (e.g. DELTACHAT_BRIDGE_CHAT_ID=abc/0 or an invalid file
  // chat_id/address). Polling is disabled in that case instead of silently
  // falling back to group provisioning.
  invalidExplicitTarget?: boolean;
  // Optional configured group-name override (env/file). When no explicit
  // target is configured the extension provisions/reuses a group via
  // POST /sessions using this name if set.
  groupName?: string;
  pollMs: number;
  notify: NotifyLevel;
  longRunMs: number;
};

const DEFAULT_SESSION = "default";
const GROUP_NAME_ENV_NAMES = [
  "DELTACHAT_BRIDGE_GROUP_NAME",
  "PI_DC_BRIDGE_GROUP_NAME",
];
const GROUP_NAME_FILE_KEYS = ["group_name", "groupName"];

function sanitizeSessionIdComponent(value: unknown): string {
  if (typeof value !== "string") return "default";
  const sanitized = value
    .trim()
    .replace(/[^A-Za-z0-9._-]/g, "_")
    .replace(/^\.+/, "")
    .slice(0, 64);
  return sanitized !== "" ? sanitized : "default";
}

function clampGroupName(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  if (trimmed === "") return undefined;
  return Array.from(trimmed).slice(0, 64).join("");
}

function parseAddress(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const address = value.trim().toLowerCase();
  return address !== "" ? address : undefined;
}

function isValidAddress(value: unknown): boolean {
  if (typeof value !== "string") return false;
  const parts = value.split("@");
  return (
    parts.length === 2 &&
    parts[0] !== "" &&
    parts[1] !== "" &&
    !/\s/.test(value)
  );
}

function isPresentExplicitValue(value: unknown): boolean {
  return (
    value !== undefined &&
    value !== null &&
    !(typeof value === "string" && value.trim() === "")
  );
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

function defaultStatePath(): string {
  return path.join(os.homedir(), STATE_FILENAME);
}

function explicitStateEnv(): string | undefined {
  return firstEnv(["DELTACHAT_BRIDGE_STATE", "PI_DC_BRIDGE_STATE"]);
}

type SavedCursor = {
  epoch: string;
  after: number;
  chat_id?: number;
  name?: string;
};

type SavedGroup = { chat_id: number; name?: string; epoch: string; after: number };

type LoadedState = { targets: Map<string, SavedCursor>; group?: SavedGroup };

type SessionEntry = { targets: Record<string, SavedCursor>; group?: SavedGroup };

type StateStore = { version: 3; sessions: Record<string, SessionEntry> };

let stateTmpCounter = 0;

function resolveStatePath(): string {
  return explicitStateEnv() || defaultStatePath();
}

function targetKey(cfg: BridgeConfig): string {
  if (cfg.address) return `address:${cfg.address}`;
  if (cfg.chatId !== undefined) return `chat_id:${String(cfg.chatId)}`;
  return "group";
}

// Legacy (v1) cursor keys may carry a `|<session>` suffix from the removed
// named-session scheme; strip a well-formed trailing suffix so cursors
// migrate to the flat target keys.
function normalizeStateKey(key: string): string {
  return key.replace(/\|[a-z0-9._-]{1,32}$/, "");
}

function parseNonNegativeInt(value: unknown): number | undefined {
  if (typeof value === "number" && Number.isInteger(value) && value >= 0) return value;
  if (typeof value === "string" && value.trim() !== "") {
    const n = Number(value.trim());
    if (Number.isInteger(n) && n >= 0) return n;
  }
  return undefined;
}

function parseSavedGroup(value: unknown): SavedGroup | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const record = value as Record<string, unknown>;
  const chatId =
    parsePositiveInt(record.chat_id) ?? parsePositiveInt(record.chatId);
  if (chatId === undefined) return undefined;
  const epoch = typeof record.epoch === "string" ? record.epoch : "";
  const after = parseNonNegativeInt(record.after) ?? 0;
  const name =
    typeof record.name === "string" && record.name.trim() !== ""
      ? record.name
      : undefined;
  return { chat_id: chatId, name, epoch, after };
}

function parseSessionEntry(
  raw: unknown,
  statePath?: string
): LoadedState | undefined {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return undefined;
  const file = raw as Record<string, unknown>;
  const result: LoadedState = { targets: new Map<string, SavedCursor>() };

  // Top-level group (v2), falling back to a `group` target entry.
  const group = parseSavedGroup(file.group);
  if (group) result.group = group;

  const targets = file.targets;
  if (!targets || typeof targets !== "object" || Array.isArray(targets)) return result;

  let sawInvalid = false;
  for (const [rawKey, entry] of Object.entries(targets as Record<string, unknown>)) {
    const key = normalizeStateKey(rawKey);
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) {
      sawInvalid = true;
      continue;
    }
    const record = entry as Record<string, unknown>;
    // Only epoch/after/chat_id/name are read; a `token` field, if present
    // in a stale or hand-edited file, is deliberately ignored.
    if (key === "group" || record.chat_id !== undefined || record.chatId !== undefined) {
      const g = parseSavedGroup(record);
      if (g) {
        if (!result.group) result.group = g;
        // Synthesize a cursor entry so poll/resume logic keyed by
        // `stateTargetKey === "group"` works unchanged.
        result.targets.set("group", {
          epoch: g.epoch,
          after: g.after,
          chat_id: g.chat_id,
          name: g.name,
        });
        continue;
      }
      if (key !== "group") {
        // fall through to plain cursor validation below
      } else {
        sawInvalid = true;
        continue;
      }
    }
    const epoch = record.epoch;
    const after = parseNonNegativeInt(record.after);
    if (typeof epoch !== "string" || epoch.trim() === "" || after === undefined) {
      sawInvalid = true;
      continue;
    }
    const chatId = parsePositiveInt(record.chat_id) ?? parsePositiveInt(record.chatId);
    const name =
      typeof record.name === "string" && record.name.trim() !== ""
        ? record.name
        : undefined;
    result.targets.set(key, {
      epoch,
      after,
      ...(chatId !== undefined ? { chat_id: chatId } : {}),
      ...(name !== undefined ? { name } : {}),
    });
  }
  if (!result.group) {
    const g = result.targets.get("group");
    if (g && g.chat_id !== undefined) {
      result.group = { chat_id: g.chat_id, name: g.name, epoch: g.epoch, after: g.after };
    }
  }
  if (sawInvalid && statePath) {
    process.stderr.write(
      `[deltachat-bridge] ignoring invalid entries in state file: ${statePath}\n`
    );
  }
  return result;
}

function parseLegacyState(
  file: Record<string, unknown>,
  statePath?: string
): LoadedState | undefined {
  if (file.version !== undefined && file.version !== 1 && file.version !== 2)
    return undefined;
  return parseSessionEntry(file, statePath);
}

function loadedStateHasData(loaded: LoadedState): boolean {
  return loaded.targets.size > 0 || loaded.group !== undefined;
}

function loadedStateToEntry(loaded: LoadedState): SessionEntry {
  return {
    targets: Object.fromEntries(loaded.targets.entries()),
    ...(loaded.group ? { group: loaded.group } : {}),
  };
}

function entryToLoadedState(entry: SessionEntry | undefined): LoadedState {
  if (!entry) return { targets: new Map<string, SavedCursor>() };
  return parseSessionEntry(entry) ?? { targets: new Map<string, SavedCursor>() };
}

function readStateJsonFile(statePath: string): Record<string, unknown> | null {
  try {
    if (!fs.existsSync(statePath)) return null;
    const parsed = JSON.parse(fs.readFileSync(statePath, "utf8"));
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
      return parsed as Record<string, unknown>;
    }
    return null;
  } catch {
    // Malformed/unreadable state is ignored safely; never log file content.
    return null;
  }
}

// Reads the on-disk file into a v3 store. A legacy v1/v2 (or unversioned)
// file is converted into `store` under `legacySessionKey`; malformed or
// unsupported files yield an empty store. The parsed legacy entry (when
// the file was legacy) is also returned so callers can tell a conversion
// happened.
function readStateStore(
  statePath: string,
  legacySessionKey: string
): { store: StateStore; legacy?: LoadedState } {
  const store: StateStore = { version: 3, sessions: {} };
  const file = readStateJsonFile(statePath);
  if (file === null) return { store };
  if (file.version === 3) {
    const sessions = file.sessions;
    if (sessions && typeof sessions === "object" && !Array.isArray(sessions)) {
      for (const [key, rawEntry] of Object.entries(
        sessions as Record<string, unknown>
      )) {
        const parsed = parseSessionEntry(rawEntry, statePath);
        if (parsed) store.sessions[key] = loadedStateToEntry(parsed);
      }
    }
    return { store };
  }
  const legacy = parseLegacyState(file, statePath);
  if (legacy) {
    if (loadedStateHasData(legacy)) {
      store.sessions[legacySessionKey] = loadedStateToEntry(legacy);
    }
    return { store, legacy };
  }
  return { store };
}

function sleepSync(ms: number): void {
  try {
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
  } catch {
    // Atomics.wait unavailable (should not happen in Node): spin briefly.
    const end = Date.now() + ms;
    while (Date.now() < end) {
      // busy wait fallback
    }
  }
}

type StateLock = { fd: number; lockPath: string };

function lockIsStale(lockPath: string): boolean {
  try {
    const stat = fs.statSync(lockPath);
    if (Date.now() - stat.mtimeMs > 30000) return true;
  } catch {
    return true;
  }
  let pid: number | undefined;
  try {
    const raw = fs.readFileSync(lockPath, "utf8").trim();
    const n = Number(raw);
    if (Number.isInteger(n) && n > 0) pid = n;
  } catch {
    pid = undefined;
  }
  if (pid === undefined) return true;
  try {
    process.kill(pid, 0);
    return false;
  } catch (error) {
    const code = (error as { code?: unknown }).code;
    // ESRCH: no such process -> stale. EPERM: process exists but is
    // owned by someone else -> alive. Anything else: treat as alive to
    // avoid unlinking a lock we cannot prove is stale.
    return code === "ESRCH";
  }
}

function acquireStateLock(statePath: string): StateLock | null {
  const lockPath = `${statePath}.lock`;
  try {
    fs.mkdirSync(path.dirname(statePath), { recursive: true });
  } catch {
    process.stderr.write(`[deltachat-bridge] failed to save state file: ${statePath}\n`);
    return null;
  }
  const deadline = Date.now() + 5000;
  for (;;) {
    try {
      const fd = fs.openSync(lockPath, "wx", 0o600);
      try {
        fs.writeSync(fd, String(process.pid));
      } catch {
        // Pid is advisory (staleness also checks mtime); keep the lock.
      }
      return { fd, lockPath };
    } catch (error) {
      const code = (error as { code?: unknown }).code;
      if (code !== "EEXIST") {
        process.stderr.write(`[deltachat-bridge] failed to save state file: ${statePath}\n`);
        return null;
      }
    }
    if (lockIsStale(lockPath)) {
      try {
        fs.unlinkSync(lockPath);
      } catch {
        // Another process may have removed/recreated it; retry the open.
      }
      continue;
    }
    const remaining = deadline - Date.now();
    if (remaining <= 0) {
      process.stderr.write(`[deltachat-bridge] failed to save state file: ${statePath}\n`);
      return null;
    }
    sleepSync(Math.min(50, remaining));
  }
}

function releaseStateLock(lock: StateLock | null): void {
  if (!lock) return;
  try {
    fs.closeSync(lock.fd);
  } catch {
    // ignore cleanup errors
  }
  try {
    fs.unlinkSync(lock.lockPath);
  } catch {
    // ignore cleanup errors
  }
}

function writeStateV3(statePath: string, store: StateStore): boolean {
  let tmpPath: string | null = null;
  try {
    const dir = path.dirname(statePath);
    fs.mkdirSync(dir, { recursive: true });
    tmpPath = `${statePath}.tmp-${process.pid}-${++stateTmpCounter}`;
    const payload = JSON.stringify({ version: 3, sessions: store.sessions });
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
    return true;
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
    return false;
  }
}

function loadSessionState(statePath: string, sessionId: string): LoadedState {
  const empty: LoadedState = { targets: new Map<string, SavedCursor>() };
  const lock = acquireStateLock(statePath);
  try {
    const sessionKey = sanitizeSessionIdComponent(sessionId);
    const { store, legacy } = readStateStore(statePath, sessionKey);
    let dirty = false;
    if (legacy && loadedStateHasData(legacy)) dirty = true;

    // One-time import of legacy per-session sibling files, only for the
    // default state path (never for an explicit DELTACHAT_BRIDGE_STATE).
    const importedSiblingPaths: string[] = [];
    if (!explicitStateEnv() && statePath === defaultStatePath()) {
      const dir = path.dirname(statePath);
      let names: string[] = [];
      try {
        names = fs.readdirSync(dir);
      } catch {
        names = [];
      }
      names.sort();
      for (const name of names) {
        const match = /^deltachat-bridge-state\.(.+)\.json$/.exec(name);
        if (!match) continue;
        if (name === path.basename(statePath)) continue;
        if (name.endsWith(".migrated")) continue;
        const component = match[1];
        const siblingPath = path.join(dir, name);
        if (siblingPath === statePath) continue;
        const raw = readStateJsonFile(siblingPath);
        if (raw === null) continue;
        const parsed = parseLegacyState(raw);
        if (!parsed || !loadedStateHasData(parsed)) continue;
        const importKey =
          component === DEFAULT_SESSION ? sessionKey : component;
        if (Object.prototype.hasOwnProperty.call(store.sessions, importKey)) continue;
        store.sessions[importKey] = loadedStateToEntry(parsed);
        dirty = true;
        importedSiblingPaths.push(siblingPath);
      }
    }

    if (dirty) {
      if (writeStateV3(statePath, store)) {
        for (const siblingPath of importedSiblingPaths) {
          try {
            fs.unlinkSync(siblingPath);
          } catch {
            // Best effort: a later session may reimport, but never crash.
          }
        }
      }
    }
    return entryToLoadedState(store.sessions[sessionKey]);
  } catch {
    return empty;
  } finally {
    releaseStateLock(lock);
  }
}

function saveSessionState(
  statePath: string,
  sessionId: string,
  targetsMap: Map<string, SavedCursor>,
  group?: SavedGroup
): void {
  const lock = acquireStateLock(statePath);
  try {
    const sessionKey = sanitizeSessionIdComponent(sessionId);
    const { store } = readStateStore(statePath, sessionKey);
    store.sessions[sessionKey] = {
      targets: Object.fromEntries(targetsMap.entries()),
      ...(group ? { group } : {}),
    };
    writeStateV3(statePath, store);
  } catch {
    process.stderr.write(`[deltachat-bridge] failed to save state file: ${statePath}\n`);
  } finally {
    releaseStateLock(lock);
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

  const envAddressRaw = firstEnv([
    "DELTACHAT_BRIDGE_CHAT_ADDRESS",
    "PI_DC_BRIDGE_CHAT_ADDRESS",
  ]);
  const envChatIdRaw = firstEnv(["DELTACHAT_BRIDGE_CHAT_ID", "PI_DC_BRIDGE_CHAT_ID"]);
  const fileAddressKey = ["address", "chat_address", "chatAddress"].find((key) =>
    isPresentExplicitValue(file[key])
  );
  const fileAddressRaw =
    fileAddressKey !== undefined ? file[fileAddressKey] : undefined;

  // Env takes precedence over the file as a source; within a source an
  // address target wins over a chat-id target. Falling back to the file
  // chat id happens only when env supplies neither target. A present but
  // invalid explicit target (winning source) is distinguished from an
  // omitted target: it sets invalidExplicitTarget instead of silently
  // falling into group provisioning. No explicit target at all is fine:
  // group mode provisions/reuses a group.
  let address: string | undefined;
  let chatId: number | undefined;
  let invalidExplicitTarget = false;
  if (envAddressRaw !== undefined) {
    const parsed = parseAddress(envAddressRaw);
    if (parsed !== undefined && isValidAddress(parsed)) address = parsed;
    else invalidExplicitTarget = true;
  } else if (envChatIdRaw !== undefined) {
    const parsedId = parsePositiveInt(envChatIdRaw);
    if (parsedId !== undefined) chatId = parsedId;
    else invalidExplicitTarget = true;
  } else if (fileAddressRaw !== undefined) {
    const parsed = parseAddress(fileAddressRaw);
    if (parsed !== undefined && isValidAddress(parsed)) address = parsed;
    else invalidExplicitTarget = true;
  } else if (isPresentExplicitValue(fileChatId)) {
    const parsedId = parsePositiveInt(fileChatId);
    if (parsedId !== undefined) chatId = parsedId;
    else invalidExplicitTarget = true;
  }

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

  // Optional group-name override: env over file, trimmed, blank ignored.
  let groupName: string | undefined;
  const groupEnv = firstEnv(GROUP_NAME_ENV_NAMES);
  if (groupEnv !== undefined) {
    groupName = clampGroupName(groupEnv);
  } else {
    for (const key of GROUP_NAME_FILE_KEYS) {
      if (file[key] !== undefined) {
        groupName = clampGroupName(file[key]);
        break;
      }
    }
  }

  return {
    url,
    token: token || undefined,
    chatId,
    address,
    invalidExplicitTarget: invalidExplicitTarget || undefined,
    groupName,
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
  let piSessionId = DEFAULT_SESSION;
  let piSessionName: string | undefined;
  let piCwd: string | undefined;
  let groupChatId: number | undefined;
  let groupNameStored: string | undefined;
  let savedGroup: SavedGroup | undefined;
  let lastProvisionError: string | null = null;
  // Latest session_start ctx, kept only so group creation (which happens
  // asynchronously on the first poll tick) can call ctx.ui.notify defensively.
  let sessionContext: any = undefined;

  const loadStateForConfig = (cfg: BridgeConfig): LoadedState => {
    void cfg;
    statePath = resolveStatePath();
    return loadSessionState(statePath, piSessionId);
  };
  let stateTargetKey = "";

  const persistCursor = (): void => {
    if (stateTargetKey === "") return;
    if (stateTargetKey === "group") {
      if (groupChatId === undefined) return;
      savedGroup = {
        chat_id: groupChatId,
        name: groupNameStored,
        epoch: lastEpoch ?? savedGroup?.epoch ?? "",
        after,
      };
      savedByTarget.set("group", {
        epoch: savedGroup.epoch,
        after,
        chat_id: groupChatId,
        name: groupNameStored,
      });
      saveSessionState(statePath, piSessionId, savedByTarget, savedGroup);
      return;
    }
    if (lastEpoch === null) return;
    savedByTarget.set(stateTargetKey, { epoch: lastEpoch, after });
    saveSessionState(statePath, piSessionId, savedByTarget, savedGroup);
  };

  const persistGroupNow = (): void => {
    if (groupChatId === undefined) return;
    savedGroup = {
      chat_id: groupChatId,
      name: groupNameStored,
      epoch: lastEpoch ?? savedGroup?.epoch ?? "",
      after,
    };
    savedByTarget.set("group", {
      epoch: savedGroup.epoch,
      after,
      chat_id: groupChatId,
      name: groupNameStored,
    });
    saveSessionState(statePath, piSessionId, savedByTarget, savedGroup);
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

  const isGroupMode = (cfg: BridgeConfig): boolean =>
    !cfg.invalidExplicitTarget &&
    cfg.address === undefined &&
    cfg.chatId === undefined;

  const effectiveChatId = (cfg: BridgeConfig): number | undefined =>
    cfg.address !== undefined ? undefined : cfg.chatId ?? groupChatId;

  const resolveGroupName = (cfg: BridgeConfig): string => {
    const configured = clampGroupName(cfg.groupName);
    if (configured) return configured;
    const fromSession = clampGroupName(piSessionName);
    if (fromSession) return fromSession;
    const cwd = piCwd || process.cwd();
    const base = path.basename(cwd);
    const fromCwd = clampGroupName(base === "/" || base === "." ? "" : base);
    if (fromCwd) return fromCwd;
    return "pi";
  };

  // Surface a SecureJoin invite returned at group creation so the operator
  // can give it to allowlisted contacts who are not key-contacts yet (modern
  // core cannot add them to encrypted groups directly). Creation-only: the
  // reuse path in ensureGroup returns before any fetch, so a stored group
  // never re-surfaces its code. The message never includes the bridge token
  // (the code itself is redacted defensively against a coincidental match).
  const surfaceGroupInvite = (
    cfg: BridgeConfig,
    name: string,
    chatId: number,
    joinQr: unknown
  ): void => {
    if (typeof joinQr !== "string" || joinQr.trim() === "") return;
    const code = redact(joinQr.trim(), cfg.token);
    const message =
      `[deltachat-bridge] group invite for "${name}" (chat_id=${chatId}): ${code} ` +
      "— share this SecureJoin invite code/QR with allowlisted contacts who are not " +
      "key-contacts yet (or have them send the bot a 1:1 message first) so they can join the group.";
    process.stderr.write(`${message}\n`);
    try {
      const notifyFn = sessionContext?.ui?.notify;
      if (typeof notifyFn === "function") {
        notifyFn.call(sessionContext.ui, message, "warning");
      }
    } catch {
      // Best effort only; the stderr line above already surfaced the code.
    }
  };

  const ensureGroup = async (cfg: BridgeConfig): Promise<boolean> => {
    if (!isGroupMode(cfg)) return true;
    if (groupChatId !== undefined) return true;
    if (savedGroup && savedGroup.chat_id > 0) {
      groupChatId = savedGroup.chat_id;
      groupNameStored = savedGroup.name;
      return true;
    }
    const name = resolveGroupName(cfg);
    const headers = authHeaders(cfg);
    headers["content-type"] = "application/json";
    try {
      const response: any = await fetchJson(
        `${cfg.url}/sessions`,
        { method: "POST", headers, body: JSON.stringify({ name }) },
        "create session group"
      );
      const chatId = parsePositiveInt(response?.chat_id);
      if (stopped) {
        // Shutdown raced provisioning: the bridge already registered the
        // new group inbox-side, so unregister the returned chat_id before
        // returning (no state file is written for the orphaned group).
        if (response && response.ok === true && chatId !== undefined) {
          await unregisterExternal(cfg, chatId);
        }
        return false;
      }
      if (!response || response.ok !== true || chatId === undefined) {
        throw new Error("create session group response missing chat_id");
      }
      groupChatId = chatId;
      groupNameStored =
        typeof response.name === "string" && response.name.trim() !== ""
          ? response.name
          : name;
      lastProvisionError = null;
      surfaceGroupInvite(cfg, groupNameStored, chatId, response?.join_qr);
      persistGroupNow();
      return !stopped;
    } catch (error) {
      if (stopped) return false;
      const detail = failureDetail(error, cfg.token);
      if (detail !== lastProvisionError) {
        lastProvisionError = detail;
        logFailure("create session group failed", error, cfg.token);
      }
      return false;
    }
  };

  const fetchInbox = async (cfg: BridgeConfig, afterSeq: number): Promise<any> => {
    const target = cfg.address
      ? `address=${encodeURIComponent(cfg.address)}`
      : `chat_id=${encodeURIComponent(String(effectiveChatId(cfg)))}`;
    const url = `${cfg.url}/inbox?${target}&after=${afterSeq}`;
    const headers = authHeaders(cfg);
    return await fetchJson(url, { method: "GET", headers }, "inbox");
  };

  const registerExternal = async (cfg: BridgeConfig): Promise<void> => {
    if (stopped) return;
    const now = Date.now();
    if (lastRegisterAt !== null && now - lastRegisterAt < REGISTER_REFRESH_MS) return;

    const headers = authHeaders(cfg);
    headers["content-type"] = "application/json";
    const chatId = effectiveChatId(cfg);
    if (!cfg.address && chatId === undefined) return;
    const body: Record<string, unknown> = cfg.address
      ? { address: cfg.address }
      : { chat_id: chatId };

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

  const unregisterExternal = async (
    cfg: BridgeConfig,
    chatIdOverride?: number
  ): Promise<void> => {
    const headers = authHeaders(cfg);
    headers["content-type"] = "application/json";
    const chatId = chatIdOverride ?? effectiveChatId(cfg);
    if (!cfg.address && chatId === undefined) return;
    const body: Record<string, unknown> =
      cfg.address && chatIdOverride === undefined
        ? { address: cfg.address }
        : { chat_id: chatId };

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
    const chatId = effectiveChatId(cfg);
    if (!cfg.address && chatId === undefined) {
      throw new Error("no bridge target available");
    }
    const headers = authHeaders(cfg);
    headers["content-type"] = "application/json";
    const body: Record<string, unknown> = cfg.address
      ? { address: cfg.address, text }
      : { chat_id: chatId, text };
    await fetchJson(
      `${cfg.url}/send`,
      { method: "POST", headers, body: JSON.stringify(body) },
      "send"
    );
  };

  const pollOnce = async (): Promise<void> => {
    const cfg = config;
    if (!cfg || cfg.invalidExplicitTarget || polling || stopped) return;
    polling = true;

    try {
      if (!(await ensureGroup(cfg))) return;
      if (stopped) return;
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
    groupChatId = undefined;
    groupNameStored = undefined;
    savedGroup = undefined;
    lastProvisionError = null;

    if (config?.invalidExplicitTarget) {
      process.stderr.write(
        "[deltachat-bridge] invalid explicit bridge target configured; polling disabled (fix DELTACHAT_BRIDGE_CHAT_ID/address or remove it to use group provisioning)\n"
      );
      return;
    }

    if (config) {
      statePath = resolveStatePath();
      const loaded = loadStateForConfig(config);
      savedByTarget = loaded.targets;
      savedGroup = loaded.group;
      stateTargetKey = targetKey(config);
      lastEpoch = null;
      if (isGroupMode(config) && savedGroup && savedGroup.chat_id > 0) {
        groupChatId = savedGroup.chat_id;
        groupNameStored = savedGroup.name;
        if (!savedByTarget.has("group")) {
          savedByTarget.set("group", {
            epoch: savedGroup.epoch,
            after: savedGroup.after,
            chat_id: savedGroup.chat_id,
            name: savedGroup.name,
          });
        }
      }
      // Optimistically resume the persisted cursor: the first poll then
      // carries it directly when the epoch is unchanged. If the epoch
      // turns out to have changed, pollOnce discards that response and
      // refetches from 0 (see the `lastEpoch === null` branch there).
      after = savedByTarget.get(stateTargetKey)?.after ?? 0;
      lastRegisterAt = null;
    }

    if (!config) {
      process.stderr.write(
        "[deltachat-bridge] not configured: set DELTACHAT_BRIDGE_URL or create ~/.pi/agent/deltachat-bridge.json\n"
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
    // Flush the current cursor before stopping (best effort; saveSessionState
    // already logs path-only on failure and never throws).
    try {
      persistCursor();
    } catch {
      // persistCursor/saveSessionState are best-effort by design.
    }
    stopped = true;
    if (timer) {
      clearInterval(timer);
      timer = null;
    }
  };

  const captureSessionContext = (ctx: any, event?: any): void => {
    if (ctx && typeof ctx === "object") sessionContext = ctx;
    const sm = ctx?.sessionManager ?? event?.sessionManager;
    const ev = event && typeof event === "object" ? event : {};
    let sid: unknown;
    try {
      sid =
        typeof sm?.getSessionId === "function"
          ? sm.getSessionId()
          : (sm?.sessionId ?? ev.sessionId ?? ev.session_id);
    } catch {
      sid = undefined;
    }
    piSessionId =
      typeof sid === "string" && sid.trim() !== "" ? sid.trim() : DEFAULT_SESSION;

    let sname: unknown;
    try {
      sname =
        typeof sm?.getSessionName === "function" ? sm.getSessionName() : undefined;
    } catch {
      sname = undefined;
    }
    if (typeof sname !== "string" || sname.trim() === "") {
      try {
        const header =
          typeof sm?.getHeader === "function" ? sm.getHeader() : undefined;
        sname = header?.name;
      } catch {
        sname = undefined;
      }
    }
    if (typeof sname !== "string" || sname.trim() === "") {
      sname =
        sm?.sessionName ?? sm?.name ?? ev.sessionName ?? ev.session_name ?? ev.name;
    }
    piSessionName =
      typeof sname === "string" && sname.trim() !== "" ? sname : undefined;

    let cwd: unknown = ctx?.cwd ?? ev.cwd;
    if (typeof cwd !== "string" || cwd.trim() === "") {
      try {
        cwd =
          typeof sm?.getCwd === "function" ? sm.getCwd() : sm?.cwd;
      } catch {
        cwd = undefined;
      }
    }
    piCwd = typeof cwd === "string" && cwd.trim() !== "" ? cwd : undefined;
  };

  pi.on("session_start", async (event: any, ctx: any) => {
    captureSessionContext(ctx, event);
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
    if (!cfg || cfg.invalidExplicitTarget) return;
    if (!shouldNotify(cfg, external, startedAt)) return;

    try {
      await postReply(cfg, text);
    } catch (error) {
      logFailure("send failed", error, cfg.token);
    }
  });
}
