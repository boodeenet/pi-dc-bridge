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
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

type NotifyLevel = "high" | "low" | "none";

type PendingUnregisterTarget = {
  cfg: BridgeConfig;
  chatId?: number;
};

type BridgeConfig = {
  url: string;
  token?: string;
  // Global bridge connection toggle (default true). When false the extension
  // performs no polling, registration, provisioning, or send.
  enabled: boolean;
  chatId?: number;
  address?: string;
  // True when an explicit address/chat-id target was configured but is
  // invalid (e.g. DELTACHAT_BRIDGE_CHAT_ID=abc/0 or an invalid file
  // chat_id/address). Polling is disabled in that case instead of silently
  // falling back to group provisioning.
  invalidExplicitTarget?: boolean;
  invalidUrl?: boolean;
  // Optional configured group-name override (env/file). When no explicit
  // target is configured the extension provisions/reuses a group via
  // POST /sessions using this name if set.
  groupName?: string;
  // Lazy group provisioning in group mode (default on): when true and no
  // stored group exists, polling idles and the first notification passing
  // shouldNotify provisions the group before sending. Explicit falsy
  // opts back into eager provisioning at session start.
  lazyGroup: boolean;
  pollMs: number;
  notify: NotifyLevel;
  longRunMs: number;
};

const DEFAULT_SESSION = "default";

type DiagnosticLevel = "info" | "warning" | "error";
type DiagnosticSink = (message: string, level: DiagnosticLevel) => void;

// Routes extension diagnostics into pi's UI when a TUI session context is
// available, so raw stderr writes never corrupt the terminal rendering. Falls
// back to stderr only when no UI is available (e.g. non-TUI sessions).
let activeDiagnosticSink: DiagnosticSink | null = null;

function reportDiagnostic(
  message: string,
  level: DiagnosticLevel = "warning"
): void {
  const sink = activeDiagnosticSink;
  if (sink) {
    try {
      sink(message, level);
      return;
    } catch {
      // Last-resort fallback: never let a UI notification error crash the
      // extension or lose the diagnostic entirely.
      try {
        process.stderr.write(`${message}\n`);
      } catch {
        // ignore
      }
      return;
    }
  }
  try {
    process.stderr.write(`${message}\n`);
  } catch {
    // ignore
  }
}

const GROUP_NAME_ENV_NAMES = [
  "DELTACHAT_BRIDGE_GROUP_NAME",
  "PI_DC_BRIDGE_GROUP_NAME",
];
const GROUP_NAME_FILE_KEYS = ["group_name", "groupName"];
const LAZY_GROUP_ENV_NAMES = ["DELTACHAT_BRIDGE_LAZY_GROUP", "PI_DC_BRIDGE_LAZY_GROUP"];
const LAZY_GROUP_FILE_KEYS = ["lazy_group", "lazyGroup"];
const ENABLED_ENV_NAMES = ["DELTACHAT_BRIDGE_ENABLED", "PI_DC_BRIDGE_ENABLED"];
const ENABLED_FILE_KEYS = ["enabled", "bridge_enabled", "bridgeEnabled"];
const BOOLEAN_TRUTHY = new Set(["1", "true", "yes", "on"]);
const BOOLEAN_FALSY = new Set(["0", "false", "no", "off"]);

// Original (pre-v3) sanitization, kept only to resolve legacy per-session
// sibling file names (`deltachat-bridge-state.<component>.json`), which
// were created with these component keys.
function legacySanitizeSessionIdComponent(value: unknown): string {
  if (typeof value !== "string") return "default";
  const sanitized = value
    .trim()
    .replace(/[^A-Za-z0-9._-]/g, "_")
    .replace(/^\.+/, "")
    .slice(0, 64);
  return sanitized !== "" ? sanitized : "default";
}

// Current v3 session key: the raw (trimmed) id unchanged when it is
// already safe and within bounds (so UUIDs and other safe ids are
// untouched); otherwise the sanitized form plus a deterministic
// `-${hash}` suffix so distinct raw ids that sanitize to the same
// component (e.g. `a/b` vs `a_b`) never collide. Empty -> `default`.
function sessionStateKey(value: unknown): string {
  if (typeof value !== "string") return "default";
  const trimmed = value.trim();
  const sanitized = trimmed
    .replace(/[^A-Za-z0-9._-]/g, "_")
    .replace(/^\.+/, "")
    .slice(0, 64);
  if (sanitized === "") return "default";
  if (trimmed === sanitized) return sanitized;
  const hash = crypto
    .createHash("sha256")
    .update(value)
    .digest("hex")
    .slice(0, 12);
  return `${sanitized.slice(0, 51)}-${hash}`;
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

type LoadedState = {
  targets: Map<string, SavedCursor>;
  group?: SavedGroup;
  updated_at?: number;
  url?: string;
  // Internal: set when any entry had an unsupported/invalid shape.
  hadInvalidEntries?: boolean;
};

type SessionEntry = {
  targets: Map<string, SavedCursor>;
  group?: SavedGroup;
  updated_at?: number;
  url?: string;
};

const STATE_SESSION_TTL_MS = 7 * 24 * 60 * 60 * 1000;

// Sessions are held in a Map (never a plain object) so keys such as
// `__proto__` are ordinary entries and cannot pollute prototypes.
type StateStore = { version: 3; sessions: Map<string, SessionEntry> };

let stateTmpCounter = 0;
let stateLockCounter = 0;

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
  if (typeof value === "number" && Number.isSafeInteger(value) && value >= 0) return value;
  if (typeof value === "string") {
    const trimmed = value.trim();
    if (/^[0-9]+$/.test(trimmed)) {
      const n = Number(trimmed);
      if (Number.isSafeInteger(n) && n >= 0) return n;
    }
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

  // Optional per-session last-saved timestamp (schema v3). Missing or
  // invalid values are treated as absent (never an invalid entry and
  // never a blocked file); no token field is ever read.
  const updatedAt = parseNonNegativeInt(file.updated_at);
  if (updatedAt !== undefined) result.updated_at = updatedAt;
  const entryUrl =
    typeof file.url === "string" && file.url.trim() !== ""
      ? file.url.trim()
      : undefined;
  if (entryUrl !== undefined) result.url = entryUrl;

  // Top-level group (v2), falling back to a `group` target entry.
  const group = parseSavedGroup(file.group);
  if (group) result.group = group;

  const targets = file.targets;
  if (!targets || typeof targets !== "object" || Array.isArray(targets)) {
    // A present-but-non-object `targets` is an unsupported shape; a
    // missing one is simply an empty (but well-formed) entry.
    if (targets !== undefined) result.hadInvalidEntries = true;
    return result;
  }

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
  if (sawInvalid) {
    result.hadInvalidEntries = true;
    if (statePath) {
      reportDiagnostic(
        `[deltachat-bridge] ignoring invalid entries in state file: ${statePath}`,
        "warning"
      );
    }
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
    targets: new Map(loaded.targets.entries()),
    ...(loaded.group ? { group: { ...loaded.group } } : {}),
    ...(loaded.updated_at !== undefined ? { updated_at: loaded.updated_at } : {}),
    ...(loaded.url !== undefined ? { url: loaded.url } : {}),
  };
}

function entryToLoadedState(entry: SessionEntry | undefined): LoadedState {
  if (!entry) return { targets: new Map<string, SavedCursor>() };
  return {
    targets: new Map(entry.targets.entries()),
    ...(entry.group ? { group: { ...entry.group } } : {}),
    ...(entry.updated_at !== undefined ? { updated_at: entry.updated_at } : {}),
    ...(entry.url !== undefined ? { url: entry.url } : {}),
  };
}

function isPlainRecord(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

type StateFileRead =
  | { status: "missing" }
  | { status: "malformed" }
  | { status: "ok"; file: Record<string, unknown> };

function readStateJsonFileDetailed(statePath: string): StateFileRead {
  let rawText: string;
  try {
    if (!fs.existsSync(statePath)) return { status: "missing" };
    rawText = fs.readFileSync(statePath, "utf8");
  } catch {
    // Unreadable is treated like malformed: never log file content.
    return { status: "malformed" };
  }
  try {
    const parsed = JSON.parse(rawText) as unknown;
    if (isPlainRecord(parsed)) return { status: "ok", file: parsed };
    return { status: "malformed" };
  } catch {
    return { status: "malformed" };
  }
}

function emptyStateStore(): StateStore {
  return { version: 3, sessions: new Map<string, SessionEntry>() };
}

// Classification of the main state file:
// - `missing` / `v3` / `legacy` (v1/v2/unversioned, well-formed): writable
//   and convertible.
// - `blocked` (invalid JSON, not an object, version > 3 or otherwise
//   unsupported, unsupported shape, or invalid entries): read-only.
//   Callers must never overwrite a blocked file; load returns empty.
type MainStateInspect =
  | { kind: "missing"; store: StateStore }
  | { kind: "blocked"; store: StateStore }
  | { kind: "v3"; store: StateStore }
  | { kind: "legacy"; store: StateStore; legacy: LoadedState };

function inspectMainState(statePath: string): MainStateInspect {
  const read = readStateJsonFileDetailed(statePath);
  if (read.status === "missing") return { kind: "missing", store: emptyStateStore() };
  if (read.status === "malformed") return { kind: "blocked", store: emptyStateStore() };
  const file = read.file;
  if (file.version === 3) {
    if (!isPlainRecord(file.sessions)) {
      return { kind: "blocked", store: emptyStateStore() };
    }
    const store = emptyStateStore();
    for (const [key, rawEntry] of Object.entries(file.sessions)) {
      const parsed = parseSessionEntry(rawEntry, statePath);
      if (!parsed || parsed.hadInvalidEntries) {
        return { kind: "blocked", store: emptyStateStore() };
      }
      store.sessions.set(key, loadedStateToEntry(parsed));
    }
    return { kind: "v3", store };
  }
  if (file.version === undefined || file.version === 1 || file.version === 2) {
    const legacy = parseLegacyState(file, statePath);
    if (!legacy || legacy.hadInvalidEntries) {
      return { kind: "blocked", store: emptyStateStore() };
    }
    return { kind: "legacy", store: emptyStateStore(), legacy };
  }
  return { kind: "blocked", store: emptyStateStore() };
}

// A sibling is "successfully parsed/handled" only when it is a
// well-formed legacy v1/v2 (or unversioned) file with no invalid
// entries. Malformed/unsupported siblings return undefined and are
// left untouched.
function parseSiblingState(file: Record<string, unknown>): LoadedState | undefined {
  if (file.version !== undefined && file.version !== 1 && file.version !== 2)
    return undefined;
  const parsed = parseLegacyState(file);
  if (!parsed || parsed.hadInvalidEntries) return undefined;
  return parsed;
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

// Atomic directory lock: `${statePath}.lock` is a directory created with
// mkdir (atomic), containing an `owner` file (`nonce pid timestamp`).
// A lock whose owner is missing/unreadable is treated as alive for a
// short grace period (the owner may be mid-creation); a live pid is
// never stolen merely because the lock is old.
const STATE_LOCK_TIMEOUT_MS = 5000;
const STATE_LOCK_OWNER_GRACE_MS = 2000;

type StateLock = { lockPath: string; nonce: string };

type LockOwner = { nonce: string; pid: number; timestamp: number };

function readLockOwner(lockPath: string): LockOwner | undefined {
  try {
    const raw = fs.readFileSync(path.join(lockPath, "owner"), "utf8").trim();
    const parts = raw.split(/\s+/);
    if (parts.length < 2 || parts[0] === "") return undefined;
    const pid = Number(parts[1]);
    if (!Number.isInteger(pid) || pid <= 0) return undefined;
    const timestamp = parts.length >= 3 ? Number(parts[2]) : NaN;
    return { nonce: parts[0], pid, timestamp };
  } catch {
    return undefined;
  }
}

function lockIsStale(lockPath: string): boolean {
  let lockStat: fs.Stats;
  try {
    lockStat = fs.statSync(lockPath);
  } catch {
    // Lock vanished between mkdir failing and stat: let the caller retry.
    return true;
  }
  const owner = readLockOwner(lockPath);
  if (owner) {
    try {
      process.kill(owner.pid, 0);
      return false; // pid alive (any age): never steal on age alone
    } catch (error) {
      const code = (error as { code?: unknown }).code;
      // ESRCH: no such process -> stale. EPERM: process exists but is
      // owned by someone else -> alive. Anything else: treat as alive.
      return code === "ESRCH";
    }
  }
  // Missing/unreadable owner: alive for the grace period (owner file
  // may not have been written yet), stale only after it. Age is taken
  // from the lock dir (or owner file when present but unparsable).
  let referenceMs = lockStat.mtimeMs;
  try {
    referenceMs = fs.statSync(path.join(lockPath, "owner")).mtimeMs;
  } catch {
    // No owner file yet: lock dir mtime is the reference.
  }
  return Date.now() - referenceMs > STATE_LOCK_OWNER_GRACE_MS;
}

function acquireStateLock(statePath: string): StateLock | null {
  const lockPath = `${statePath}.lock`;
  try {
    fs.mkdirSync(path.dirname(statePath), { recursive: true });
  } catch {
    return null;
  }
  const nonce = crypto.randomBytes(16).toString("hex");
  const ownerContent = `${nonce} ${process.pid} ${Date.now()}\n`;
  const deadline = Date.now() + STATE_LOCK_TIMEOUT_MS;
  for (;;) {
    if (Date.now() >= deadline) return null;
    let mkdirFailed = false;
    let mkdirErrorCode: unknown;
    try {
      fs.mkdirSync(lockPath, { mode: 0o700 });
    } catch (error) {
      mkdirFailed = true;
      mkdirErrorCode = (error as { code?: unknown }).code;
    }
    if (!mkdirFailed) {
      // We created the lock directory atomically; claim it with the
      // owner file. If that fails, back out our own directory and
      // let the caller treat this as a failed (timed-out) acquire.
      const ownerPath = path.join(lockPath, "owner");
      let fd: number | null = null;
      try {
        fd = fs.openSync(ownerPath, "wx", 0o600);
        fs.writeSync(fd, ownerContent);
        try {
          fs.fsyncSync(fd);
        } catch {
          // Best effort durability for the owner file.
        }
        fs.closeSync(fd);
        fd = null;
        return { lockPath, nonce };
      } catch {
        if (fd !== null) {
          try {
            fs.closeSync(fd);
          } catch {
            // ignore
          }
        }
        try {
          fs.unlinkSync(ownerPath);
        } catch {
          // ignore
        }
        try {
          fs.rmdirSync(lockPath);
        } catch {
          // ignore (a foreign lock may appear here)
        }
        return null;
      }
    }
    if (mkdirErrorCode !== "EEXIST") {
      const remaining = deadline - Date.now();
      if (remaining <= 0) return null;
      sleepSync(Math.min(25, remaining));
      continue;
    }
    // Lock directory exists: recover it only if provably stale, using
    // an atomic rename so exactly one waiter wins the stale lock.
    if (lockIsStale(lockPath)) {
      const stalePath = `${lockPath}.stale-${process.pid}-${++stateLockCounter}-${crypto.randomBytes(6).toString("hex")}`;
      try {
        fs.renameSync(lockPath, stalePath);
      } catch {
        const remaining = deadline - Date.now();
        if (remaining <= 0) return null;
        sleepSync(Math.min(25, remaining));
        continue;
      }
      try {
        fs.rmSync(stalePath, { recursive: true, force: true });
      } catch {
        // Best effort: another waiter may clean up; retry the mkdir.
      }
      continue;
    }
    const remaining = deadline - Date.now();
    if (remaining <= 0) return null;
    sleepSync(Math.min(25, remaining));
  }
}

async function acquireStateLockAsync(
  statePath: string,
  shouldAbort?: () => boolean
): Promise<StateLock | null> {
  const lockPath = `${statePath}.lock`;
  try {
    await fs.promises.mkdir(path.dirname(statePath), { recursive: true });
  } catch {
    return null;
  }
  const nonce = crypto.randomBytes(16).toString("hex");
  const ownerContent = `${nonce} ${process.pid} ${Date.now()}\n`;
  const deadline = Date.now() + STATE_LOCK_TIMEOUT_MS;
  const wait = (ms: number): Promise<void> =>
    new Promise((resolve) => {
      const timer = setTimeout(resolve, ms);
      if (typeof (timer as any).unref === "function") (timer as any).unref();
    });
  for (;;) {
    if (shouldAbort?.()) return null;
    if (Date.now() >= deadline) return null;
    let mkdirFailed = false;
    let mkdirErrorCode: unknown;
    try {
      await fs.promises.mkdir(lockPath, { mode: 0o700 });
    } catch (error) {
      mkdirFailed = true;
      mkdirErrorCode = (error as { code?: unknown }).code;
    }
    if (!mkdirFailed) {
      const ownerPath = path.join(lockPath, "owner");
      let handle: fs.promises.FileHandle | null = null;
      try {
        handle = await fs.promises.open(ownerPath, "wx", 0o600);
        await handle.writeFile(ownerContent);
        try {
          await handle.sync();
        } catch {
          // Best effort durability for the owner file.
        }
        await handle.close();
        handle = null;
        return { lockPath, nonce };
      } catch {
        if (handle !== null) {
          try {
            await handle.close();
          } catch {
            // ignore
          }
        }
        try {
          await fs.promises.unlink(ownerPath);
        } catch {
          // ignore
        }
        try {
          await fs.promises.rmdir(lockPath);
        } catch {
          // ignore (a foreign lock may appear here)
        }
        return null;
      }
    }
    if (mkdirErrorCode !== "EEXIST") {
      return null;
    }
    if (lockIsStale(lockPath)) {
      const stalePath = `${lockPath}.stale-${process.pid}-${++stateLockCounter}-${crypto.randomBytes(6).toString("hex")}`;
      try {
        await fs.promises.rename(lockPath, stalePath);
      } catch {
        const remaining = deadline - Date.now();
        if (remaining <= 0) return null;
        await wait(Math.min(25, remaining));
        continue;
      }
      try {
        await fs.promises.rm(stalePath, { recursive: true, force: true });
      } catch {
        // Best effort: another waiter may clean up; retry the mkdir.
      }
      continue;
    }
    const remaining = deadline - Date.now();
    if (remaining <= 0) return null;
    await wait(Math.min(25, remaining));
  }
}

function releaseStateLock(lock: StateLock | null): void {
  if (!lock) return;
  // Release only our own lock: if the owner file is missing/unreadable
  // or carries a foreign nonce, leave the lock directory untouched.
  const owner = readLockOwner(lock.lockPath);
  if (!owner || owner.nonce !== lock.nonce) return;
  try {
    fs.unlinkSync(path.join(lock.lockPath, "owner"));
  } catch {
    // ignore cleanup errors
  }
  try {
    fs.rmdirSync(lock.lockPath);
  } catch {
    // ignore cleanup errors
  }
}

// Serialize with null-prototype objects so session keys such as
// `__proto__` round-trip as ordinary JSON properties.
function serializeStateStore(store: StateStore): string {
  const sessions: Record<string, unknown> = Object.create(null);
  for (const [sessionKey, entry] of store.sessions.entries()) {
    const targets: Record<string, unknown> = Object.create(null);
    for (const [targetKey2, cursor] of entry.targets.entries()) {
      targets[targetKey2] = cursor;
    }
    const record: Record<string, unknown> = Object.create(null);
    record["targets"] = targets;
    if (entry.group) record["group"] = entry.group;
    if (typeof entry.updated_at === "number") record["updated_at"] = entry.updated_at;
    if (typeof entry.url === "string" && entry.url !== "") record["url"] = entry.url;
    sessions[sessionKey] = record;
  }
  return JSON.stringify({ version: 3, sessions });
}

// Remove leftover `${base}.tmp-*` files. Called only while holding the
// state lock, so no live writer's temp file can be removed. Unlinking
// a symlink removes the link itself, never its target.
function cleanupStaleTemps(statePath: string): void {
  const dir = path.dirname(statePath);
  const prefix = `${path.basename(statePath)}.tmp-`;
  let names: string[] = [];
  try {
    names = fs.readdirSync(dir);
  } catch {
    return;
  }
  for (const name of names) {
    if (!name.startsWith(prefix)) continue;
    try {
      fs.unlinkSync(path.join(dir, name));
    } catch {
      // ignore (e.g. a directory with a temp-like name)
    }
  }
}

function writeStateV3(statePath: string, store: StateStore): boolean {
  let tmpPath: string | null = null;
  let fd: number | null = null;
  try {
    const dir = path.dirname(statePath);
    fs.mkdirSync(dir, { recursive: true });
    cleanupStaleTemps(statePath);
    const unique = `${process.pid}-${++stateTmpCounter}-${crypto.randomBytes(8).toString("hex")}`;
    tmpPath = `${statePath}.tmp-${unique}`;
    // `wx` + random suffix: never follow a pre-planted symlink at the
    // temp path, and the file is created 0600 from the start.
    fd = fs.openSync(tmpPath, "wx", 0o600);
    fs.writeSync(fd, serializeStateStore(store));
    fs.fchmodSync(fd, 0o600);
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    fd = null;
    fs.renameSync(tmpPath, statePath);
    tmpPath = null;
    try {
      fs.chmodSync(statePath, 0o600);
    } catch {
      // Best effort; the renamed temp file is already 0600.
    }
    return true;
  } catch {
    // Log the path only: exception text could contain file content.
    reportDiagnostic(
      `[deltachat-bridge] failed to save state file: ${statePath}`,
      "error"
    );
    if (fd !== null) {
      try {
        fs.closeSync(fd);
      } catch {
        // ignore
      }
    }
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

function logStateFailure(statePath: string): void {
  reportDiagnostic(
    `[deltachat-bridge] failed to save state file: ${statePath}`,
    "error"
  );
}

function loadSessionState(statePath: string, sessionId: string): LoadedState {
  const empty: LoadedState = { targets: new Map<string, SavedCursor>() };
  const sessionKey = sessionStateKey(sessionId);
  const lock = acquireStateLock(statePath);
  if (!lock) {
    // Lock timeout: never write unlocked. Fall back to a read-only
    // snapshot of the main file (no migration, write, or deletion).
    logStateFailure(statePath);
    try {
      const insp = inspectMainState(statePath);
      if (insp.kind === "v3") return entryToLoadedState(insp.store.sessions.get(sessionKey));
      if (insp.kind === "legacy") {
        return {
          targets: new Map(insp.legacy.targets.entries()),
          ...(insp.legacy.group ? { group: { ...insp.legacy.group } } : {}),
        };
      }
      return empty;
    } catch {
      return empty;
    }
  }
  try {
    const insp = inspectMainState(statePath);
    if (insp.kind === "blocked") {
      reportDiagnostic(
        `[deltachat-bridge] ignoring malformed or unsupported state file: ${statePath}`,
        "warning"
      );
      return empty;
    }
    cleanupStaleTemps(statePath);
    const store = insp.store;
    let needWrite = false;
    const handledSiblingPaths: string[] = [];

    // Sibling migration is gated on the default path equality alone,
    // even when that path was set explicitly via the environment. An
    // explicit custom path only converts its own legacy main file.
    const isDefaultPath = statePath === defaultStatePath();
    if (!isDefaultPath) {
      if (insp.kind === "legacy" && loadedStateHasData(insp.legacy)) {
        store.sessions.set(sessionKey, loadedStateToEntry(insp.legacy));
        needWrite = true;
      }
    } else {
      // Collect legacy per-session siblings deterministically,
      // independent of directory listing order.
      const dir = path.dirname(statePath);
      const siblingByComponent = new Map<string, string>();
      let names: string[] = [];
      try {
        names = fs.readdirSync(dir);
      } catch {
        names = [];
      }
      for (const name of names) {
        if (name === path.basename(statePath)) continue;
        const match = /^deltachat-bridge-state\.(.+)\.json$/.exec(name);
        if (!match) continue;
        siblingByComponent.set(match[1], path.join(dir, name));
      }

      const handleSibling = (component: string, importKey: string): void => {
        const siblingPath = siblingByComponent.get(component);
        if (siblingPath === undefined) return;
        const read = readStateJsonFileDetailed(siblingPath);
        if (read.status !== "ok") return;
        const parsed = parseSiblingState(read.file);
        // Malformed/unsupported siblings are left untouched.
        if (!parsed) return;
        // Successfully parsed siblings are handled even when skipped
        // as duplicates; they are unlinked after a successful v3 write.
        handledSiblingPaths.push(siblingPath);
        if (loadedStateHasData(parsed) && !store.sessions.has(importKey)) {
          store.sessions.set(importKey, loadedStateToEntry(parsed));
          needWrite = true;
        }
      };

      // Migration precedence for the current session:
      // (1) existing v3 entry (already in `store`),
      // (2) current-session sibling (new key, then old component key),
      // (3) legacy shared base file,
      // (4) `.default.json` fallback only if still absent.
      const currentOldKey = legacySanitizeSessionIdComponent(sessionId);
      handleSibling(sessionKey, sessionKey);
      if (currentOldKey !== sessionKey) handleSibling(currentOldKey, sessionKey);

      if (insp.kind === "legacy" && loadedStateHasData(insp.legacy)) {
        // Converting (or discarding, when a higher-precedence entry
        // already won) the legacy base requires a v3 write.
        needWrite = true;
        if (!store.sessions.has(sessionKey)) {
          store.sessions.set(sessionKey, loadedStateToEntry(insp.legacy));
        }
      }

      // Other sibling components import only if their key is absent.
      const otherComponents = [...siblingByComponent.keys()]
        .filter(
          (component) =>
            component !== sessionKey &&
            component !== currentOldKey &&
            component !== DEFAULT_SESSION
        )
        .sort();
      for (const component of otherComponents) handleSibling(component, component);

      // `.default.json` last, and only as the current-session fallback.
      if (sessionKey !== DEFAULT_SESSION && currentOldKey !== DEFAULT_SESSION) {
        handleSibling(DEFAULT_SESSION, sessionKey);
      }

      if (handledSiblingPaths.length > 0) needWrite = true;
    }

    // Prune stale non-current session entries (post-migration, under
    // the lock): missing/invalid `updated_at` or older than 7 days.
    // The current session is exempt and stamped with now; an absent
    // current entry is never created at load.
    {
      const now = Date.now();
      for (const key of [...store.sessions.keys()]) {
        if (key === sessionKey) continue;
        const entry = store.sessions.get(key);
        const updatedAt = entry?.updated_at;
        if (
          typeof updatedAt !== "number" ||
          !Number.isFinite(updatedAt) ||
          !Number.isInteger(updatedAt) ||
          updatedAt < 0
        ) {
          store.sessions.delete(key);
          needWrite = true;
        } else if (updatedAt > now) {
          // Clock skew: clamp future timestamps to now so they can
          // still expire instead of living forever.
          entry!.updated_at = now;
          needWrite = true;
        } else if (now - updatedAt > STATE_SESSION_TTL_MS) {
          store.sessions.delete(key);
          needWrite = true;
        }
      }
      const currentEntry = store.sessions.get(sessionKey);
      if (currentEntry && currentEntry.updated_at !== now) {
        currentEntry.updated_at = now;
        needWrite = true;
      }
    }

    if (needWrite) {
      if (writeStateV3(statePath, store)) {
        for (const siblingPath of handledSiblingPaths) {
          try {
            fs.unlinkSync(siblingPath);
          } catch {
            // Best effort: never crash on cleanup.
          }
        }
      }
    }
    return entryToLoadedState(store.sessions.get(sessionKey));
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
  group?: SavedGroup,
  url?: string
): void {
  const lock = acquireStateLock(statePath);
  if (!lock) {
    // Lock timeout: do not write unlocked.
    logStateFailure(statePath);
    return;
  }
  try {
    const sessionKey = sessionStateKey(sessionId);
    const insp = inspectMainState(statePath);
    if (insp.kind === "blocked") {
      // Malformed/unsupported main file: leave it untouched.
      logStateFailure(statePath);
      return;
    }
    const store = insp.store;
    if (insp.kind === "legacy" && loadedStateHasData(insp.legacy)) {
      store.sessions.set(sessionKey, loadedStateToEntry(insp.legacy));
    }
    store.sessions.set(sessionKey, {
      targets: new Map(targetsMap.entries()),
      ...(group ? { group: { ...group } } : {}),
      ...(url !== undefined && url !== "" ? { url } : {}),
      updated_at: Date.now(),
    });
    writeStateV3(statePath, store);
  } catch {
    logStateFailure(statePath);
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

function resolveConfigPath(): string {
  return (
    firstEnv(["DELTACHAT_BRIDGE_CONFIG", "PI_DC_BRIDGE_CONFIG"]) ||
    path.join(os.homedir(), CONFIG_FILENAME)
  );
}

function warnIfLooseFileMode(filePath: string, quiet: boolean): void {
  try {
    const stat = fs.statSync(filePath);
    if ((stat.mode & 0o077) !== 0 && !quiet) {
      reportDiagnostic(
        `[deltachat-bridge] config file is accessible by other users (chmod 600 it): ${filePath}`,
        "warning"
      );
    }
  } catch {
    // Stat failures are reported by the read below.
  }
}

function readLocalFile(
  filePath: string,
  quiet = false
): Record<string, unknown> {
  try {
    if (!fs.existsSync(filePath)) return {};
    warnIfLooseFileMode(filePath, quiet);
    const raw = fs.readFileSync(filePath, "utf8");
    const parsed = JSON.parse(raw);
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
      return parsed as Record<string, unknown>;
    }
    if (!quiet) {
      reportDiagnostic(
        `[deltachat-bridge] invalid config file (expected an object): ${filePath}`,
        "warning"
      );
    }
    return {};
  } catch {
    // Do not include the exception message: a malformed file could echo the token.
    if (!quiet) {
      reportDiagnostic(
        `[deltachat-bridge] failed to read config file: ${filePath}`,
        "warning"
      );
    }
    return {};
  }
}

function readConfigFileForEdit(
  filePath: string
):
  | { ok: true; file: Record<string, unknown> }
  | { ok: false; reason: "unreadable" | "malformed" } {
  let rawText: string;
  try {
    rawText = fs.readFileSync(filePath, "utf8");
  } catch (error) {
    if ((error as { code?: unknown }).code === "ENOENT") {
      return { ok: true, file: {} };
    }
    return { ok: false, reason: "unreadable" };
  }
  try {
    const parsed = JSON.parse(rawText) as unknown;
    if (isPlainRecord(parsed)) return { ok: true, file: { ...parsed } };
    return { ok: false, reason: "malformed" };
  } catch {
    return { ok: false, reason: "malformed" };
  }
}

function ensurePrivateConfigDir(configDir: string): void {
  const targetDir = path.resolve(configDir);
  let firstCreated: string | undefined;
  try {
    firstCreated = fs.mkdirSync(targetDir, { recursive: true });
  } catch {
    return;
  }
  if (!firstCreated) return;
  const stopAt = path.resolve(firstCreated);
  // Tighten only directories this call created (recursive mkdir may create
  // multiple levels with umask-default modes). An existing directory is
  // never chmodded, and the walk stays inside the created subtree.
  let current = targetDir;
  for (;;) {
    try {
      fs.chmodSync(current, 0o700);
    } catch {
      break;
    }
    if (current === stopAt) break;
    const parent = path.dirname(current);
    if (
      parent === current ||
      (current !== stopAt && !current.startsWith(`${stopAt}${path.sep}`))
    ) {
      break;
    }
    current = parent;
  }
}

function writeConfigJson(
  filePath: string,
  data: Record<string, unknown>
): boolean {
  let tmpPath: string | null = null;
  let fd: number | null = null;
  try {
    ensurePrivateConfigDir(path.dirname(filePath));
    cleanupStaleTemps(filePath);
    const unique = `${process.pid}-${Date.now()}-${crypto.randomBytes(6).toString("hex")}`;
    tmpPath = `${filePath}.tmp-${unique}`;
    fd = fs.openSync(tmpPath, "wx", 0o600);
    fs.writeSync(fd, `${JSON.stringify(data, null, 2)}\n`);
    fs.fchmodSync(fd, 0o600);
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    fd = null;
    fs.renameSync(tmpPath, filePath);
    tmpPath = null;
    try {
      fs.chmodSync(filePath, 0o600);
    } catch {
      // Best effort; the renamed temp file is already 0600.
    }
    return true;
  } catch {
    // Log the path only: never include config content/token.
    reportDiagnostic(
      `[deltachat-bridge] failed to save config file: ${filePath}`,
      "error"
    );
    if (fd !== null) {
      try {
        fs.closeSync(fd);
      } catch {
        // ignore
      }
    }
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

const CONFIG_ENV_NAMES = [
  "DELTACHAT_BRIDGE_URL",
  "PI_DC_BRIDGE_URL",
  "DELTACHAT_BRIDGE_TOKEN",
  "PI_DC_BRIDGE_TOKEN",
  "DELTACHAT_BRIDGE_CHAT_ADDRESS",
  "PI_DC_BRIDGE_CHAT_ADDRESS",
  "DELTACHAT_BRIDGE_CHAT_ID",
  "PI_DC_BRIDGE_CHAT_ID",
  "DELTACHAT_BRIDGE_POLL_MS",
  "PI_DC_BRIDGE_POLL_MS",
  "DELTACHAT_BRIDGE_NOTIFY",
  "PI_DC_BRIDGE_NOTIFY",
  "DELTACHAT_BRIDGE_LONG_RUN_MS",
  "PI_DC_BRIDGE_LONG_RUN_MS",
  "DELTACHAT_BRIDGE_GROUP_NAME",
  "PI_DC_BRIDGE_GROUP_NAME",
  "DELTACHAT_BRIDGE_LAZY_GROUP",
  "PI_DC_BRIDGE_LAZY_GROUP",
  "DELTACHAT_BRIDGE_ENABLED",
  "PI_DC_BRIDGE_ENABLED",
];

function envOverrideNames(): string[] {
  return CONFIG_ENV_NAMES.filter(
    (name) => typeof process.env[name] === "string" && process.env[name]!.trim() !== ""
  );
}

function deleteKeys(record: Record<string, unknown>, keys: string[]): void {
  for (const key of keys) delete record[key];
}

function parsePositiveInt(value: unknown): number | undefined {
  if (typeof value === "number" && Number.isSafeInteger(value) && value > 0) return value;
  if (typeof value === "string") {
    const trimmed = value.trim();
    if (/^[0-9]+$/.test(trimmed)) {
      const n = Number(trimmed);
      if (Number.isSafeInteger(n) && n > 0) return n;
    }
  }
  return undefined;
}

const MAX_TIMER_MS = 2_147_483_647;

function parseTimerMs(value: unknown): number | undefined {
  const n = parsePositiveInt(value);
  return n !== undefined && n <= MAX_TIMER_MS ? n : undefined;
}

function resolvePollMs(fileValue: unknown): number {
  const envRaw = firstEnv(["DELTACHAT_BRIDGE_POLL_MS", "PI_DC_BRIDGE_POLL_MS"]);
  if (envRaw !== undefined) {
    const parsed = parseTimerMs(envRaw);
    if (parsed !== undefined) return parsed;
    reportDiagnostic(
      `[deltachat-bridge] invalid poll interval; using ${DEFAULT_POLL_MS}`,
      "warning"
    );
    return DEFAULT_POLL_MS;
  }
  if (isPresentExplicitValue(fileValue)) {
    const parsed = parseTimerMs(fileValue);
    if (parsed !== undefined) return parsed;
    reportDiagnostic(
      `[deltachat-bridge] invalid poll interval; using ${DEFAULT_POLL_MS}`,
      "warning"
    );
  }
  return DEFAULT_POLL_MS;
}

function normalizedSessionMode(mode: unknown): string | undefined {
  return typeof mode === "string" && mode.trim() !== ""
    ? mode.trim().toLowerCase()
    : undefined;
}

function isInertSessionMode(mode: string | undefined): boolean {
  return mode !== undefined && mode !== "tui";
}

function parseBooleanSetting(value: unknown): boolean | undefined {
  if (typeof value === "boolean") return value;
  if (typeof value !== "string") return undefined;
  const normalized = value.trim().toLowerCase();
  if (normalized === "") return undefined;
  if (BOOLEAN_TRUTHY.has(normalized)) return true;
  if (BOOLEAN_FALSY.has(normalized)) return false;
  return undefined;
}

function parseNotifyLevel(value: unknown): NotifyLevel | undefined {
  if (typeof value !== "string") return undefined;
  const level = value.trim().toLowerCase();
  if (level === "high" || level === "low" || level === "none") return level;
  return undefined;
}

function checkBridgeUrl(
  rawUrl: unknown
):
  | { ok: true; url: string; hadCredentials: boolean }
  | { ok: false } {
  const trimmed = String(rawUrl).trim().replace(/\/+$/, "");
  if (trimmed === "") return { ok: false };
  if (/[\u0000-\u001f\u007f]/.test(trimmed)) return { ok: false };
  if (
    trimmed.includes("?") ||
    trimmed.includes("#") ||
    trimmed.includes("\\")
  ) {
    return { ok: false };
  }
  if (!/^https?:\/\//i.test(trimmed)) return { ok: false };
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return { ok: false };
  }
  if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
    return { ok: false };
  }
  if (parsed.hostname === "") return { ok: false };
  const rest = trimmed.slice(trimmed.indexOf("://") + 3);
  const authority = rest.split(/[/?#]/)[0] ?? "";
  if (authority === "") return { ok: false };
  if (
    authority.includes("@") &&
    parsed.username === "" &&
    parsed.password === ""
  ) {
    return { ok: false };
  }
  const hadCredentials = parsed.username !== "" || parsed.password !== "";
  if (hadCredentials) {
    parsed.username = "";
    parsed.password = "";
  }
  const url = parsed.toString().replace(/\/+$/, "");
  if (url === "") return { ok: false };
  return { ok: true, url, hadCredentials };
}

function isLoopbackHost(hostname: string): boolean {
  const host = hostname.toLowerCase().replace(/^\[|\]$/g, "");
  return (
    host === "localhost" ||
    host === "::1" ||
    /^127(?:\.\d{1,3}){3}$/.test(host)
  );
}

function isPlaintextNonLoopback(url: string): boolean {
  try {
    const parsed = new URL(url);
    return parsed.protocol === "http:" && !isLoopbackHost(parsed.hostname);
  } catch {
    return false;
  }
}

function resolveEnabledSetting(
  file: Record<string, unknown>,
  quiet = false
): boolean {
  let enabled = true;
  const enabledEnv = firstEnv(ENABLED_ENV_NAMES);
  if (enabledEnv !== undefined) {
    const parsed = parseBooleanSetting(enabledEnv);
    if (parsed === undefined && !quiet) {
      reportDiagnostic(
        "[deltachat-bridge] invalid enabled setting; disabling bridge connection",
        "warning"
      );
    }
    enabled = parsed === true;
  } else {
    for (const key of ENABLED_FILE_KEYS) {
      if (!isPresentExplicitValue(file[key])) continue;
      const parsed = parseBooleanSetting(file[key]);
      if (parsed === undefined && !quiet) {
        reportDiagnostic(
          "[deltachat-bridge] invalid enabled setting; disabling bridge connection",
          "warning"
        );
      }
      enabled = parsed === true;
      break;
    }
  }
  return enabled;
}

function loadConfig(): BridgeConfig | null {
  const configPath = resolveConfigPath();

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

  const pollMs = resolvePollMs(filePollMs);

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
      reportDiagnostic(
        `[deltachat-bridge] invalid notify level; using ${DEFAULT_NOTIFY}`,
        "warning"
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

  const enabled = resolveEnabledSetting(file);
  if (String(rawUrl).trim() === "") return null;
  const urlCheck = checkBridgeUrl(rawUrl);
  let url = "";
  let invalidUrl = false;
  if (!urlCheck.ok) {
    invalidUrl = true;
    reportDiagnostic(
      "[deltachat-bridge] invalid bridge URL; polling disabled",
      "warning"
    );
  } else {
    url = urlCheck.url;
    if (urlCheck.hadCredentials) {
      reportDiagnostic(
        "[deltachat-bridge] bridge URL credentials are not supported and were removed",
        "warning"
      );
    }
    if (token && isPlaintextNonLoopback(url)) {
      reportDiagnostic(
        "[deltachat-bridge] bridge token will be sent over plaintext http to a non-loopback host; use https or loopback",
        "warning"
      );
    }
  }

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

  // Lazy group provisioning is the default in group mode: env wins over
  // file (an invalid env value disables it and is logged, never falling
  // through to the file). Blank (and null) values are treated as absent:
  // firstEnv skips blank env values, and a blank/null file key falls
  // through to the next file alias. The first present file alias wins;
  // if it is invalid (including non-string/non-boolean values such as
  // numbers), it is logged and disables lazy provisioning (-> eager)
  // without falling through. The warning is emitted on every loadConfig
  // (each session_start) and never echoes the raw value or the token.
  // Explicit falsy (0/false/no/off env or file false) opts into eager;
  // absent/blank/null leave the default true.
  let lazyGroup = true;
  const lazyEnv = firstEnv(LAZY_GROUP_ENV_NAMES);
  if (lazyEnv !== undefined) {
    const parsed = parseBooleanSetting(lazyEnv);
    if (parsed === undefined) {
      reportDiagnostic(
        "[deltachat-bridge] invalid lazy group setting; disabling lazy provisioning",
        "warning"
      );
    }
    lazyGroup = parsed === true;
  } else {
    for (const key of LAZY_GROUP_FILE_KEYS) {
      if (!isPresentExplicitValue(file[key])) continue;
      const parsed = parseBooleanSetting(file[key]);
      if (parsed === undefined) {
        reportDiagnostic(
          "[deltachat-bridge] invalid lazy group setting; disabling lazy provisioning",
          "warning"
        );
      }
      lazyGroup = parsed === true;
      break;
    }
  }

  return {
    url,
    token: token || undefined,
    chatId,
    address,
    invalidExplicitTarget: invalidExplicitTarget || undefined,
    invalidUrl: invalidUrl || undefined,
    enabled,
    groupName,
    lazyGroup,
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
  reportDiagnostic(
    `[deltachat-bridge] ${prefix}: ${failureDetail(error, token)}`,
    "warning"
  );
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
      // Include a bounded server error detail when available so failures
      // are diagnosable; every caller logs via logFailure/failureDetail,
      // which redacts the bridge token before anything reaches stderr.
      let detail = "";
      try {
        const text = await response.text();
        if (text) {
          try {
            const parsed = JSON.parse(text);
            if (parsed && typeof parsed.error === "string") detail = parsed.error;
          } catch {
            // Not JSON: fall through to the raw (bounded) text below.
          }
          if (!detail) detail = text;
          detail = detail.replace(/\s+/g, " ").trim().slice(0, 200);
        }
      } catch {
        // Body unavailable (aborted, etc.): status-only error below.
      }
      throw new Error(
        `${label} HTTP ${response.status}${detail ? `: ${detail}` : ""}`
      );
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
  const inFlightPolls = new Set<Promise<void>>();
  const inFlightReplies = new Set<Promise<void>>();
  const inFlightSettles = new Set<Promise<void>>();
  let configRestartPromise: {
    sessionGen: number;
    promise: Promise<void>;
  } | null = null;
  let configCommitQueue: Promise<void> = Promise.resolve();
  const serializeConfigCommit = <T>(task: () => Promise<T>): Promise<T> => {
    const run = configCommitQueue.then(() => task());
    configCommitQueue = run.then(
      () => undefined,
      () => undefined
    );
    return run;
  };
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
  // Generation token for reload/shutdown races: incremented on every
  // startPolling/stopPolling. A poll captures its generation and must
  // re-check it after every await before injecting, registering,
  // persisting, or otherwise mutating session state, so an in-flight
  // poll from a previous session cannot mutate the new session's state.
  let pollGeneration = 0;
  let sessionGeneration = 0;
  let activeGeneration: number | null = null;
  let lastStartedGeneration = 0;
  let savedByTarget = new Map<string, SavedCursor>();
  let statePath = resolveStatePath();
  let piSessionId = DEFAULT_SESSION;
  let piSessionName: string | undefined;
  let piCwd: string | undefined;
  let groupChatId: number | undefined;
  let groupNameStored: string | undefined;
  let savedGroup: SavedGroup | undefined;
  let lastProvisionError: string | null = null;
  let pendingUnregisters: PendingUnregisterTarget[] = [];
  let runSuppressed = false;
  // Single-flight guard for group provisioning, keyed by generation:
  // concurrent ensureGroup callers in the same generation (overlapping
  // agent_settled handlers, or a poll racing a settle) share one
  // in-flight POST /sessions instead of each creating a group and
  // overwriting groupChatId, which would leak an orphan group.
  let groupProvisionPromise: Promise<boolean> | null = null;
  let groupProvisionGeneration: number | null = null;
  let sessionMode: string | undefined;
  let sessionInert = false;
  let sessionBridgeDisabled = false;
  // Generation at which the current inert session started (null while
  // active). Late cleanup for requests from an earlier (active)
  // generation must still run after an active->inert transition, while
  // requests originating in the inert generation itself (defensively
  // unreachable: inert handlers never start any) must not.
  let inertGeneration: number | null = null;
  // Latest session_start ctx, kept so diagnostics and asynchronous group
  // creation can notify through pi's UI instead of raw stderr.
  let sessionContext: any = undefined;

  const instanceDiagnosticSink: DiagnosticSink = (
    message: string,
    level: DiagnosticLevel
  ): void => {
    const ctx = sessionContext;
    if (
      !isInertSessionMode(sessionMode) &&
      ctx?.hasUI !== false &&
      typeof ctx?.ui?.notify === "function"
    ) {
      ctx.ui.notify(message, level);
      return;
    }
    process.stderr.write(`${message}\n`);
  };
  activeDiagnosticSink = instanceDiagnosticSink;

  const isCurrentGeneration = (gen: number): boolean =>
    gen === pollGeneration && activeGeneration === gen;

  let stateBridgeUrl: string | undefined = undefined;
  let skipStatePersist = false;
  const loadStateForConfig = (cfg: BridgeConfig): LoadedState => {
    statePath = resolveStatePath();
    const loaded = loadSessionState(statePath, piSessionId);
    if (loaded.url !== undefined && loaded.url !== cfg.url) {
      // Stored group/cursors belong to a different bridge URL: ignore and
      // clear them so they cannot reactivate if the URL changes back.
      saveSessionState(
        statePath,
        piSessionId,
        new Map<string, SavedCursor>(),
        undefined,
        cfg.url
      );
      return { targets: new Map<string, SavedCursor>() };
    }
    return loaded;
  };
  let stateTargetKey = "";

  const persistCursor = (): void => {
    if (skipStatePersist || stateTargetKey === "") return;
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
      saveSessionState(statePath, piSessionId, savedByTarget, savedGroup, stateBridgeUrl);
      return;
    }
    if (lastEpoch === null) return;
    savedByTarget.set(stateTargetKey, { epoch: lastEpoch, after });
    saveSessionState(statePath, piSessionId, savedByTarget, savedGroup, stateBridgeUrl);
  };

  const persistGroupNow = (): void => {
    if (skipStatePersist || groupChatId === undefined) return;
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
    saveSessionState(statePath, piSessionId, savedByTarget, savedGroup, stateBridgeUrl);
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

  const pendingTargetFor = (
    cfg: BridgeConfig,
    chatIdOverride?: number
  ): PendingUnregisterTarget => ({
    cfg,
    chatId:
      chatIdOverride ?? (cfg.address !== undefined ? undefined : effectiveChatId(cfg)),
  });

  const pendingTargetKey = (target: PendingUnregisterTarget): string =>
    JSON.stringify([
      target.cfg.url,
      target.cfg.token ?? "",
      target.cfg.address ?? "",
      target.chatId ?? "",
    ]);

  const rememberPendingUnregister = (
    cfg: BridgeConfig,
    chatIdOverride?: number
  ): void => {
    const target = pendingTargetFor(cfg, chatIdOverride);
    if (target.cfg.address === undefined && target.chatId === undefined) {
      return;
    }
    const key = pendingTargetKey(target);
    if (!pendingUnregisters.some((t) => pendingTargetKey(t) === key)) {
      if (pendingUnregisters.length >= 16) pendingUnregisters.shift();
      pendingUnregisters.push(target);
    }
  };

  const forgetPendingUnregister = (
    cfg: BridgeConfig,
    chatIdOverride?: number
  ): void => {
    const key = pendingTargetKey(pendingTargetFor(cfg, chatIdOverride));
    pendingUnregisters = pendingUnregisters.filter(
      (t) => pendingTargetKey(t) !== key
    );
  };

  const suppressCurrentRun = (): void => {
    runSuppressed = true;
    latestAssistantText = "";
    runStartedAt = null;
    runExternal = false;
  };

  const retryPendingUnregisters = async (
    shouldAbort?: () => boolean,
    deadline = Date.now() + 5000
  ): Promise<void> => {
    for (const target of [...pendingUnregisters]) {
      if (shouldAbort?.() || Date.now() >= deadline) return;
      const settled = await unregisterExternal(target.cfg, target.chatId);
      if (settled) {
        const key = pendingTargetKey(target);
        pendingUnregisters = pendingUnregisters.filter(
          (t) => pendingTargetKey(t) !== key
        );
      }
      if (shouldAbort?.() || Date.now() >= deadline) return;
    }
  };

  const hasStoredGroup = (): boolean =>
    groupChatId !== undefined || (savedGroup !== undefined && savedGroup.chat_id > 0);

  // Bridge pruned this provisioned group: forget the dead group and
  // cursor (persisted), reset poll state, and stop polling the dead
  // id. Lazy mode then idles until the next notification provisions
  // a fresh group via ensureGroup. Explicit targets are unaffected.
  const clearPrunedGroup = (cfg: BridgeConfig, gen: number): void => {
    if (!isCurrentGeneration(gen) || stopped) return;
    if (!isGroupMode(cfg)) return;
    groupChatId = undefined;
    groupNameStored = undefined;
    savedGroup = undefined;
    savedByTarget.delete("group");
    lastEpoch = null;
    after = 0;
    lastRegisterAt = null;
    lastPollError = null;
    lastProvisionError = null;
    if (!skipStatePersist) {
      saveSessionState(statePath, piSessionId, savedByTarget, undefined, cfg.url);
    }
  };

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
    reportDiagnostic(message, "warning");
  };

  const ensureGroup = (
    cfg: BridgeConfig,
    gen: number
  ): Promise<boolean> => {
    if (!isCurrentGeneration(gen) || sessionBridgeDisabled) {
      return Promise.resolve(false);
    }
    if (!isGroupMode(cfg)) return Promise.resolve(true);
    if (groupChatId !== undefined) return Promise.resolve(true);
    if (savedGroup && savedGroup.chat_id > 0) {
      groupChatId = savedGroup.chat_id;
      groupNameStored = savedGroup.name;
      return Promise.resolve(true);
    }
    // Single flight (see groupProvisionPromise): a concurrent caller in
    // the same generation shares the in-flight request and its result
    // rather than issuing a second POST /sessions. A caller from a new
    // generation (reload) deliberately starts its own request; the stale
    // in-flight one unregisters its late group via the guards below.
    if (
      groupProvisionPromise !== null &&
      groupProvisionGeneration === gen
    ) {
      return groupProvisionPromise;
    }
    const promise = (async (): Promise<boolean> => {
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
      if (!isCurrentGeneration(gen) || stopped || sessionBridgeDisabled) {
        if (sessionInert && inertGeneration !== null && gen >= inertGeneration) return false;
        // Shutdown raced provisioning: the bridge already registered the
        // new group inbox-side, so unregister the returned chat_id before
        // returning (no state file is written for the orphaned group).
        if (response && response.ok === true && chatId !== undefined) {
          const settled = await unregisterExternal(cfg, chatId);
          if (settled) {
            forgetPendingUnregister(cfg, chatId);
          } else {
            rememberPendingUnregister(cfg, chatId);
          }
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
      return isCurrentGeneration(gen) && !stopped;
    } catch (error) {
      if (!isCurrentGeneration(gen) || stopped || sessionBridgeDisabled) {
        return false;
      }
      const detail = failureDetail(error, cfg.token);
      if (detail !== lastProvisionError) {
        lastProvisionError = detail;
        logFailure("create session group failed", error, cfg.token);
      }
      return false;
    }
    })();
    groupProvisionPromise = promise;
    groupProvisionGeneration = gen;
    const clearProvision = (): void => {
      if (groupProvisionPromise === promise) {
        groupProvisionPromise = null;
        groupProvisionGeneration = null;
      }
    };
    promise.then(clearProvision, clearProvision);
    return promise;
  };

  const fetchInbox = async (cfg: BridgeConfig, afterSeq: number): Promise<any> => {
    const target = cfg.address
      ? `address=${encodeURIComponent(cfg.address)}`
      : `chat_id=${encodeURIComponent(String(effectiveChatId(cfg)))}`;
    const url = `${cfg.url}/inbox?${target}&after=${afterSeq}`;
    const headers = authHeaders(cfg);
    return await fetchJson(url, { method: "GET", headers }, "inbox");
  };

  const registerExternal = async (
    cfg: BridgeConfig,
    gen: number
  ): Promise<void> => {
    if (!isCurrentGeneration(gen) || stopped || sessionBridgeDisabled) return;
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
      if (!isCurrentGeneration(gen) || stopped || sessionBridgeDisabled) {
        if (sessionInert && inertGeneration !== null && gen >= inertGeneration) return;
        // Shutdown/reload raced this registration: the server may now
        // hold a registration whose response landed after the old
        // session stopped (and already unregistered). Undo the
        // captured target (idempotent) before returning so this
        // cannot leave a lingering 5-minute registration, and never
        // mutate the new session's registration state.
        const unregisterChatId = cfg.address ? undefined : chatId;
        const settled = await unregisterExternal(cfg, unregisterChatId);
        if (settled) {
          forgetPendingUnregister(cfg, unregisterChatId);
        } else {
          rememberPendingUnregister(cfg, unregisterChatId);
        }
        return;
      }
      lastRegisterAt = Date.now();
      lastRegisterError = null;
      // Refresh updated_at on successful registration (at most once
      // per REGISTER_REFRESH_MS, via the throttle above) so a long-lived
      // idle session that never saves is not pruned by another
      // session's session_start. Only stamp when there is stored
      // state worth keeping.
      if (
        !skipStatePersist &&
        (savedGroup !== undefined || savedByTarget.size > 0)
      ) {
        saveSessionState(
          statePath,
          piSessionId,
          savedByTarget,
          savedGroup,
          stateBridgeUrl
        );
      }
    } catch (error) {
      if (!isCurrentGeneration(gen) || stopped || sessionBridgeDisabled) return;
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
  ): Promise<boolean> => {
    if (cfg.invalidUrl || cfg.url.trim() === "") {
      lastRegisterAt = null;
      return true;
    }
    const headers = authHeaders(cfg);
    headers["content-type"] = "application/json";
    const chatId = chatIdOverride ?? effectiveChatId(cfg);
    if (!cfg.address && chatId === undefined) {
      lastRegisterAt = null;
      return true;
    }
    const body: Record<string, unknown> =
      cfg.address && chatIdOverride === undefined
        ? { address: cfg.address }
        : { chat_id: chatId };

    let settled = true;
    try {
      await fetchJson(
        `${cfg.url}/inbox/unregister`,
        { method: "POST", headers, body: JSON.stringify(body) },
        "unregister",
        UNREGISTER_TIMEOUT_MS
      );
    } catch (error) {
      logFailure("unregister failed", error, cfg.token);
      const detail = errorMessage(error);
      // Permanent client/auth errors will never succeed on retry; drop them
      // instead of retrying forever. Match only the leading status so a 5xx
      // body mentioning "HTTP 404" cannot spoof a permanent failure.
      settled = /^unregister HTTP (400|401|403|404)\b/.test(detail);
    }

    lastRegisterAt = null;
    return settled;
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

  const trackPoll = (): void => {
    let task: Promise<void>;
    task = pollOnce()
      .catch(() => {
        // pollOnce already catches internally; guard fire-and-forget anyway.
      })
      .finally(() => {
        inFlightPolls.delete(task);
      });
    inFlightPolls.add(task);
  };

  const pollOnce = async (): Promise<void> => {
    const cfg = config;
    const gen = pollGeneration;
    if (
      !cfg ||
      cfg.enabled === false ||
      sessionBridgeDisabled ||
      cfg.invalidUrl ||
      cfg.invalidExplicitTarget ||
      polling ||
      stopped
    ) {
      return;
    }
    if (!isCurrentGeneration(gen)) return;
    polling = true;
    const isCurrent = (): boolean => isCurrentGeneration(gen) && !stopped;

    try {
      // Lazy group provisioning: with no stored group, idle silently (no
      // POST /sessions, /inbox, or /inbox/register) until the first
      // notification provisions a group in the agent_settled path.
      if (isGroupMode(cfg) && cfg.lazyGroup && !hasStoredGroup()) return;
      if (!(await ensureGroup(cfg, gen))) return;
      if (!isCurrent() || sessionBridgeDisabled) return;
      let response: any = null;

      for (let attempt = 0; attempt < 2; attempt++) {
        if (sessionBridgeDisabled) return;
        response = await fetchInbox(cfg, after);
        if (!isCurrent() || sessionBridgeDisabled) return;
        if (isGroupMode(cfg) && response && response.pruned === true) {
          clearPrunedGroup(cfg, gen);
          return;
        }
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
            await registerExternal(cfg, gen);
            if (!isCurrent() || sessionBridgeDisabled) return;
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
            await registerExternal(cfg, gen);
            if (!isCurrent() || sessionBridgeDisabled) return;
            continue;
          }
          lastEpoch = epoch;
          after = 0;
          await registerExternal(cfg, gen);
          if (!isCurrent() || sessionBridgeDisabled) return;
          break;
        }

        if (epoch !== lastEpoch) {
          // Bridge restarted: reset the cursor and refetch from the new epoch.
          lastEpoch = epoch;
          after = 0;
          persistCursor();
          response = null;
          lastRegisterAt = null;
          await registerExternal(cfg, gen);
          if (!isCurrent() || sessionBridgeDisabled) return;
          continue;
        }

        await registerExternal(cfg, gen);
        if (!isCurrent() || sessionBridgeDisabled) return;
        break;
      }

      if (!response || !isCurrent() || sessionBridgeDisabled) return;

      lastPollError = null;

      const messages = Array.isArray(response.messages) ? response.messages.slice() : [];
      messages.sort((a: any, b: any) => (a?.seq ?? 0) - (b?.seq ?? 0));

      for (const message of messages) {
        if (!isCurrent() || sessionBridgeDisabled) return;
        const seq = typeof message?.seq === "number" ? message.seq : null;
        if (seq === null || seq <= after) continue;

        const text = typeof message.text === "string" ? message.text : "";

        if (text.trim() !== "") {
          if (!isCurrent()) return;
          try {
            await Promise.resolve(pi.sendUserMessage(text, { deliverAs: "steer" }));
          } catch (error) {
            if (!isCurrent() || sessionBridgeDisabled) return;
            // Keep `after` unchanged so the same message is retried next poll.
            const detail = failureDetail(error, cfg.token);
            if (detail !== lastInjectError) {
              lastInjectError = detail;
              logFailure("inject failed", error, cfg.token);
            }
            return;
          }

          if (isCurrent()) {
            // Advance the cursor immediately after a successful
            // injection so a shutdown cannot cause reinjection.
            advanceCursor(seq);
            lastInjectError = null;
            runExternal = true;
          } else if (gen === lastStartedGeneration && activeGeneration === null && !sessionInert) {
            // Only shutdown intervened (no new session started): the
            // session globals still belong to this poll's session, so
            // advancing/persisting its own cursor here is safe and
            // prevents reinjection after a restart. If a new session
            // has started, an in-flight old poll must not mutate the
            // new session's state at all.
            advanceCursor(seq);
            return;
          } else {
            return;
          }
          if (!isCurrent()) return;
        } else {
          if (!isCurrent()) return;
          advanceCursor(seq);
        }
      }
    } catch (error) {
      if (!isCurrent() || sessionBridgeDisabled) return;
      const detail = failureDetail(error, cfg.token);
      if (detail !== lastPollError) {
        lastPollError = detail;
        logFailure("inbox poll failed", error, cfg.token);
      }
    } finally {
      // A stale poll must not clear the polling flag owned by a poll
      // from the new generation (startPolling already reset it).
      if (gen === pollGeneration) polling = false;
    }
  };

  const startPolling = (
    preloadedConfig?: BridgeConfig | null,
    resetSessionState = false
  ): void => {
    // Invalidate any in-flight poll from a previous session and allow
    // the new session's first poll to run immediately.
    skipStatePersist = false;
    const gen = ++pollGeneration;
    activeGeneration = gen;
    lastStartedGeneration = gen;
    polling = false;
    stopped = false;
    if (timer) {
      clearInterval(timer);
      timer = null;
    }

    config = preloadedConfig === undefined ? loadConfig() : preloadedConfig;
    groupChatId = undefined;
    groupNameStored = undefined;
    savedGroup = undefined;
    savedByTarget = new Map<string, SavedCursor>();
    stateTargetKey = "";
    stateBridgeUrl = undefined;
    lastEpoch = null;
    after = 0;
    lastRegisterAt = null;
    lastProvisionError = null;
    // Config/session reload starts a fresh diagnostic baseline: an identical
    // failure detail against new settings must not be suppressed by dedupe
    // state from before the reload.
    lastPollError = null;
    lastInjectError = null;
    lastRegisterError = null;

    if (config) {
      statePath = resolveStatePath();
      stateBridgeUrl = config.url;
    }

    if (config?.invalidUrl) {
      activeGeneration = null;
      return;
    }

    if (config && (config.enabled === false || sessionBridgeDisabled)) {
      activeGeneration = null;
      stopped = true;
      return;
    }

    if (config?.invalidExplicitTarget) {
      activeGeneration = null;
      reportDiagnostic(
        "[deltachat-bridge] invalid explicit bridge target configured; polling disabled (fix DELTACHAT_BRIDGE_CHAT_ID/address or remove it to use group provisioning)",
        "warning"
      );
      return;
    }

    if (config) {
      const loaded = resetSessionState
        ? { targets: new Map<string, SavedCursor>() }
        : loadStateForConfig(config);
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
      activeGeneration = null;
      reportDiagnostic(
        `[deltachat-bridge] not configured: set DELTACHAT_BRIDGE_URL or create ${resolveConfigPath()}`,
        "warning"
      );
      return;
    }

    const interval = setInterval(() => {
      trackPoll();
    }, config.pollMs);

    if (typeof (interval as any).unref === "function") {
      (interval as any).unref();
    }

    timer = interval;
    trackPoll();
  };

  const stopPolling = (): void => {
    // Flush the current cursor before stopping, but only for the
    // matching current generation (best effort; saveSessionState
    // already logs path-only on failure and never throws). A repeated
    // stop, or a stop after a new session started, persists nothing
    // for the stale generation.
    if (activeGeneration !== null && activeGeneration === pollGeneration) {
      try {
        persistCursor();
      } catch {
        // persistCursor/saveSessionState are best-effort by design.
      }
    }
    pollGeneration++;
    activeGeneration = null;
    polling = false;
    stopped = true;
    if (timer) {
      clearInterval(timer);
      timer = null;
    }
  };

  const captureSessionContext = (ctx: any, event?: any): void => {
    if (ctx && typeof ctx === "object" && "mode" in ctx) {
      sessionMode = normalizedSessionMode(ctx.mode);
    }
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
    if (typeof sid === "string" && sid.trim() !== "") {
      piSessionId = sid.trim();
    }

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
    if (typeof sname === "string" && sname.trim() !== "") {
      piSessionName = sname;
    }

    let cwd: unknown = ctx?.cwd ?? ev.cwd;
    if (typeof cwd !== "string" || cwd.trim() === "") {
      try {
        cwd =
          typeof sm?.getCwd === "function" ? sm.getCwd() : sm?.cwd;
      } catch {
        cwd = undefined;
      }
    }
    if (typeof cwd === "string" && cwd.trim() !== "") {
      piCwd = cwd;
    }
  };

  pi.on("session_start", async (event: any, ctx: any) => {
    sessionGeneration++;
    piSessionId = DEFAULT_SESSION;
    piSessionName = undefined;
    piCwd = undefined;
    sessionMode = undefined;
    sessionContext = undefined;
    sessionBridgeDisabled = false;
    latestAssistantText = "";
    runStartedAt = null;
    runExternal = false;
    runSuppressed = false;
    activeDiagnosticSink = instanceDiagnosticSink;
    captureSessionContext(ctx, event);
    if (isInertSessionMode(sessionMode)) {
      sessionInert = true;
      config = null;
      stopped = true;
      polling = false;
      activeGeneration = null;
      pollGeneration++;
      // Invalidate any in-flight poll from a prior active session:
      // lastStartedGeneration must no longer match it, otherwise its
      // post-injection cursor advance would persist state while inert
      // (that advance is for the shutdown-only case, not a new session).
      lastStartedGeneration = pollGeneration;
      inertGeneration = pollGeneration;
      if (timer) { clearInterval(timer); timer = null; }
      reportDiagnostic(
        "[deltachat-bridge] inactive: extension only runs in interactive TUI sessions; skipping this session",
        "warning"
      );
      return;
    }
    sessionInert = false;
    inertGeneration = null;
    startPolling();
  });

  pi.on("session_shutdown", async () => {
    sessionGeneration++;
    const shutdownSessionGen = sessionGeneration;
    const hadActivePolling = activeGeneration !== null;
    stopPolling();
    if (activeDiagnosticSink === instanceDiagnosticSink) {
      activeDiagnosticSink = null;
    }
    if (!sessionInert) {
      const targets: PendingUnregisterTarget[] = [];
      const addTarget = (target: PendingUnregisterTarget): void => {
        const key = pendingTargetKey(target);
        if (!targets.some((t) => pendingTargetKey(t) === key)) targets.push(target);
      };
      for (const target of pendingUnregisters) addTarget(target);
      const cfg = config;
      if (
        cfg &&
        cfg.enabled !== false &&
        (!sessionBridgeDisabled || hadActivePolling)
      ) {
        addTarget(pendingTargetFor(cfg));
      }
      // Remember every target first so deadline/generation breaks cannot
      // drop the active target or unattempted pending ones.
      for (const target of targets) {
        rememberPendingUnregister(target.cfg, target.chatId);
      }
      const deadline = Date.now() + 5000;
      for (const target of targets) {
        if (
          sessionGeneration !== shutdownSessionGen ||
          Date.now() >= deadline
        ) {
          break;
        }
        const settled = await unregisterExternal(target.cfg, target.chatId);
        if (settled) {
          forgetPendingUnregister(target.cfg, target.chatId);
        } else {
          rememberPendingUnregister(target.cfg, target.chatId);
        }
      }
    }
    if (sessionGeneration === shutdownSessionGen) {
      sessionBridgeDisabled = false;
    }
  });

  pi.on("agent_start", async () => {
    if (sessionInert) return;
    if (sessionBridgeDisabled || config?.enabled === false) {
      runSuppressed = true;
      return;
    }
    runSuppressed = false;
    if (runStartedAt === null) runStartedAt = Date.now();
  });

  pi.on("message_end", async (event: any) => {
    if (sessionInert) return;
    if (
      runSuppressed ||
      sessionBridgeDisabled ||
      config?.enabled === false
    ) {
      return;
    }
    const message = event?.message;
    if (!message || message.role !== "assistant") return;
    latestAssistantText = extractAssistantText(message.content);
  });

  pi.on("agent_settled", async (_event: any, ctx: any) => {
    const settleSessionGen = sessionGeneration;
    // Defense in depth: also honor a non-tui ctx.mode on this handler
    // in case agent_settled arrives without a preceding session_start.
    if (sessionInert || isInertSessionMode(normalizedSessionMode(ctx?.mode))) {
      return;
    }
    // Snapshot/clear the completed run synchronously so a new run that starts
    // while this settle is queued behind a config restart cannot clobber it.
    const text = latestAssistantText.trim();
    const startedAt = runStartedAt;
    const external = runExternal;
    latestAssistantText = "";
    runStartedAt = null;
    runExternal = false;
    const suppressedRun = runSuppressed;
    runSuppressed = false;
    if (sessionBridgeDisabled || suppressedRun) return;
    // A config save restarting polling queues settles until the new
    // generation is live instead of dropping replies on stopped=true.
    // Promise belongs to its original session; never block a newer session.
    const restartWait = configRestartPromise;
    if (restartWait && restartWait.sessionGen === settleSessionGen) {
      await restartWait.promise;
    }
    if (sessionGeneration !== settleSessionGen) return;
    if (sessionInert || sessionBridgeDisabled) return;

    let settleTask: Promise<void>;
    const run = async (): Promise<void> => {
      const gen = pollGeneration;
      if (stopped || sessionBridgeDisabled) return;
      if (!text) return;

      const cfg = config ?? loadConfig();
      if (!cfg || cfg.enabled === false || cfg.invalidUrl || cfg.invalidExplicitTarget) return;
      if (!shouldNotify(cfg, external, startedAt)) return;

      if (cfg.lazyGroup && isGroupMode(cfg)) {
        if (!isCurrentGeneration(gen)) return;
        if (!(await ensureGroup(cfg, gen))) return;
        if (!isCurrentGeneration(gen) || stopped) return;
      }

      if (!isCurrentGeneration(gen) || stopped || sessionBridgeDisabled) return;
      let replyTask: Promise<void>;
      replyTask = postReply(cfg, text).finally(() => {
        inFlightReplies.delete(replyTask);
      });
      inFlightReplies.add(replyTask);
      try {
        await replyTask;
      } catch (error) {
        if (sessionInert || sessionGeneration !== settleSessionGen) return;
        logFailure("send failed", error, cfg.token);
      }
    };
    settleTask = run().finally(() => {
      inFlightSettles.delete(settleTask);
    });
    inFlightSettles.add(settleTask);
    await settleTask;
  });

  const effectiveGlobalEnabled = (
    cfg: BridgeConfig | null,
    filePath = resolveConfigPath()
  ): boolean =>
    cfg
      ? cfg.enabled !== false
      : resolveEnabledSetting(readLocalFile(filePath, true), true);

  const formatConfigSummary = (
    cfg: BridgeConfig | null,
    sessionDisabled: boolean
  ): string => {
    const filePath = resolveConfigPath();
    const lines = [`Delta Chat bridge config (${filePath})`];
    const globalEnabled = effectiveGlobalEnabled(cfg, filePath);
    lines.push(
      `connection (global): ${globalEnabled ? "enabled" : "disabled"}`
    );
    const sessionState = sessionInert
      ? "inactive (non-TUI)"
      : sessionDisabled
        ? "disabled"
        : "enabled";
    lines.push(`connection (session): ${sessionState}`);
    if (!cfg) {
      lines.push("status: not configured (no usable bridge URL)");
    } else {
      lines.push(
        cfg.invalidUrl ? "url: invalid (polling disabled)" : `url: ${cfg.url}`
      );
      lines.push(`token: ${cfg.token ? "set" : "not set"}`);
      if (cfg.invalidExplicitTarget) {
        lines.push("target: invalid explicit target (polling disabled)");
      } else if (cfg.address) {
        lines.push(`target: address ${cfg.address}`);
      } else if (cfg.chatId !== undefined) {
        lines.push(`target: chat_id ${cfg.chatId}`);
      } else {
        lines.push("target: group (auto-provision)");
      }
      if (cfg.groupName) {
        lines.push(`group_name: ${cfg.groupName} (newly provisioned groups)`);
      }
      lines.push(`notify: ${cfg.notify} (long_run_ms=${cfg.longRunMs})`);
      lines.push(`poll_ms: ${cfg.pollMs}`);
      lines.push(`lazy_group: ${cfg.lazyGroup ? "on" : "off"}`);
    }
    const envNames = envOverrideNames();
    if (envNames.length > 0) {
      lines.push(`config env vars set (precedence over file/default): ${envNames.join(", ")}`);
    }
    return lines.join("\n");
  };

  const notifyCommand = (
    ctx: any,
    message: string,
    kind: "info" | "warning" | "error" = "info"
  ): void => {
    if (ctx?.hasUI !== false && typeof ctx?.ui?.notify === "function") {
      try {
        ctx.ui.notify(message, kind);
        return;
      } catch {
        // notify itself failed: fall straight to stderr without calling it
        // again through the diagnostic sink.
        try {
          process.stderr.write(`${message}\n`);
        } catch {
          // ignore
        }
        return;
      }
    }
    reportDiagnostic(message, kind);
  };

  const waitForPendingOperations = async (
    deadline: number,
    shouldAbort?: () => boolean
  ): Promise<void> => {
    while (!shouldAbort?.() && Date.now() < deadline) {
      const pending = [
        ...inFlightPolls,
        ...inFlightReplies,
        ...inFlightSettles,
      ];
      if (pending.length === 0) break;
      const remaining = deadline - Date.now();
      if (remaining <= 0) break;
      let waitTimer: ReturnType<typeof setTimeout> | null = null;
      try {
        await Promise.race([
          Promise.allSettled(pending),
          new Promise<void>((resolve) => {
            waitTimer = setTimeout(resolve, remaining);
            if (typeof (waitTimer as any).unref === "function") {
              (waitTimer as any).unref();
            }
          }),
        ]);
      } finally {
        if (waitTimer !== null) clearTimeout(waitTimer);
      }
      if (shouldAbort?.()) break;
    }
  };

  const restartAfterConfigSave = async (
    ctx: any,
    previousCfg: BridgeConfig | null,
    nextCfg: BridgeConfig | null,
    commandSessionGen: number
  ): Promise<void> => {
    if (sessionInert) return;
    const isStaleSession = (): boolean =>
      sessionGeneration !== commandSessionGen;
    if (isStaleSession()) return;
    const hadActivePolling = activeGeneration !== null;
    let resolveRestart: (() => void) | null = null;
    const restartPromise = new Promise<void>((resolve) => {
      resolveRestart = resolve;
    });
    const restartEntry = {
      sessionGen: commandSessionGen,
      promise: restartPromise,
    };
    configRestartPromise = restartEntry;
    try {
      // Pause poll ticks without invalidating the current generation yet, so
      // an in-flight settle (including lazy group provisioning) can finish
      // against the old config instead of being dropped by stopped=true.
      if (timer) {
        clearInterval(timer);
        timer = null;
      }
      const deadline = Date.now() + 5000;
      await waitForPendingOperations(deadline, isStaleSession);
      if (isStaleSession()) return;
      stopPolling();
      // Remember the generation we stopped. A session_shutdown or new
      // session_start during the awaits below bumps pollGeneration and must
      // cancel this restart so it cannot resurrect polling after shutdown or
      // overwrite a newer session's context/state.
      const restartGen = pollGeneration;
      const routingChanged =
        !previousCfg ||
        !nextCfg ||
        previousCfg.url !== nextCfg.url ||
        previousCfg.token !== nextCfg.token ||
        previousCfg.enabled !== nextCfg.enabled ||
        previousCfg.invalidExplicitTarget !== nextCfg.invalidExplicitTarget ||
        targetKey(previousCfg) !== targetKey(nextCfg);
      if (
        hadActivePolling &&
        routingChanged &&
        previousCfg &&
        !previousCfg.invalidExplicitTarget
      ) {
        const target = pendingTargetFor(previousCfg);
        const settled = await unregisterExternal(previousCfg, target.chatId);
        if (settled) {
          forgetPendingUnregister(previousCfg, target.chatId);
        } else {
          rememberPendingUnregister(previousCfg, target.chatId);
        }
        if (isStaleSession() || pollGeneration !== restartGen) return;
      }
      if (nextCfg?.enabled === false) {
        suppressCurrentRun();
      }
      if (
        previousCfg?.enabled === false &&
        nextCfg?.enabled !== false &&
        pendingUnregisters.length > 0
      ) {
        await retryPendingUnregisters(
          () => isStaleSession() || pollGeneration !== restartGen
        );
        if (isStaleSession() || pollGeneration !== restartGen) return;
      }
      const urlChanged = previousCfg?.url !== nextCfg?.url;
      if (urlChanged) {
        // Stored groups/cursors belong to the previous bridge/account;
        // never reuse a numeric chat id against a different URL. commit()
        // already persisted the clear with the new URL before awaits.
        savedByTarget = new Map<string, SavedCursor>();
        savedGroup = undefined;
        groupChatId = undefined;
        groupNameStored = undefined;
        stateTargetKey = "";
        lastEpoch = null;
        after = 0;
        lastRegisterAt = null;
      }
      captureSessionContext(ctx);
      if (isInertSessionMode(sessionMode)) {
        sessionInert = true;
        inertGeneration = pollGeneration;
        return;
      }
      sessionInert = false;
      inertGeneration = null;
      startPolling(nextCfg, urlChanged);
    } finally {
      if (configRestartPromise === restartEntry) {
        configRestartPromise = null;
      }
      if (resolveRestart) (resolveRestart as () => void)();
    }
  };

  const disableBridgeForSession = async (
    commandSessionGen: number
  ): Promise<void> =>
    serializeConfigCommit(async () => {
      if (sessionGeneration !== commandSessionGen) return;
      if (sessionBridgeDisabled) return;
      sessionBridgeDisabled = true;
      if (sessionInert) return;
      suppressCurrentRun();
      if (timer) {
        clearInterval(timer);
        timer = null;
      }
      await waitForPendingOperations(
        Date.now() + 5000,
        () => sessionGeneration !== commandSessionGen
      );
      if (sessionGeneration !== commandSessionGen) return;
      const previousCfg = config;
      const hadActivePolling = activeGeneration !== null;
      stopPolling();
      if (
        hadActivePolling &&
        previousCfg &&
        previousCfg.enabled !== false &&
        !previousCfg.invalidUrl &&
        !previousCfg.invalidExplicitTarget
      ) {
        const target = pendingTargetFor(previousCfg);
        const settled = await unregisterExternal(previousCfg, target.chatId);
        if (settled) {
          forgetPendingUnregister(previousCfg, target.chatId);
        } else {
          rememberPendingUnregister(previousCfg, target.chatId);
        }
        if (sessionGeneration !== commandSessionGen) return;
      }
    });

  const enableBridgeForSession = async (
    commandSessionGen: number
  ): Promise<BridgeConfig | null> =>
    serializeConfigCommit(async () => {
      if (sessionInert) return null;
      if (sessionGeneration !== commandSessionGen) return null;
      if (!sessionBridgeDisabled) return config ?? loadConfig();
      await retryPendingUnregisters(
        () => sessionGeneration !== commandSessionGen
      );
      if (sessionGeneration !== commandSessionGen) return null;
      const cfg = loadConfig();
      sessionBridgeDisabled = false;
      config = cfg;
      if (!cfg || cfg.enabled === false) {
        stopped = true;
        return cfg;
      }
      startPolling(cfg);
      return cfg;
    });

  const sessionEnabledMessage = (cfgNow: BridgeConfig | null): string => {
    if (!cfgNow) {
      return "[deltachat-bridge] bridge connection enabled for this session (bridge not configured)";
    }
    if (cfgNow.enabled === false) {
      return "[deltachat-bridge] bridge connection enabled for this session (globally disabled)";
    }
    if (cfgNow.invalidUrl) {
      return "[deltachat-bridge] bridge connection enabled for this session (bridge URL invalid)";
    }
    if (cfgNow.invalidExplicitTarget) {
      return "[deltachat-bridge] bridge connection enabled for this session (target invalid)";
    }
    return "[deltachat-bridge] bridge connection enabled for this session";
  };

  pi.registerCommand("deltachat", {
    description:
      "Show or configure the Delta Chat bridge extension (connection toggles, URL, token, target, group name, notifications, lazy provisioning, poll/long-run intervals)",
    handler: async (args: any, ctx: any) => {
      captureSessionContext(ctx);
      const text = typeof args === "string" ? args.trim().toLowerCase() : "";
      if (text === "status" || text === "show") {
        notifyCommand(
          ctx,
          formatConfigSummary(loadConfig(), sessionBridgeDisabled),
          "info"
        );
        return;
      }
      const filePath = resolveConfigPath();
      const commandSessionGen = sessionGeneration;
      const isCommandSessionCurrent = (): boolean =>
        sessionGeneration === commandSessionGen && !sessionInert;
      let commandConfig: BridgeConfig | null | undefined = undefined;
      const readEffective = (): BridgeConfig | null => {
        if (commandConfig === undefined) commandConfig = loadConfig();
        return commandConfig;
      };
      const commit = async (
        apply: (model: Record<string, unknown>) => void,
        successMessage: string
      ): Promise<boolean> =>
        serializeConfigCommit(async () => {
          if (!isCommandSessionCurrent()) return false;
          // Create the config directory (freshly created dirs tightened to
          // 0700) before taking the lock, which creates parents itself.
          ensurePrivateConfigDir(path.dirname(filePath));
          const lock = await acquireStateLockAsync(
            filePath,
            () => !isCommandSessionCurrent()
          );
          if (!isCommandSessionCurrent()) {
            releaseStateLock(lock);
            return false;
          }
          if (!lock) {
            notifyCommand(
              ctx,
              `[deltachat-bridge] could not lock config file for update: ${filePath}`,
              "error"
            );
            return false;
          }
          let wrote = false;
          try {
            const read = readConfigFileForEdit(filePath);
            if (!read.ok) {
              notifyCommand(
                ctx,
                read.reason === "unreadable"
                  ? `[deltachat-bridge] could not read config file; not overwriting: ${filePath}`
                  : `[deltachat-bridge] config file is not a valid JSON object; not overwriting: ${filePath}`,
                "error"
              );
              return false;
            }
            const model = read.file;
            apply(model);
            wrote = writeConfigJson(filePath, model);
          } finally {
            releaseStateLock(lock);
          }
          if (!wrote) return false;
          const previousCfg = config;
          const nextCfg = loadConfig();
          if (previousCfg?.url !== nextCfg?.url) {
            // Persist the clear before any await below so a shutdown/replace
            // racing the restart cannot leave old-bridge state reusable, and
            // suppress old-config cursor/register saves during the transition.
            skipStatePersist = true;
            saveSessionState(
              statePath,
              piSessionId,
              new Map<string, SavedCursor>(),
              undefined,
              nextCfg?.url
            );
          }
          await restartAfterConfigSave(
            ctx,
            previousCfg,
            nextCfg,
            commandSessionGen
          );
          if (!isCommandSessionCurrent()) return false;
          commandConfig = nextCfg;
          notifyCommand(
            ctx,
            `[deltachat-bridge] ${successMessage} (${filePath})`,
            "info"
          );
          const envNames = envOverrideNames();
          if (envNames.length > 0) {
            notifyCommand(
              ctx,
              `[deltachat-bridge] config environment variables take precedence: ${envNames.join(", ")}`,
              "warning"
            );
          }
          return true;
        });

      if (text === "session on" || text === "session off") {
        if (
          sessionInert ||
          isInertSessionMode(sessionMode) ||
          ctx?.hasUI === false
        ) {
          notifyCommand(
            ctx,
            "[deltachat-bridge] session connection toggling is available only in interactive TUI sessions",
            "warning"
          );
          return;
        }
        if (!isCommandSessionCurrent()) return;
        if (text === "session off") {
          await disableBridgeForSession(commandSessionGen);
          if (!isCommandSessionCurrent()) return;
          notifyCommand(
            ctx,
            "[deltachat-bridge] bridge connection disabled for this session",
            "info"
          );
        } else {
          const cfgNow = await enableBridgeForSession(commandSessionGen);
          if (!isCommandSessionCurrent()) return;
          commandConfig = cfgNow;
          notifyCommand(ctx, sessionEnabledMessage(cfgNow), "info");
        }
        return;
      }
      if (text === "global on" || text === "global off") {
        if (
          sessionInert ||
          isInertSessionMode(sessionMode) ||
          ctx?.hasUI === false
        ) {
          notifyCommand(
            ctx,
            "[deltachat-bridge] configuration editing is available only in interactive TUI sessions",
            "warning"
          );
          return;
        }
        const enabled = text === "global on";
        await commit((model) => {
          deleteKeys(model, ["enabled", "bridge_enabled", "bridgeEnabled"]);
          model.enabled = enabled;
        }, `bridge connection ${enabled ? "enabled" : "disabled"} globally`);
        return;
      }
      if (text !== "") {
        notifyCommand(
          ctx,
          "Usage: /deltachat [status|show|session on|off|global on|off]",
          "warning"
        );
        return;
      }
      if (sessionInert || isInertSessionMode(sessionMode)) {
        notifyCommand(
          ctx,
          "[deltachat-bridge] configuration editing is available only in interactive TUI sessions",
          "warning"
        );
        return;
      }
      if (
        ctx?.hasUI === false ||
        typeof ctx?.ui?.select !== "function" ||
        typeof ctx?.ui?.input !== "function"
      ) {
        notifyCommand(
          ctx,
          formatConfigSummary(loadConfig(), sessionBridgeDisabled),
          "info"
        );
        return;
      }

      const buildChoices = (): string[] => [
        "Show configuration",
        sessionBridgeDisabled
          ? "Enable bridge for this session"
          : "Disable bridge for this session",
        "Set global bridge connection",
        "Set bridge URL",
        "Set token",
        "Set target",
        "Set group name",
        "Set notification level",
        "Set lazy group provisioning",
        "Set poll interval",
        "Set long-run threshold",
        "Done",
      ];

      for (;;) {
        if (!isCommandSessionCurrent()) return;
        const choice = await ctx.ui.select(
          "Delta Chat bridge configuration",
          buildChoices()
        );
        if (!isCommandSessionCurrent()) return;
        if (choice === undefined || choice === null || choice === "Done") return;

        if (choice === "Show configuration") {
          notifyCommand(
            ctx,
            formatConfigSummary(readEffective(), sessionBridgeDisabled),
            "info"
          );
          continue;
        }

        if (
          choice === "Disable bridge for this session" ||
          choice === "Enable bridge for this session"
        ) {
          if (choice === "Disable bridge for this session") {
            await disableBridgeForSession(commandSessionGen);
            if (!isCommandSessionCurrent()) return;
            notifyCommand(
              ctx,
              "[deltachat-bridge] bridge connection disabled for this session",
              "info"
            );
          } else {
            const cfgNow = await enableBridgeForSession(commandSessionGen);
            if (!isCommandSessionCurrent()) return;
            commandConfig = cfgNow;
            notifyCommand(ctx, sessionEnabledMessage(cfgNow), "info");
          }
          continue;
        }

        if (choice === "Set global bridge connection") {
          const currentGlobal = effectiveGlobalEnabled(
            readEffective(),
            filePath
          )
            ? "enabled"
            : "disabled";
          const globalChoice = await ctx.ui.select(
            `Global bridge connection (current: ${currentGlobal})`,
            ["Enabled", "Disabled", "Cancel"]
          );
          if (!isCommandSessionCurrent()) return;
          if (
            globalChoice === undefined ||
            globalChoice === null ||
            globalChoice === "Cancel"
          ) {
            continue;
          }
          const enabled = globalChoice === "Enabled";
          await commit((model) => {
            deleteKeys(model, ["enabled", "bridge_enabled", "bridgeEnabled"]);
            model.enabled = enabled;
          }, `bridge connection ${enabled ? "enabled" : "disabled"} globally`);
          continue;
        }

        if (choice === "Set bridge URL") {
          const effective = readEffective();
          const currentLabel = !effective
            ? "not set"
            : effective.invalidUrl
              ? "invalid"
              : effective.url;
          const currentPlaceholder =
            effective && !effective.invalidUrl ? effective.url : DEFAULT_URL;
          const input = await ctx.ui.input(
            `Bridge URL (blank keeps current: ${currentLabel})`,
            currentPlaceholder
          );
          if (!isCommandSessionCurrent()) return;
          if (input === undefined) continue;
          const trimmed = String(input).trim();
          if (trimmed === "") {
            notifyCommand(ctx, "[deltachat-bridge] bridge URL unchanged", "info");
            continue;
          }
          const urlCheck = checkBridgeUrl(trimmed);
          if (!urlCheck.ok || urlCheck.hadCredentials) {
            notifyCommand(
              ctx,
              "[deltachat-bridge] invalid bridge URL (expected http:// or https:// base URL without credentials, query, or fragment)",
              "error"
            );
            continue;
          }
          const savedUrl = urlCheck.url;
          await commit((model) => {
            deleteKeys(model, ["url", "bridge_url", "bridgeUrl"]);
            model.url = savedUrl;
          }, `bridge URL set to ${savedUrl}`);
          continue;
        }

        if (choice === "Set token") {
          const input = await ctx.ui.input(
            "Bridge token (input is visible; leave blank to keep current, '-' to clear)"
          );
          if (!isCommandSessionCurrent()) return;
          if (input === undefined) continue;
          const trimmed = String(input).trim();
          if (trimmed === "") {
            notifyCommand(ctx, "[deltachat-bridge] token unchanged", "info");
            continue;
          }
          if (trimmed === "-") {
            await commit((model) => {
              deleteKeys(model, ["token", "bridge_token"]);
            }, "bridge token cleared");
          } else {
            await commit((model) => {
              deleteKeys(model, ["token", "bridge_token"]);
              model.token = trimmed;
            }, "bridge token updated");
          }
          continue;
        }

        if (choice === "Set target") {
          const effectiveTarget = readEffective();
          let currentTarget = "group (auto-provision)";
          if (effectiveTarget?.invalidExplicitTarget) {
            currentTarget = "invalid";
          } else if (effectiveTarget?.address) {
            currentTarget = `address ${effectiveTarget.address}`;
          } else if (effectiveTarget?.chatId !== undefined) {
            currentTarget = `chat_id ${effectiveTarget.chatId}`;
          }
          const targetChoice = await ctx.ui.select(
            `Delta Chat bridge target (current: ${currentTarget})`,
            [
              "Group (auto-provision)",
              "Address",
              "Chat ID",
              "Cancel",
            ]
          );
          if (!isCommandSessionCurrent()) return;
          if (
            targetChoice === undefined ||
            targetChoice === null ||
            targetChoice === "Cancel"
          ) {
            continue;
          }
          if (targetChoice === "Group (auto-provision)") {
            await commit((model) => {
              deleteKeys(model, [
                "address",
                "chat_address",
                "chatAddress",
                "chat_id",
                "chatId",
                "chatID",
              ]);
            }, "target set to group auto-provisioning");
            continue;
          }
          if (targetChoice === "Address") {
            const currentAddress = readEffective()?.address;
            const input = await ctx.ui.input(
              `Delta Chat sender address (blank keeps current: ${currentAddress ?? "none"})`,
              currentAddress ?? ""
            );
            if (!isCommandSessionCurrent()) return;
            if (input === undefined) continue;
            if (String(input).trim() === "") {
              notifyCommand(ctx, "[deltachat-bridge] target unchanged", "info");
              continue;
            }
            const address = parseAddress(String(input));
            if (address === undefined || !isValidAddress(address)) {
              notifyCommand(
                ctx,
                "[deltachat-bridge] invalid address (expected user@domain)",
                "error"
              );
              continue;
            }
            await commit((model) => {
              deleteKeys(model, [
                "address",
                "chat_address",
                "chatAddress",
                "chat_id",
                "chatId",
                "chatID",
              ]);
              model.address = address;
            }, `target set to address ${address}`);
            continue;
          }
          if (targetChoice === "Chat ID") {
            const currentChatId = readEffective()?.chatId;
            const input = await ctx.ui.input(
              `Delta Chat chat id (blank keeps current: ${currentChatId ?? "none"})`,
              currentChatId !== undefined ? String(currentChatId) : ""
            );
            if (!isCommandSessionCurrent()) return;
            if (input === undefined) continue;
            if (String(input).trim() === "") {
              notifyCommand(ctx, "[deltachat-bridge] target unchanged", "info");
              continue;
            }
            const chatId = parsePositiveInt(String(input).trim());
            if (chatId === undefined) {
              notifyCommand(
                ctx,
                "[deltachat-bridge] invalid chat id (expected a positive integer)",
                "error"
              );
              continue;
            }
            await commit((model) => {
              deleteKeys(model, [
                "address",
                "chat_address",
                "chatAddress",
                "chat_id",
                "chatId",
                "chatID",
              ]);
              model.chat_id = chatId;
            }, `target set to chat_id ${chatId}`);
            continue;
          }
          continue;
        }

        if (choice === "Set group name") {
          const currentGroupName = readEffective()?.groupName;
          const input = await ctx.ui.input(
            `Group name override for new groups (blank clears; current: ${currentGroupName ?? "none"})`,
            currentGroupName ?? ""
          );
          if (!isCommandSessionCurrent()) return;
          if (input === undefined) continue;
          const groupName = clampGroupName(String(input));
          await commit((model) => {
            deleteKeys(model, ["group_name", "groupName"]);
            if (groupName !== undefined) model.group_name = groupName;
          }, groupName ? `group name override set to ${groupName} (applies to newly provisioned groups)` : "group name override cleared");
          continue;
        }

        if (choice === "Set notification level") {
          const currentNotify = readEffective()?.notify ?? DEFAULT_NOTIFY;
          const level = await ctx.ui.select(
            `Notification level (current: ${currentNotify})`,
            ["high", "low", "none", "Cancel"]
          );
          if (!isCommandSessionCurrent()) return;
          if (level === undefined || level === null || level === "Cancel") continue;
          await commit((model) => {
            deleteKeys(model, ["notify", "notify_level", "notifyLevel"]);
            model.notify = level;
          }, `notification level set to ${level}`);
          continue;
        }

        if (choice === "Set lazy group provisioning") {
          const effectiveLazy = readEffective();
          const currentLazy =
            effectiveLazy && !effectiveLazy.lazyGroup ? "disabled" : "enabled";
          const lazy = await ctx.ui.select(
            `Lazy group provisioning (current: ${currentLazy})`,
            ["Enabled (default)", "Disabled (eager at session start)", "Cancel"]
          );
          if (!isCommandSessionCurrent()) return;
          if (lazy === undefined || lazy === null || lazy === "Cancel") continue;
          const enabled = lazy === "Enabled (default)";
          await commit((model) => {
            deleteKeys(model, ["lazy_group", "lazyGroup"]);
            model.lazy_group = enabled;
          }, `lazy group provisioning ${enabled ? "enabled" : "disabled"}`);
          continue;
        }

        if (choice === "Set poll interval") {
          const current = readEffective()?.pollMs ?? DEFAULT_POLL_MS;
          const input = await ctx.ui.input(
            `Poll interval in ms (blank keeps current: ${current})`,
            String(current)
          );
          if (!isCommandSessionCurrent()) return;
          if (input === undefined) continue;
          if (String(input).trim() === "") {
            notifyCommand(ctx, "[deltachat-bridge] poll interval unchanged", "info");
            continue;
          }
          const pollMs = parseTimerMs(String(input).trim());
          if (pollMs === undefined) {
            notifyCommand(
              ctx,
              `[deltachat-bridge] invalid poll interval (expected a positive integer up to ${MAX_TIMER_MS})`,
              "error"
            );
            continue;
          }
          await commit((model) => {
            deleteKeys(model, ["poll_ms", "pollMs"]);
            model.poll_ms = pollMs;
          }, `poll interval set to ${pollMs} ms`);
          continue;
        }

        if (choice === "Set long-run threshold") {
          const current = readEffective()?.longRunMs ?? DEFAULT_LONG_RUN_MS;
          const input = await ctx.ui.input(
            `Long-run threshold in ms (blank keeps current: ${current})`,
            String(current)
          );
          if (!isCommandSessionCurrent()) return;
          if (input === undefined) continue;
          if (String(input).trim() === "") {
            notifyCommand(ctx, "[deltachat-bridge] long-run threshold unchanged", "info");
            continue;
          }
          const longRunMs = parsePositiveInt(String(input).trim());
          if (longRunMs === undefined) {
            notifyCommand(
              ctx,
              `[deltachat-bridge] invalid long-run threshold (expected a positive integer up to ${Number.MAX_SAFE_INTEGER})`,
              "error"
            );
            continue;
          }
          await commit((model) => {
            deleteKeys(model, ["long_run_ms", "longRunMs"]);
            model.long_run_ms = longRunMs;
          }, `long-run threshold set to ${longRunMs} ms`);
          continue;
        }
      }
    },
  });
}
