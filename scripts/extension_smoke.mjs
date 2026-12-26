#!/usr/bin/env node
// Isolated smoke test for extensions/deltachat-bridge.ts.
// Runs a fake control API and a fake pi API, no real Delta Chat or model needed.

import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { spawnSync } from "node:child_process";

const TOKEN = "smoke-secret-token";
const CHAT_ID = 42;

const state = {
  epoch: "epoch-1",
  messages: [],
  failInbox: false,
  inboxRequests: [],
  inboxQueries: [],
  sends: [],
  registrations: [],
  unregistrations: [],
  forceNullChatId: false,
  addressChatId: null,
  inboxDelayMs: 0,
  inFlightInbox: 0,
  registerDelayMs: 0,
  inFlightRegister: 0,
  sessionCreations: [],
  failSessions: false,
  failSessionsWithToken: false,
  sessionJoinQr: null,
  sessionDelayMs: 0,
  inFlightSessions: 0,
  nextGroupChatId: 555,
  lastGroupChatId: null,
  prunedChatIds: new Set(),
  sendDelayMs: 0,
  inFlightSend: 0,
  sendResponses: 0,
  failUnregister: false,
  failUnregisterStatus: 500,
  failUnregisterError: "unregister boom",
  unregisterDelayMs: 0,
  acceptedTokens: new Set([TOKEN]),
  registrationTokens: [],
  unregistrationTokens: [],
  inboxAuthTokens: [],
  requests: [],
};

const server = http.createServer((req, res) => {
  const url = new URL(req.url, "http://127.0.0.1");
  state.requests.push({ method: req.method, path: url.pathname });
  const authHeader = req.headers.authorization;
  const authorized =
    typeof authHeader === "string" &&
    authHeader.startsWith("Bearer ") &&
    state.acceptedTokens.has(authHeader.slice(7));

  if (url.pathname === "/inbox" && req.method === "GET") {
    state.inboxAuthTokens.push(
      typeof authHeader === "string" && authHeader.startsWith("Bearer ")
        ? authHeader.slice(7)
        : undefined
    );
    state.inboxRequests.push(Number(url.searchParams.get("after")));
    state.inboxQueries.push({
      chat_id: url.searchParams.get("chat_id"),
      address: url.searchParams.get("address"),
      after: url.searchParams.get("after"),
    });
    if (!authorized) {
      res.writeHead(401, { "content-type": "application/json" });
      res.end(JSON.stringify({ ok: false, error: "unauthorized" }));
      return;
    }
    if (state.failInbox) {
      res.writeHead(500, { "content-type": "application/json" });
      res.end(JSON.stringify({ ok: false, error: "boom" }));
      return;
    }
    const respondInbox = () => {
      const after = Number(url.searchParams.get("after") ?? "0");
      const chatIdParam = url.searchParams.get("chat_id");
      const addressParam = url.searchParams.get("address");
      const chatId = state.forceNullChatId
        ? null
        : addressParam !== null
          ? state.addressChatId
          : Number(chatIdParam);
      const messages = state.messages.filter((m) => m.seq > after);
      const payload = { chat_id: chatId, epoch: state.epoch, messages };
      // Deliberately also mark address-form responses pruned when a
      // pruned id is configured: the real bridge only marks the
      // chat_id form, but emitting it here proves the extension
      // ignores `pruned` for address targets (T4) rather than the
      // fake simply never sending it.
      const resolvedPruned =
        (chatIdParam !== null && state.prunedChatIds.has(Number(chatIdParam))) ||
        (addressParam !== null && chatId !== null && state.prunedChatIds.has(Number(chatId))) ||
        (addressParam !== null && state.prunedChatIds.size > 0);
      if (resolvedPruned) {
        payload.pruned = true;
      }
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify(payload));
    };
    if (state.inboxDelayMs > 0) {
      state.inFlightInbox += 1;
      setTimeout(() => {
        state.inFlightInbox -= 1;
        respondInbox();
      }, state.inboxDelayMs);
    } else {
      respondInbox();
    }
    return;
  }

  if (
    (url.pathname === "/inbox/register" || url.pathname === "/inbox/unregister") &&
    req.method === "POST"
  ) {
    let body = "";
    req.on("data", (chunk) => (body += chunk));
    req.on("end", () => {
      if (!authorized) {
        res.writeHead(401, { "content-type": "application/json" });
        res.end(JSON.stringify({ ok: false, error: "unauthorized" }));
        return;
      }
      const payload = JSON.parse(body);
      const respond = () => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ ok: true, ...payload }));
      };
      if (url.pathname === "/inbox/register") {
        state.registrationTokens.push(
          typeof authHeader === "string" && authHeader.startsWith("Bearer ")
            ? authHeader.slice(7)
            : undefined
        );
        state.registrations.push(payload);
        if (state.registerDelayMs > 0) {
          state.inFlightRegister += 1;
          setTimeout(() => {
            state.inFlightRegister -= 1;
            respond();
          }, state.registerDelayMs);
        } else {
          respond();
        }
      } else {
        state.unregistrationTokens.push(
          typeof authHeader === "string" && authHeader.startsWith("Bearer ")
            ? authHeader.slice(7)
            : undefined
        );
        state.unregistrations.push(payload);
        if (state.failUnregister) {
          res.writeHead(state.failUnregisterStatus, {
            "content-type": "application/json",
          });
          res.end(JSON.stringify({ ok: false, error: state.failUnregisterError }));
          return;
        }
        if (state.unregisterDelayMs > 0) {
          setTimeout(respond, state.unregisterDelayMs);
        } else {
          respond();
        }
      }
    });
    return;
  }

  if (url.pathname === "/sessions" && req.method === "POST") {
    let body = "";
    req.on("data", (chunk) => (body += chunk));
    req.on("end", () => {
      let payload = {};
      try { payload = JSON.parse(body || "{}"); } catch { payload = {}; }
      state.sessionCreations.push({ payload, authorized });
      const respond = () => {
        if (!authorized) {
          res.writeHead(401, { "content-type": "application/json" });
          res.end(JSON.stringify({ ok: false, error: "unauthorized" }));
          return;
        }
        if (state.failSessionsWithToken) {
          // Error detail deliberately echoes the token: the extension
          // must redact it (*** ) in the deduped failure log.
          res.writeHead(500, { "content-type": "application/json" });
          res.end(JSON.stringify({ ok: false, error: `boom ${TOKEN} boom` }));
          return;
        }
        if (state.failSessions) {
          res.writeHead(500, { "content-type": "application/json" });
          res.end(JSON.stringify({ ok: false, error: "boom" }));
          return;
        }
        const chatId = state.nextGroupChatId++;
        state.lastGroupChatId = chatId;
        res.writeHead(200, { "content-type": "application/json" });
        res.end(
          JSON.stringify({
            ok: true,
            chat_id: chatId,
            name: payload.name ?? "pi",
            ...(typeof state.sessionJoinQr === "string" && state.sessionJoinQr !== ""
              ? { join_qr: state.sessionJoinQr }
              : {}),
          })
        );
      };
      if (state.sessionDelayMs > 0) {
        state.inFlightSessions += 1;
        setTimeout(() => { state.inFlightSessions -= 1; respond(); }, state.sessionDelayMs);
      } else {
        respond();
      }
    });
    return;
  }

  if (url.pathname === "/send" && req.method === "POST") {
    let body = "";
    req.on("data", (chunk) => (body += chunk));
    req.on("end", () => {
      if (!authorized) {
        res.writeHead(401, { "content-type": "application/json" });
        res.end(JSON.stringify({ ok: false, error: "unauthorized" }));
        return;
      }
      const payload = JSON.parse(body);
      state.sends.push({ payload, authorized });
      const respond = () => {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(
          JSON.stringify({
            ok: true,
            chat_id: payload.chat_id ?? state.addressChatId ?? null,
            message_id: state.sends.length,
          })
        );
        state.sendResponses += 1;
      };
      if (state.sendDelayMs > 0) {
        state.inFlightSend += 1;
        setTimeout(() => {
          state.inFlightSend -= 1;
          respond();
        }, state.sendDelayMs);
      } else {
        respond();
      }
    });
    return;
  }

  res.writeHead(404, { "content-type": "application/json" });
  res.end(JSON.stringify({ ok: false, error: "not found" }));
});

function listen() {
  return new Promise((resolve) => {
    server.listen(0, "127.0.0.1", () => resolve(server.address().port));
  });
}

function waitFor(check, label, timeout = 3000) {
  const start = Date.now();
  return new Promise((resolve, reject) => {
    const tick = () => {
      try {
        const value = check();
        if (value) return resolve(value);
      } catch (error) {
        return reject(error);
      }
      if (Date.now() - start > timeout) {
        return reject(new Error(`timeout waiting for ${label}`));
      }
      setTimeout(tick, 15);
    };
    tick();
  });
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const allUiNotificationMessages = [];

function notificationMessages(fake) {
  return fake.notifications.map((n) => n.message);
}

function createFakePi(ctxOpts = {}) {
  const handlers = new Map();
  const commands = new Map();
  const injections = [];
  const notifications = [];
  const injectionStarts = [];
  let failInjectionOnce = false;
  let injectionDelayMs = 0;
  let uiResponder = null;
  const sessionCtx = {
    sessionId: "smoke-session-1",
    sessionName: undefined,
    cwd: "/tmp/smoke-project",
    mode: "tui",
    ...ctxOpts,
  };

  const makeCtx = () => {
    const hasUI = sessionCtx.hasUI !== false;
    return {
      hasUI,
      mode: sessionCtx.mode,
      cwd: sessionCtx.cwd,
      ui: hasUI
        ? {
            notify(message, kind) {
              if (sessionCtx.notifyThrows) throw new Error("ui notify boom");
              notifications.push({ message, kind });
              allUiNotificationMessages.push(message);
            },
            async select(title, options) {
              if (typeof uiResponder !== "function") return undefined;
              return uiResponder({ kind: "select", title, options });
            },
            async input(title, placeholder) {
              if (typeof uiResponder !== "function") return undefined;
              return uiResponder({ kind: "input", title, placeholder });
            },
          }
        : {},
      sessionManager: {
        getSessionId: () => sessionCtx.sessionId,
        getSessionName: () => sessionCtx.sessionName,
        getCwd: () => sessionCtx.cwd,
      },
    };
  };

  const pi = {
    on(event, handler) {
      handlers.set(event, handler);
    },
    registerCommand(name, options) {
      commands.set(name, options);
    },
    async sendUserMessage(text, options) {
      if (failInjectionOnce) {
        failInjectionOnce = false;
        throw new Error("inject boom");
      }
      injectionStarts.push({ text, options });
      if (injectionDelayMs > 0) await sleep(injectionDelayMs);
      injections.push({ text, options });
    },
  };

  const emit = async (event, payload, ctxOverride) => {
    const handler = handlers.get(event);
    if (handler) await handler(payload, ctxOverride || makeCtx());
  };

  return {
    pi,
    commands,
    injections,
    notifications,
    injectionStarts,
    emit,
    makeCtx,
    setSessionContext(patch) { Object.assign(sessionCtx, patch); },
    setUiResponder(fn) { uiResponder = fn; },
    async runCommand(name, args = "", ctxOverride) {
      const command = commands.get(name);
      assert.ok(command, `command /${name} must be registered`);
      return await command.handler(args, ctxOverride || makeCtx());
    },
    failNextInjection() {
      failInjectionOnce = true;
    },
    setInjectionDelayMs(ms) {
      injectionDelayMs = ms;
    },
  };
}

const TARGET_ENV_NAMES = [
  "DELTACHAT_BRIDGE_CHAT_ID",
  "PI_DC_BRIDGE_CHAT_ID",
  "DELTACHAT_BRIDGE_CHAT_ADDRESS",
  "PI_DC_BRIDGE_CHAT_ADDRESS",
  "PI_DC_BRIDGE_URL",
  "PI_DC_BRIDGE_TOKEN",
  "PI_DC_BRIDGE_POLL_MS",
  "PI_DC_BRIDGE_NOTIFY",
  "PI_DC_BRIDGE_LONG_RUN_MS",
  "PI_DC_BRIDGE_CONFIG",
  "DELTACHAT_BRIDGE_STATE",
  "PI_DC_BRIDGE_STATE",
  "DELTACHAT_BRIDGE_GROUP_NAME",
  "PI_DC_BRIDGE_GROUP_NAME",
  "DELTACHAT_BRIDGE_LAZY_GROUP",
  "PI_DC_BRIDGE_LAZY_GROUP",
  "DELTACHAT_BRIDGE_ENABLED",
  "PI_DC_BRIDGE_ENABLED",
];

const cleanupDirs = [];
function freshHomeDir(label) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), `deltachat-bridge-smoke-home-${label}-`));
  cleanupDirs.push(dir);
  return dir;
}

let statePathCounter = 0;
let currentStatePath = null;
const createdStatePaths = [];

function freshStatePath(label = "missing") {
  const p = path.join(
    os.tmpdir(),
    `deltachat-bridge-smoke-state-${process.pid}-${++statePathCounter}-${label}.json`
  );
  createdStatePaths.push(p);
  return p;
}

function deleteStateFile(p) {
  if (!p) return;
  try {
    fs.unlinkSync(p);
  } catch {
    // ignore missing/already-cleaned files
  }
  try {
    fs.rmSync(`${p}.lock`, { recursive: true, force: true });
  } catch {
    // ignore missing/already-cleaned lock dirs
  }
  try {
    const dir = path.dirname(p);
    const base = path.basename(p);
    for (const name of fs.readdirSync(dir)) {
      if (
        name.startsWith(`${base}.tmp-`) ||
        name.startsWith(`${base}.lock`)
      ) {
        try {
          fs.rmSync(path.join(dir, name), { recursive: true, force: true });
        } catch {
          // ignore
        }
      }
    }
  } catch {
    // ignore
  }
}

// Create a directory lock at `${statePath}.lock` with an owner file
// (`nonce pid timestamp`), mirroring the extension lock protocol.
function writeLockDir(statePath, { pid, nonce = "foreignnonce", timestamp = Date.now(), emptyOwner = false, ageMs = 0 } = {}) {
  const lockPath = `${statePath}.lock`;
  fs.rmSync(lockPath, { recursive: true, force: true });
  fs.mkdirSync(lockPath, { mode: 0o700 });
  if (!emptyOwner) {
    fs.writeFileSync(path.join(lockPath, "owner"), `${nonce} ${pid} ${timestamp}\n`, { mode: 0o600 });
  }
  if (ageMs > 0) {
    const when = new Date(Date.now() - ageMs);
    try { fs.utimesSync(path.join(lockPath, "owner"), when, when); } catch { /* no owner */ }
    fs.utimesSync(lockPath, when, when);
  }
  return lockPath;
}

function deadPid() {
  const child = spawnSync(process.execPath, ["-e", ""], { stdio: "ignore" });
  assert.ok(Number.isInteger(child.pid) && child.pid > 0, "spawnSync must report a pid");
  return child.pid;
}

// Expected v3 key for a raw id whose sanitization alters it:
// sanitized prefix (<=51 chars) + "-" + sha256(raw) hex slice(0,12).
function hashedSessionKey(raw, sanitizedPrefix) {
  const hash = crypto.createHash("sha256").update(raw).digest("hex").slice(0, 12);
  return `${sanitizedPrefix.slice(0, 51)}-${hash}`;
}


function assertNoLockOrTmpLeftovers(statePath, label = "state") {
  assert.equal(fs.existsSync(`${statePath}.lock`), false, `${label}: no leftover lock dir`);
  const dir = path.dirname(statePath);
  const base = path.basename(statePath);
  const names = fs.readdirSync(dir);
  assert.ok(
    !names.some((n) => n.startsWith(`${base}.tmp-`)),
    `${label}: no leftover temp state file`
  );
  assert.ok(
    !names.some((n) => n.startsWith(`${base}.lock.`)),
    `${label}: no leftover stale lock dir`
  );
}

function readStateJson(statePath) {
  return JSON.parse(fs.readFileSync(statePath, "utf8"));
}

function writeStateFile(content) {
  const p = freshStatePath("written");
  fs.writeFileSync(p, typeof content === "string" ? content : JSON.stringify(content));
  return p;
}

function setEnv(baseUrl, overrides = {}) {
  for (const key of TARGET_ENV_NAMES) delete process.env[key];
  process.env.DELTACHAT_BRIDGE_URL = baseUrl;
  process.env.DELTACHAT_BRIDGE_TOKEN = TOKEN;
  process.env.DELTACHAT_BRIDGE_POLL_MS = "25";
  process.env.DELTACHAT_BRIDGE_CONFIG =
    overrides.configPath ||
    path.join(os.tmpdir(), `deltachat-bridge-smoke-missing-${process.pid}.json`);
  // Per-scenario isolated state file (missing by default) so scenarios do
  // not inherit each other's cursors; reload scenarios pass the same
  // statePath for both instances explicitly.
  currentStatePath = overrides.statePath || freshStatePath();
  if (overrides.statePathEnv) {
    process.env[overrides.statePathEnv] = currentStatePath;
  } else {
    process.env.DELTACHAT_BRIDGE_STATE = currentStatePath;
  }

  if (overrides.chatAddress !== undefined) {
    process.env[overrides.chatAddressEnv || "DELTACHAT_BRIDGE_CHAT_ADDRESS"] =
      overrides.chatAddress;
  }
  if (overrides.chatId !== undefined) {
    if (overrides.chatId !== null) {
      process.env[overrides.chatIdEnv || "DELTACHAT_BRIDGE_CHAT_ID"] = String(overrides.chatId);
    }
  } else if (overrides.chatAddress === undefined) {
    process.env.DELTACHAT_BRIDGE_CHAT_ID = String(CHAT_ID);
  }

  for (const key of ["DELTACHAT_BRIDGE_NOTIFY", "DELTACHAT_BRIDGE_LONG_RUN_MS"]) {
    delete process.env[key];
  }

  if (overrides.groupName !== undefined) {
    process.env[overrides.groupNameEnv || "DELTACHAT_BRIDGE_GROUP_NAME"] = overrides.groupName;
  }
  if (overrides.lazyGroup !== undefined) {
    process.env[overrides.lazyGroupEnv || "DELTACHAT_BRIDGE_LAZY_GROUP"] = overrides.lazyGroup;
  }
  if (overrides.notify !== undefined) {
    process.env.DELTACHAT_BRIDGE_NOTIFY = overrides.notify;
  }
  if (overrides.longRunMs !== undefined) {
    process.env.DELTACHAT_BRIDGE_LONG_RUN_MS = String(overrides.longRunMs);
  }
}

function resetServer(epoch, messages = [], opts = {}) {
  // Clear any leftover atomic-write temp siblings for the current state
  // file; the state file itself is isolated per setEnv (fresh path) or
  // intentionally shared (reload scenarios), so it is not deleted here.
  if (currentStatePath) {
    try {
      const dir = path.dirname(currentStatePath);
      const base = path.basename(currentStatePath);
      for (const name of fs.readdirSync(dir)) {
        if (name.startsWith(`${base}.tmp-`)) {
          try { fs.unlinkSync(path.join(dir, name)); } catch { /* ignore */ }
        }
      }
    } catch { /* ignore */ }
  }
  state.epoch = epoch;
  state.messages = messages;
  state.failInbox = false;
  state.inboxRequests.length = 0;
  state.inboxQueries.length = 0;
  state.sends.length = 0;
  state.registrations.length = 0;
  state.unregistrations.length = 0;
  state.forceNullChatId = false;
  state.addressChatId = null;
  state.inboxDelayMs = 0;
  state.inFlightInbox = 0;
  state.registerDelayMs = 0;
  state.inFlightRegister = 0;
  state.sessionCreations.length = 0;
  state.requests.length = 0;
  state.failSessions = false;
  state.failSessionsWithToken = false;
  state.sessionJoinQr = null;
  state.sessionDelayMs = 0;
  state.inFlightSessions = 0;
  state.lastGroupChatId = null;
  state.prunedChatIds = new Set();
  state.acceptedTokens = new Set([TOKEN]);
  state.sendDelayMs = 0;
  state.inFlightSend = 0;
  state.sendResponses = 0;
  state.failUnregister = false;
  state.failUnregisterStatus = 500;
  state.failUnregisterError = "unregister boom";
  state.unregisterDelayMs = 0;
  state.registrationTokens.length = 0;
  state.unregistrationTokens.length = 0;
  state.inboxAuthTokens.length = 0;
  // Group chat ids keep incrementing across resets so distinct pi sessions
  // provably get distinct groups; pass { resetGroupChatId: true } only when
  // a scenario explicitly wants the counter back to its initial value.
  if (opts.resetGroupChatId) state.nextGroupChatId = 555;
}

let configCounter = 0;
function writeConfigFile(obj) {
  const p = path.join(
    os.tmpdir(),
    `deltachat-bridge-smoke-config-${process.pid}-${++configCounter}.json`
  );
  fs.writeFileSync(p, JSON.stringify(obj));
  createdStatePaths.push(p);
  return p;
}

async function exerciseReload(mod, baseUrl, { statePath, firstWait, setupSecond, secondWait, secondLabel = "reload second run" } = {}) {
  const sp = statePath || freshStatePath("reload");
  setEnv(baseUrl, { statePath: sp });
  const first = createFakePi();
  mod.default(first.pi);
  await first.emit("session_start");
  if (firstWait) {
    await waitFor(() => firstWait(first), "reload first run");
  } else {
    await waitFor(() => first.injections.length >= 1, "reload first injection");
  }
  await first.emit("session_shutdown", {});
  if (setupSecond) await setupSecond();
  const reqMark = state.inboxRequests.length;
  const qMark = state.inboxQueries.length;
  setEnv(baseUrl, { statePath: sp });
  const second = createFakePi();
  mod.default(second.pi);
  await second.emit("session_start");
  if (secondWait) {
    await waitFor(() => secondWait(second, state.inboxQueries.slice(qMark)), secondLabel);
  }
  return {
    statePath: sp,
    first,
    second,
    secondQueries: state.inboxQueries.slice(qMark).map((q) => ({ ...q })),
    secondRequests: state.inboxRequests.slice(reqMark),
  };
}

async function exerciseTarget(mod, baseUrl, { label, envOverrides = {}, epoch, forceNullChatId = false, text, sessionContext, prunedChatIds = [] }) {
  const question = text || `${label} question`;
  const reply = `${label} reply`;
  setEnv(baseUrl, envOverrides);
  resetServer(epoch, [{ seq: 1, msg_id: 401, text: question, sender: "alice@example.org" }]);
  for (const id of prunedChatIds) state.prunedChatIds.add(id);
  state.forceNullChatId = forceNullChatId;
  const fake = createFakePi(sessionContext);
  mod.default(fake.pi);
  await fake.emit("session_start");
  await waitFor(() => fake.injections.some((i) => i.text === question), `${label} injection`);
  const queries = state.inboxQueries.map((q) => ({ ...q }));
  await fake.emit("agent_start");
  await fake.emit("message_end", {
    message: { role: "assistant", content: [{ type: "text", text: reply }] },
  });
  await fake.emit("agent_settled", {});
  await waitFor(() => state.sends.length === 1, `${label} reply send`);
  const sends = state.sends.map((s) => ({ payload: { ...s.payload }, authorized: s.authorized }));
  const registrations = state.registrations.map((r) => ({ ...r }));
  await fake.emit("session_shutdown", {});
  const unregistrations = state.unregistrations.map((r) => ({ ...r }));
  return { fake, queries, sends, registrations, unregistrations, reply, statePath: currentStatePath };
}

async function main() {
  const port = await listen();
  const baseUrl = `http://127.0.0.1:${port}`;

  const stderrLines = [];
  const originalStderrWrite = process.stderr.write.bind(process.stderr);
  process.stderr.write = (chunk) => {
    stderrLines.push(String(chunk));
    return true;
  };

  try {
    const extensionUrl = pathToFileURL(
      path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../extensions/deltachat-bridge.ts")
    ).href;

    const mod = await import(extensionUrl);
    assert.equal(typeof mod.default, "function");

    // ---------------------------------------------------------------------
    // Scenario A: default `low` level, inbox polling, retries, epoch, outage
    // ---------------------------------------------------------------------
    setEnv(baseUrl, { longRunMs: 120 });
    resetServer("epoch-1", [
      { seq: 1, msg_id: 101, text: "first from dc", sender: "alice@example.org" },
      { seq: 2, msg_id: 102, text: "second from dc", sender: "alice@example.org" },
    ]);

    const a = createFakePi();
    mod.default(a.pi);

    // Incoming inbox messages are injected in order with steer delivery.
    await a.emit("session_start");
    await waitFor(() => a.injections.length === 2, "initial inbox injection");

    assert.deepEqual(
      a.injections.map((i) => i.text),
      ["first from dc", "second from dc"]
    );
    assert.deepEqual(a.injections[0].options, { deliverAs: "steer" });
    assert.deepEqual(a.injections[1].options, { deliverAs: "steer" });
    assert.deepEqual(state.registrations, [{ chat_id: CHAT_ID }]);
    assert.ok(state.inboxRequests.includes(0));
    await waitFor(() => state.inboxRequests.includes(2), "after cursor advance");
    await sleep(90);
    assert.equal(a.injections.length, 2, "polling must be idempotent");

    // Failed injection does not advance `after`; the message is retried.
    state.messages.push({ seq: 3, msg_id: 103, text: "retry me", sender: "alice@example.org" });
    a.failNextInjection();
    await waitFor(() => a.injections.some((i) => i.text === "retry me"), "retried injection");
    await waitFor(
      () => notificationMessages(a).some((line) => line.includes("inject failed")),
      "UI injection failure"
    );
    assert.ok(
      !stderrLines.some((line) => line.includes("inject failed")),
      "TUI diagnostics must not be written to stderr"
    );
    assert.equal(a.injections.filter((i) => i.text === "retry me").length, 1);
    await waitFor(() => state.inboxRequests.includes(3), "cursor after retry");

    // Delta Chat-originated run is answered even when short under `low`.
    await a.emit("agent_start");
    await a.emit("message_end", {
      message: {
        role: "assistant",
        content: [
          { type: "thinking", thinking: "hidden" },
          { type: "text", text: "reply from assistant" },
        ],
      },
    });
    await a.emit("agent_settled", {});
    await waitFor(() => state.sends.length === 1, "assistant reply send");

    assert.equal(state.sends[0].payload.chat_id, CHAT_ID);
    assert.equal(state.sends[0].payload.text, "reply from assistant");
    assert.equal(state.sends[0].authorized, true);

    // One settle produces one send; empty text is skipped.
    await a.emit("agent_settled", {});
    await a.emit("message_end", { message: { role: "assistant", content: [] } });
    await a.emit("agent_settled", {});
    await sleep(90);
    assert.equal(state.sends.length, 1, "settle without new text must not resend");

    // Terminal short run is suppressed under `low`.
    await a.emit("agent_start");
    await a.emit("message_end", {
      message: { role: "assistant", content: [{ type: "text", text: "short terminal reply" }] },
    });
    await a.emit("agent_settled", {});
    await sleep(90);
    assert.equal(state.sends.length, 1, "short terminal run must not notify in low");

    // Terminal long run notifies under `low`.
    await a.emit("agent_start");
    await sleep(150);
    await a.emit("message_end", {
      message: { role: "assistant", content: [{ type: "text", text: "long terminal reply" }] },
    });
    await a.emit("agent_settled", {});
    await waitFor(() => state.sends.length === 2, "long terminal reply send");
    assert.equal(state.sends[1].payload.text, "long terminal reply");

    // Epoch change resets the cursor and injects messages from the new epoch.
    state.epoch = "epoch-2";
    state.messages = [
      { seq: 1, msg_id: 201, text: "after bridge restart", sender: "alice@example.org" },
    ];
    await waitFor(
      () => a.injections.some((i) => i.text === "after bridge restart"),
      "post-epoch reset injection"
    );
    assert.ok(state.inboxRequests.filter((n) => n === 0).length >= 2);
    assert.equal(state.registrations.length, 2, "epoch change must re-register target");
    assert.deepEqual(state.registrations[1], { chat_id: CHAT_ID });

    // Bridge outage is reported once per outage through pi's UI, without
    // secrets or stderr writes, and polling recovers.
    const pollFailureLines = () =>
      notificationMessages(a).filter((line) => line.includes("inbox poll failed"));
    state.failInbox = true;
    await waitFor(() => pollFailureLines().length >= 1, "UI outage failure");
    await sleep(120);
    assert.equal(pollFailureLines().length, 1, "repeated poll failures must be logged once");
    assert.ok(
      !stderrLines.some((line) => line.includes("inbox poll failed")),
      "TUI outage diagnostics must not be written to stderr"
    );

    state.failInbox = false;
    state.messages.push({
      seq: 2,
      msg_id: 202,
      text: "bridge back",
      sender: "alice@example.org",
    });
    await waitFor(
      () => a.injections.some((i) => i.text === "bridge back"),
      "recovery after outage"
    );

    // A later outage logs again after recovery reset the dedupe.
    state.failInbox = true;
    await waitFor(() => pollFailureLines().length === 2, "second outage failure log");
    state.failInbox = false;
    await sleep(40);

    await a.emit("session_shutdown", {});
    assert.deepEqual(state.unregistrations, [{ chat_id: CHAT_ID }]);

    // ---------------------------------------------------------------------
    // Scenario B: `high` notifies on short terminal runs too
    // ---------------------------------------------------------------------
    setEnv(baseUrl, { notify: "high", longRunMs: 5000 });
    resetServer("epoch-high");
    const b = createFakePi();
    mod.default(b.pi);

    await b.emit("session_start");
    await sleep(50);

    await b.emit("agent_start");
    await b.emit("message_end", {
      message: { role: "assistant", content: [{ type: "text", text: "high terminal reply" }] },
    });
    await b.emit("agent_settled", {});
    await waitFor(() => state.sends.length === 1, "high terminal reply send");
    assert.equal(state.sends[0].payload.text, "high terminal reply");
    await b.emit("session_shutdown", {});

    // ---------------------------------------------------------------------
    // Scenario C: `none` skips terminal notifications but answers Delta Chat
    // ---------------------------------------------------------------------
    setEnv(baseUrl, { notify: "none", longRunMs: 10 });
    resetServer("epoch-none", [
      { seq: 1, msg_id: 301, text: "none dc question", sender: "alice@example.org" },
    ]);
    const c = createFakePi();
    mod.default(c.pi);

    await c.emit("session_start");
    await waitFor(
      () => c.injections.some((i) => i.text === "none dc question"),
      "none mode inbox injection"
    );

    await c.emit("agent_start");
    await c.emit("message_end", {
      message: { role: "assistant", content: [{ type: "text", text: "none dc answer" }] },
    });
    await c.emit("agent_settled", {});
    await waitFor(() => state.sends.length === 1, "none mode dc reply send");
    assert.equal(state.sends[0].payload.text, "none dc answer");

    await c.emit("agent_start");
    await sleep(30);
    await c.emit("message_end", {
      message: { role: "assistant", content: [{ type: "text", text: "none terminal long" }] },
    });
    await c.emit("agent_settled", {});
    await sleep(90);
    assert.equal(state.sends.length, 1, "none must not notify terminal runs");
    await c.emit("session_shutdown", {});

    // ---------------------------------------------------------------------
    // Scenario D: address-targeted polling/sending (env), null chat_id accepted
    // ---------------------------------------------------------------------
    {
      const r = await exerciseTarget(mod, baseUrl, {
        label: "address env",
        epoch: "epoch-addr-env",
        forceNullChatId: true,
        envOverrides: { chatId: null, chatAddress: "Alice@Example.ORG" },
      });
      assert.ok(r.queries.length >= 1);
      assert.equal(r.queries[0].address, "alice@example.org");
      assert.equal(r.queries[0].chat_id, null);
      assert.deepEqual(r.registrations, [{ address: "alice@example.org" }]);
      assert.deepEqual(r.unregistrations, [{ address: "alice@example.org" }]);
      assert.equal(r.sends[0].payload.address, "alice@example.org");
      assert.equal(r.sends[0].payload.chat_id, undefined);
      assert.equal(r.sends[0].payload.text, r.reply);
      assert.equal(r.sends[0].authorized, true);
    }

    // Within env, address wins over chat_id when both are set.
    {
      const r = await exerciseTarget(mod, baseUrl, {
        label: "address wins in env",
        epoch: "epoch-addr-both-env",
        envOverrides: { chatId: 99, chatAddress: "Both@Example.Org" },
      });
      assert.equal(r.queries[0].address, "both@example.org");
      assert.equal(r.queries[0].chat_id, null);
      assert.equal(r.sends[0].payload.address, "both@example.org");
      assert.equal(r.sends[0].payload.chat_id, undefined);
    }

    // PI_DC_BRIDGE_CHAT_ADDRESS alias.
    {
      const r = await exerciseTarget(mod, baseUrl, {
        label: "address alias env",
        epoch: "epoch-addr-alias",
        envOverrides: {
          chatId: null,
          chatAddress: "Alias@Example.Org",
          chatAddressEnv: "PI_DC_BRIDGE_CHAT_ADDRESS",
        },
      });
      assert.equal(r.queries[0].address, "alias@example.org");
      assert.equal(r.sends[0].payload.address, "alias@example.org");
    }

    // File address keys: address, chat_address, chatAddress.
    for (const [key, expected] of [
      ["address", "bob@example.org"],
      ["chat_address", "carol@example.org"],
      ["chatAddress", "dan@example.org"],
    ]) {
      const cfgPath = writeConfigFile({
        url: baseUrl,
        token: TOKEN,
        poll_ms: 25,
        [key]: expected.toUpperCase(),
      });
      const r = await exerciseTarget(mod, baseUrl, {
        label: `file ${key}`,
        epoch: `epoch-file-${key}`,
        envOverrides: { chatId: null, configPath: cfgPath },
      });
      assert.equal(r.queries[0].address, expected, `file key ${key}`);
      assert.equal(r.sends[0].payload.address, expected);
      assert.equal(r.sends[0].payload.chat_id, undefined);
    }

    // Within file, address wins over chat_id.
    {
      const cfgPath = writeConfigFile({
        url: baseUrl,
        token: TOKEN,
        poll_ms: 25,
        address: "FileBoth@Example.Org",
        chat_id: 77,
      });
      const r = await exerciseTarget(mod, baseUrl, {
        label: "address wins in file",
        epoch: "epoch-file-both",
        envOverrides: { chatId: null, configPath: cfgPath },
      });
      assert.equal(r.queries[0].address, "fileboth@example.org");
      assert.equal(r.sends[0].payload.chat_id, undefined);
    }

    // Mixed precedence: env chat_id beats file address (env over file source).
    {
      const cfgPath = writeConfigFile({
        url: baseUrl,
        token: TOKEN,
        poll_ms: 25,
        address: "fileonly@example.org",
      });
      const r = await exerciseTarget(mod, baseUrl, {
        label: "env chat_id over file address",
        epoch: "epoch-mixed1",
        envOverrides: { chatId: CHAT_ID, configPath: cfgPath },
      });
      assert.equal(r.queries[0].chat_id, String(CHAT_ID));
      assert.equal(r.queries[0].address, null);
      assert.equal(r.sends[0].payload.chat_id, CHAT_ID);
      assert.equal(r.sends[0].payload.address, undefined);
    }

    // Mixed precedence: env address beats file chat_id.
    {
      const cfgPath = writeConfigFile({
        url: baseUrl,
        token: TOKEN,
        poll_ms: 25,
        chat_id: 77,
      });
      const r = await exerciseTarget(mod, baseUrl, {
        label: "env address over file chat_id",
        epoch: "epoch-mixed2",
        envOverrides: { chatId: null, chatAddress: "EnvWins@Example.Org", configPath: cfgPath },
      });
      assert.equal(r.queries[0].address, "envwins@example.org");
      assert.equal(r.sends[0].payload.address, "envwins@example.org");
    }

    // Chat-ID fallback still works when no address is configured anywhere.
    {
      const r = await exerciseTarget(mod, baseUrl, {
        label: "chat id fallback",
        epoch: "epoch-fallback",
        envOverrides: { chatId: CHAT_ID },
      });
      assert.equal(r.queries[0].chat_id, String(CHAT_ID));
      assert.equal(r.queries[0].address, null);
      assert.equal(r.sends[0].payload.chat_id, CHAT_ID);
    }

    // ---------------------------------------------------------------------
    // Scenario E: shutdown race - in-flight poll must not inject/register
    // ---------------------------------------------------------------------
    {
      setEnv(baseUrl);
      resetServer("epoch-shutdown-race", [
        { seq: 1, msg_id: 900, text: "initial race message", sender: "alice@example.org" },
      ]);
      const e = createFakePi();
      mod.default(e.pi);
      await e.emit("session_start");
      await waitFor(
        () => e.injections.some((i) => i.text === "initial race message"),
        "shutdown race initial injection"
      );
      await waitFor(() => state.registrations.length >= 1, "shutdown race initial registration");

      state.inboxDelayMs = 250;
      state.epoch = "epoch-shutdown-race-2";
      state.messages = [
        { seq: 1, msg_id: 901, text: "should not inject after shutdown", sender: "alice@example.org" },
      ];
      await waitFor(() => state.inFlightInbox >= 1, "delayed inbox in flight");

      await e.emit("session_shutdown", {});
      const registrationsAfterShutdown = state.registrations.length;
      const sendsAfterShutdown = state.sends.length;
      await sleep(450);

      assert.ok(
        !e.injections.some((i) => i.text === "should not inject after shutdown"),
        "in-flight poll must not inject after shutdown"
      );
      assert.equal(
        state.registrations.length,
        registrationsAfterShutdown,
        "in-flight poll must not re-register after shutdown"
      );

      await e.emit("agent_start");
      await e.emit("message_end", {
        message: { role: "assistant", content: [{ type: "text", text: "after shutdown reply" }] },
      });
      await e.emit("agent_settled", {});
      await sleep(90);
      assert.equal(state.sends.length, sendsAfterShutdown, "agent_settled after shutdown must not send");
      state.inboxDelayMs = 0;
    }

    // ---------------------------------------------------------------------
    // Scenario F: shutdown during injection must not cause reinjection
    // ---------------------------------------------------------------------
    {
      setEnv(baseUrl);
      resetServer("epoch-shutdown-inject", [
        { seq: 1, msg_id: 1001, text: "inject during shutdown", sender: "alice@example.org" },
      ]);
      const f = createFakePi();
      f.setInjectionDelayMs(300);
      mod.default(f.pi);
      await f.emit("session_start");
      await waitFor(
        () => f.injectionStarts.some((i) => i.text === "inject during shutdown"),
        "injection started"
      );
      await f.emit("session_shutdown", {});
      await waitFor(() => f.injections.length === 1, "injection completed");
      await sleep(60);
      f.setInjectionDelayMs(0);
      await f.emit("session_start");
      await sleep(180);
      assert.equal(
        f.injections.length,
        1,
        "message injected during shutdown must not be reinjected after restart"
      );
      await f.emit("session_shutdown", {});
    }

    // ---------------------------------------------------------------------
    // Scenario G: registration completing after shutdown is unregistered
    // ---------------------------------------------------------------------
    {
      setEnv(baseUrl);
      resetServer("epoch-register-race");
      state.registerDelayMs = 300;
      const g = createFakePi();
      mod.default(g.pi);
      await g.emit("session_start");
      await waitFor(() => state.inFlightRegister >= 1, "register in flight");
      await g.emit("session_shutdown", {});
      await waitFor(
        () => state.unregistrations.length >= 2,
        "cleanup unregister after in-flight register"
      );
      assert.deepEqual(state.registrations, [{ chat_id: CHAT_ID }]);
      assert.deepEqual(state.unregistrations, [{ chat_id: CHAT_ID }, { chat_id: CHAT_ID }]);
      state.registerDelayMs = 0;
    }

    // ---------------------------------------------------------------------
    // Scenario H: cursor persistence across extension reloads
    // ---------------------------------------------------------------------
    {
      const key = `chat_id:${CHAT_ID}`;

      // (a) Same-epoch reload: first poll carries the persisted `after`
      // and already-seen messages are not reinjected.
      resetServer("epoch-reload", [
        { seq: 1, msg_id: 1101, text: "reload first", sender: "alice@example.org" },
        { seq: 2, msg_id: 1102, text: "reload second", sender: "alice@example.org" },
      ]);
      const r = await exerciseReload(mod, baseUrl, {
        firstWait: (f) => f.injections.length === 2 && state.inboxRequests.includes(2),
        secondWait: (_f, queries) => queries.length >= 2,
      });
      await sleep(120);
      assert.equal(r.second.injections.length, 0, "same-epoch reload must not reinject");
      assert.equal(r.secondQueries[0].after, "2", "reload must resume saved after cursor");
      assert.ok(!r.secondRequests.includes(0), "reload must not refetch from 0");
      const mode = fs.statSync(r.statePath).mode & 0o777;
      assert.equal(mode, 0o600, "state file mode must be 0600");
      const content = fs.readFileSync(r.statePath, "utf8");
      assert.ok(!content.includes(TOKEN), "state file must not contain the token");
      const parsedReload = JSON.parse(content);
      assert.equal(parsedReload.version, 3);
      assert.deepEqual(parsedReload.sessions["smoke-session-1"].targets, {
        [key]: { epoch: "epoch-reload", after: 2 },
      });
      assert.ok(
        Number.isInteger(parsedReload.sessions["smoke-session-1"].updated_at) &&
          parsedReload.sessions["smoke-session-1"].updated_at > 0,
        "saved session entry must carry a numeric updated_at stamp"
      );
      assertNoLockOrTmpLeftovers(r.statePath, "reload state");
      assert.ok(
        !fs.readdirSync(path.dirname(r.statePath)).some((n) => n.startsWith(`${path.basename(r.statePath)}.tmp-`)),
        "no leftover temp state file"
      );
      await r.second.emit("session_shutdown", {});

      // (b) Epoch change while away: cursor resets to 0 (refetch) and
      // new-epoch messages are injected.
      resetServer("epoch-reload-old", [
        { seq: 1, msg_id: 1201, text: "old epoch message", sender: "alice@example.org" },
      ]);
      const r2 = await exerciseReload(mod, baseUrl, {
        firstWait: (f) => f.injections.length === 1 && state.inboxRequests.includes(1),
        setupSecond: () => {
          state.epoch = "epoch-reload-new";
          state.messages = [
            { seq: 1, msg_id: 1202, text: "new epoch after reload", sender: "alice@example.org" },
          ];
        },
        secondWait: (f) => f.injections.some((i) => i.text === "new epoch after reload"),
        secondLabel: "new epoch reload injection",
      });
      assert.deepEqual(r2.second.injections.map((i) => i.text), ["new epoch after reload"]);
      assert.ok(r2.secondRequests.includes(0), "epoch change must refetch from 0");
      const saved2 = JSON.parse(fs.readFileSync(r2.statePath, "utf8"));
      assert.equal(saved2.version, 3);
      assert.deepEqual(saved2.sessions["smoke-session-1"].targets[key], { epoch: "epoch-reload-new", after: 1 });
      await r2.second.emit("session_shutdown", {});

      // (c) Malformed/legacy state is ignored safely and polling starts at 0.
      const malformedCases = [
        ["not json", "{not json"],
        ["array top level", []],
        ["targets array", { version: 1, targets: [] }],
        ["negative after", { version: 1, targets: { [key]: { epoch: "epoch-reload-bad", after: -1 } } }],
        ["fractional after", { version: 1, targets: { [key]: { epoch: "epoch-reload-bad", after: 1.5 } } }],
        ["non-numeric after", { version: 1, targets: { [key]: { epoch: "epoch-reload-bad", after: "nope" } } }],
        ["empty epoch", { version: 1, targets: { [key]: { epoch: "", after: 5 } } }],
        ["numeric epoch", { version: 1, targets: { [key]: { epoch: 7, after: 5 } } }],
        ["entry not object", { version: 1, targets: { [key]: 42 } }],
        ["wrong version", { version: 99, targets: { [key]: { epoch: "epoch-reload-bad", after: 5 } } }],
        ["v3 sessions array", { version: 3, sessions: [] }],
        ["v3 bad entry", { version: 3, sessions: { "smoke-session-1": { targets: { [key]: { epoch: "epoch-reload-bad", after: -1 } } } } }],
        ["v3 entry not object", { version: 3, sessions: { "smoke-session-1": 42 } }],
      ];
      for (const [label, stateContent] of malformedCases) {
        const sp = writeStateFile(stateContent);
        setEnv(baseUrl, { statePath: sp });
        resetServer("epoch-reload-bad", [
          { seq: 1, msg_id: 1301, text: `bad state ${label}`, sender: "alice@example.org" },
        ]);
        const fake = createFakePi();
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injections.some((i) => i.text === `bad state ${label}`),
          `malformed state (${label}) fallback injection`
        );
        assert.equal(state.inboxQueries[0].after, "0", `malformed state (${label}) must start at 0`);
        await fake.emit("session_shutdown", {});
      }

      // `after: 0` is a valid saved cursor.
      {
        const sp = writeStateFile({ version: 1, targets: { [key]: { epoch: "epoch-reload-zero", after: 0 } } });
        setEnv(baseUrl, { statePath: sp });
        resetServer("epoch-reload-zero", [
          { seq: 1, msg_id: 1401, text: "zero cursor message", sender: "alice@example.org" },
        ]);
        const fake = createFakePi();
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => fake.injections.some((i) => i.text === "zero cursor message"), "zero cursor injection");
        assert.equal(state.inboxQueries[0].after, "0");
        await fake.emit("session_shutdown", {});
      }

      // An entry carrying a `token` field: token is ignored (never read,
      // logged, or rewritten) while the valid cursor still resumes.
      {
        const stateToken = "state-file-token-must-not-leak";
        const sp = writeStateFile({
          version: 1,
          targets: { [key]: { epoch: "epoch-reload-tok", after: 1, token: stateToken } },
        });
        setEnv(baseUrl, { statePath: sp });
        resetServer("epoch-reload-tok", [
          { seq: 1, msg_id: 1501, text: "already seen", sender: "alice@example.org" },
          { seq: 2, msg_id: 1502, text: "after saved cursor", sender: "alice@example.org" },
        ]);
        const fake = createFakePi();
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => fake.injections.some((i) => i.text === "after saved cursor"), "token-state resume injection");
        await sleep(60);
        assert.deepEqual(fake.injections.map((i) => i.text), ["after saved cursor"]);
        assert.equal(state.inboxQueries[0].after, "1");
        await fake.emit("session_shutdown", {});
        const rewritten = fs.readFileSync(sp, "utf8");
        assert.ok(!rewritten.includes(stateToken), "state token must not be rewritten");
        assert.ok(!rewritten.includes(TOKEN), "state file must not contain the bridge token");
        assert.equal(fs.statSync(sp).mode & 0o777, 0o600);
        assert.ok(stderrLines.every((line) => !line.includes(stateToken)), "stderr must not contain state token");
      }

      // PI_DC_BRIDGE_STATE alias resolves the same state file.
      {
        const sp = writeStateFile({ version: 1, targets: { [key]: { epoch: "epoch-reload-alias", after: 1 } } });
        setEnv(baseUrl, { statePath: sp, statePathEnv: "PI_DC_BRIDGE_STATE" });
        resetServer("epoch-reload-alias", [
          { seq: 2, msg_id: 1601, text: "alias resumed message", sender: "alice@example.org" },
        ]);
        const fake = createFakePi();
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => fake.injections.some((i) => i.text === "alias resumed message"), "state alias injection");
        assert.equal(state.inboxQueries[0].after, "1");
        await fake.emit("session_shutdown", {});
      }
    }

    // ---------------------------------------------------------------------
    // Scenario I: group auto-provisioning, reuse, precedence, failure/shutdown
    // ---------------------------------------------------------------------
    {
      const attemptName = async (label, { envOverrides = {}, sessionContext } = {}) => {
        setEnv(baseUrl, { chatId: null, lazyGroup: "0", ...envOverrides });
        resetServer(`epoch-group-${label}`, []);
        const fake = createFakePi(sessionContext);
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => state.sessionCreations.length === 1, `${label} provisioning`);
        const payload = { ...state.sessionCreations[0].payload };
        const authorized = state.sessionCreations[0].authorized;
        await fake.emit("session_shutdown", {});
        return { payload, authorized };
      };

      // session name wins over cwd
      {
        const r = await attemptName("sessname", {
          sessionContext: { sessionId: "grp-1", sessionName: "My Session", cwd: "/tmp/other-proj" },
        });
        assert.deepEqual(r.payload, { name: "My Session" });
        assert.equal(r.authorized, true);
      }
      // cwd basename fallback
      {
        const r = await attemptName("cwd", {
          sessionContext: { sessionId: "grp-2", cwd: "/tmp/myproj" },
        });
        assert.deepEqual(r.payload, { name: "myproj" });
      }
      // "pi" fallback
      {
        const r = await attemptName("pi", {
          sessionContext: { sessionId: "grp-3", cwd: "/" },
        });
        assert.deepEqual(r.payload, { name: "pi" });
      }
      // env override wins over session name (also PI_ alias)
      {
        const r = await attemptName("envname", {
          envOverrides: { groupName: " Env Name ", groupNameEnv: "PI_DC_BRIDGE_GROUP_NAME" },
          sessionContext: { sessionId: "grp-4", sessionName: "Session Name", cwd: "/tmp/x" },
        });
        assert.deepEqual(r.payload, { name: "Env Name" });
      }
      // blank env override ignored -> session name
      {
        const r = await attemptName("blankenv", {
          envOverrides: { groupName: "   " },
          sessionContext: { sessionId: "grp-4b", sessionName: "Session Name", cwd: "/tmp/x" },
        });
        assert.deepEqual(r.payload, { name: "Session Name" });
      }
      // file overrides group_name / groupName win over session name
      for (const [key2, expected] of [["group_name", "File Name"], ["groupName", "Camel Name"]]) {
        const cfgPath = writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, chatId: undefined, [key2]: expected });
        const r = await attemptName(`file-${key2}`, {
          envOverrides: { configPath: cfgPath },
          sessionContext: { sessionId: "grp-5", sessionName: "Session Name", cwd: "/tmp/x" },
        });
        assert.deepEqual(r.payload, { name: expected }, `file key ${key2}`);
      }

      // Full auto-provision flow: poll/register/send use returned chat_id;
      // state stores group + cursor, mode 0600, no token.
      {
        const sp = freshStatePath("group");
        setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "0" });
        resetServer("epoch-group-full", [
          { seq: 1, msg_id: 3001, text: "group hello", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "grp-full", sessionName: "Full Group" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => fake.injections.some((i) => i.text === "group hello"), "group injection");
        assert.equal(state.sessionCreations.length, 1);
        assert.deepEqual(state.sessionCreations[0].payload, { name: "Full Group" });
        assert.equal(state.sessionCreations[0].authorized, true);
        const createdChatId = state.lastGroupChatId;
        assert.ok(Number.isInteger(createdChatId) && createdChatId > 0);
        assert.equal(state.inboxQueries[0].chat_id, String(createdChatId));
        assert.deepEqual(state.registrations, [{ chat_id: createdChatId }]);

        await fake.emit("agent_start");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: "group reply" }] },
        });
        await fake.emit("agent_settled", {});
        await waitFor(() => state.sends.length === 1, "group reply send");
        assert.equal(state.sends[0].payload.chat_id, createdChatId);
        assert.equal(state.sends[0].payload.text, "group reply");
        assert.ok(!("session" in state.sends[0].payload));
        await fake.emit("session_shutdown", {});
        assert.deepEqual(state.unregistrations, [{ chat_id: createdChatId }]);

        const saved = JSON.parse(fs.readFileSync(sp, "utf8"));
        assert.equal(saved.version, 3);
        assert.equal(saved.sessions["grp-full"].group.chat_id, createdChatId);
        assert.equal(saved.sessions["grp-full"].group.name, "Full Group");
        assert.equal(saved.sessions["grp-full"].group.after, 1);
        assert.equal(saved.sessions["grp-full"].targets.group.chat_id, createdChatId);
        assert.equal(saved.sessions["grp-full"].targets.group.after, 1);
        assertNoLockOrTmpLeftovers(sp, "group state");
        assert.equal(fs.statSync(sp).mode & 0o777, 0o600);
        assert.ok(!fs.readFileSync(sp, "utf8").includes(TOKEN));

        // Reload same pi session id + same state file: reuse group/cursor, no /sessions.
        state.sessionCreations.length = 0;
        state.messages = [
          { seq: 1, msg_id: 3001, text: "group hello", sender: "alice@example.org" },
          { seq: 2, msg_id: 3002, text: "group second", sender: "alice@example.org" },
        ];
        setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "0" });
        const fake2 = createFakePi({ sessionId: "grp-full", sessionName: "Full Group" });
        mod.default(fake2.pi);
        await fake2.emit("session_start");
        await waitFor(() => fake2.injections.some((i) => i.text === "group second"), "group reload injection");
        await sleep(80);
        assert.deepEqual(fake2.injections.map((i) => i.text), ["group second"]);
        assert.equal(state.sessionCreations.length, 0, "reload must reuse stored group");
        await fake2.emit("session_shutdown", {});
      }

      // Explicit target never calls POST /sessions.
      {
        const r = await exerciseTarget(mod, baseUrl, {
          label: "explicit no sessions call",
          epoch: "epoch-explicit-nosessions",
          envOverrides: { chatId: CHAT_ID },
        });
        assert.equal(r.sends[0].payload.chat_id, CHAT_ID);
        assert.equal(state.sessionCreations.length, 0);
      }

      // join_qr on creation is surfaced via ctx.ui.notify (no token, no
      // stderr write in TUI), and is not re-surfaced when the stored group
      // is reused.
      {
        const sp = freshStatePath("group-joinqr");
        setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "0" });
        resetServer("epoch-group-joinqr", [
          { seq: 1, msg_id: 3051, text: "joinqr hello", sender: "alice@example.org" },
        ]);
        state.sessionJoinQr = "delta://join/invite-code-123";
        const fake = createFakePi({ sessionId: "grp-joinqr", sessionName: "Invite Group" });
        mod.default(fake.pi);
        const stderrBefore = stderrLines.length;
        await fake.emit("session_start");
        await waitFor(() => fake.injections.some((i) => i.text === "joinqr hello"), "join_qr injection");
        await waitFor(
          () => fake.notifications.some((n) => n.message.includes("delta://join/invite-code-123")),
          "join_qr UI notification"
        );
        const notice = fake.notifications.find((n) =>
          n.message.includes("delta://join/invite-code-123")
        );
        const line = notice.message;
        assert.ok(line.includes("Invite Group"), "invite notification includes group name");
        assert.ok(
          line.includes(String(state.lastGroupChatId)),
          "invite notification includes chat_id"
        );
        assert.ok(!line.includes(TOKEN), "invite notification must not leak token");
        assert.ok(
          !stderrLines.slice(stderrBefore).some((l) => l.includes("delta://join/invite-code-123")),
          "invite must not be written to stderr in TUI"
        );
        assert.ok(!fs.readFileSync(sp, "utf8").includes(TOKEN));
        await fake.emit("session_shutdown", {});

        // Reload reuses the stored group: no /sessions call, no re-surface.
        state.sessionCreations.length = 0;
        state.messages = [
          { seq: 1, msg_id: 3051, text: "joinqr hello", sender: "alice@example.org" },
          { seq: 2, msg_id: 3052, text: "joinqr second", sender: "alice@example.org" },
        ];
        setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "0" });
        const fake2 = createFakePi({ sessionId: "grp-joinqr", sessionName: "Invite Group" });
        mod.default(fake2.pi);
        const before2 = stderrLines.length;
        await fake2.emit("session_start");
        await waitFor(() => fake2.injections.some((i) => i.text === "joinqr second"), "join_qr reload injection");
        await sleep(80);
        assert.equal(state.sessionCreations.length, 0, "reload must reuse stored group");
        assert.ok(
          !stderrLines.slice(before2).some((l) => l.includes("delta://join/invite-code-123")),
          "invite must not be re-surfaced on reuse"
        );
        assert.ok(
          !notificationMessages(fake2).some((l) => l.includes("delta://join/invite-code-123")),
          "invite must not be re-surfaced via UI on reuse"
        );
        assert.equal(fake2.notifications.length, 0, "no notify on reuse");
        await fake2.emit("session_shutdown", {});
      }

      // Provisioning failure: logged (redacted), no poll of undefined target, retries.
      {
        const sp = freshStatePath("group-fail");
        setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "0" });
        resetServer("epoch-group-fail", [
          { seq: 1, msg_id: 3101, text: "after provision", sender: "alice@example.org" },
        ]);
        state.failSessions = true;
        const fake = createFakePi({ sessionId: "grp-fail", sessionName: "Fail Group" });
        mod.default(fake.pi);
        const stderrBefore = stderrLines.length;
        await fake.emit("session_start");
        await waitFor(
          () => notificationMessages(fake).some((l) => l.includes("create session group failed")),
          "provisioning failure UI notification"
        );
        assert.ok(
          !stderrLines.slice(stderrBefore).some((l) => l.includes("create session group failed")),
          "provisioning failure must not be written to stderr in TUI"
        );
        await sleep(90);
        assert.equal(state.inboxQueries.length, 0, "must not poll an undefined target");
        state.failSessions = false;
        await waitFor(() => fake.injections.some((i) => i.text === "after provision"), "provision retry injection");
        assert.ok(state.sessionCreations.length >= 2, "provisioning must retry on later ticks");
        await fake.emit("session_shutdown", {});
      }

      // Shutdown during provisioning: group not used/registered after response.
      {
        const sp = freshStatePath("group-shutdown");
        setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "0" });
        resetServer("epoch-group-shutdown", []);
        state.sessionDelayMs = 300;
        const fake = createFakePi({ sessionId: "grp-shutdown", sessionName: "Slow Group" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => state.inFlightSessions >= 1, "provisioning in flight");
        await fake.emit("session_shutdown", {});
        await waitFor(
          () => state.unregistrations.length >= 1,
          "unregister orphaned group created during shutdown"
        );
        await sleep(60);
        state.sessionDelayMs = 0;
        assert.equal(state.inboxQueries.length, 0, "shutdown during provisioning must not poll");
        assert.equal(state.registrations.length, 0, "shutdown during provisioning must not register");
        assert.deepEqual(state.unregistrations, [
          { chat_id: state.lastGroupChatId },
        ]);
        assert.ok(
          Number.isInteger(state.lastGroupChatId) && state.lastGroupChatId > 0,
          "server must have created a group chat id during shutdown race"
        );
        assert.equal(fs.existsSync(sp), false, "no state file for orphaned group");
      }
    }

    // ---------------------------------------------------------------------
    // Scenario I2: present-but-invalid explicit target disables polling
    // (no group provisioning, no /send), unlike an omitted target
    // ---------------------------------------------------------------------
    {
      const runInvalid = async (label, envOverrides) => {
        setEnv(baseUrl, envOverrides);
        resetServer(`epoch-invalid-${label}`, [
          { seq: 1, msg_id: 3151, text: "must not inject", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: `invalid-${label}`, sessionName: "Invalid" });
        mod.default(fake.pi);
        const stderrBefore = stderrLines.length;
        await fake.emit("session_start");
        await sleep(130);
        assert.equal(state.sessionCreations.length, 0, `${label}: must not call POST /sessions`);
        assert.equal(state.inboxQueries.length, 0, `${label}: polling must be disabled`);
        assert.ok(
          notificationMessages(fake).some((l) => l.includes("invalid explicit bridge target")),
          `${label}: clear UI warning required`
        );
        assert.ok(
          !stderrLines.slice(stderrBefore).some((l) => l.includes("invalid explicit bridge target")),
          `${label}: warning must not be written to stderr in TUI`
        );
        await fake.emit("agent_start");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: "must not send" }] },
        });
        await fake.emit("agent_settled", {});
        await sleep(60);
        assert.equal(state.sends.length, 0, `${label}: must not send`);
        assert.equal(fake.injections.length, 0, `${label}: must not inject`);
        await fake.emit("session_shutdown", {});
      };

      await runInvalid("env-abc", { chatId: "abc" });
      await runInvalid("env-zero", { chatId: 0 });
      await runInvalid("env-address", { chatId: null, chatAddress: "not-an-address" });
      await runInvalid("file-chat-abc", {
        chatId: null,
        configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, chat_id: "abc" }),
      });
      await runInvalid("file-chat-zero", {
        chatId: null,
        configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, chat_id: 0 }),
      });
      await runInvalid("file-address", {
        chatId: null,
        configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, address: "nope" }),
      });
    }

    // ---------------------------------------------------------------------
    // Scenario I3: lazy group provisioning (default-on): idle poll, first-
    // notify provisioning, failure dedupe/retry, shutdown/reload races,
    // stored-group reuse, config parsing/precedence, lazy default
    // ---------------------------------------------------------------------
    {
      const lazyNotify = async (fake, text) => {
        await fake.emit("agent_start");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text }] },
        });
        await fake.emit("agent_settled", {});
      };

      // Classify lazy vs eager by whether the first polls provision.
      const classifyLazy = async (label, envOverrides = {}) => {
        const sp = freshStatePath(`lazy-classify-${label}`);
        setEnv(baseUrl, { chatId: null, statePath: sp, ...envOverrides });
        resetServer(`epoch-lazy-classify-${label}`, []);
        const fake = createFakePi({ sessionId: `lazy-classify-${label}`, sessionName: "Lazy Classify" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        // Eager sessions provision on the first poll tick: wait for that
        // instead of a fixed sleep. Lazy sessions reach the timeout with
        // zero creations (several poll intervals have elapsed by then).
        try {
          await waitFor(() => state.sessionCreations.length >= 1, `classify ${label} provisioning`, 180);
        } catch { /* lazy: no provisioning within the window */ }
        const creations = state.sessionCreations.length;
        const warnings = notificationMessages(fake).filter((l) => l.includes("invalid lazy group setting"));
        await fake.emit("session_shutdown", {});
        assert.ok(warnings.every((l) => !l.includes(TOKEN)), `${label}: lazy warning must not leak token`);
        return { lazy: creations === 0, creations, warnings, statePath: sp };
      };

      for (const v of ["1", "true", " YES ", "On"]) {
        const r = await classifyLazy(`truthy-${v.trim().toLowerCase()}`, { lazyGroup: v, notify: "high" });
        assert.equal(r.lazy, true, `truthy env ${JSON.stringify(v)} must enable lazy`);
        assert.equal(r.warnings.length, 0);
        assert.equal(fs.existsSync(r.statePath), false, "lazy idle must not write state");
      }
      {
        const r = await classifyLazy("alias", { lazyGroup: "1", lazyGroupEnv: "PI_DC_BRIDGE_LAZY_GROUP", notify: "high" });
        assert.equal(r.lazy, true, "PI_DC_BRIDGE_LAZY_GROUP alias must enable lazy");
      }
      for (const v of ["0", "false", "no", "off"]) {
        const r = await classifyLazy(`falsy-${v}`, { lazyGroup: v, notify: "high" });
        assert.equal(r.creations, 1, `falsy env ${v} must opt back into eager provisioning`);
        assert.equal(r.warnings.length, 0);
      }
      for (const key of ["lazy_group", "lazyGroup"]) {
        const r = await classifyLazy(`file-${key}`, {
          notify: "high",
          configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, [key]: true }),
        });
        assert.equal(r.lazy, true, `file ${key}: true must enable lazy`);
      }
      {
        const r = await classifyLazy("env0-filetrue", {
          lazyGroup: "0",
          notify: "high",
          configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, lazy_group: true }),
        });
        assert.equal(r.creations, 1, "env 0 must win over file lazy_group:true (eager)");
      }
      {
        const r = await classifyLazy("env1-filefalse", {
          lazyGroup: "1",
          notify: "high",
          configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, lazy_group: false }),
        });
        assert.equal(r.lazy, true, "env 1 must win over file lazy_group:false (lazy)");
      }
      {
        const r = await classifyLazy("envinvalid-filetrue", {
          lazyGroup: "maybe",
          notify: "high",
          configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, lazy_group: true }),
        });
        assert.equal(r.creations, 1, "invalid env must disable lazy and not fall through to file");
        assert.ok(r.warnings.length >= 1, "invalid env lazy value must be logged");
      }
      {
        const r = await classifyLazy("fileinvalid", {
          notify: "high",
          configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, lazy_group: "maybe" }),
        });
        assert.equal(r.creations, 1, "invalid file lazy_group must disable lazy (eager)");
        assert.ok(r.warnings.length >= 1, "invalid file lazy value must be logged");
      }
      {
        const r = await classifyLazy("fileblank", {
          notify: "high",
          configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, lazy_group: "   " }),
        });
        assert.equal(r.lazy, true, "blank file lazy_group is absent -> lazy default");
        assert.equal(r.creations, 0, "blank file lazy_group is absent -> lazy default");
        assert.equal(r.warnings.length, 0, "blank file lazy_group must not log invalid warning");
      }
      {
        for (const key of ["lazy_group", "lazyGroup"]) {
          const r = await classifyLazy(`filefalsy-${key}`, {
            notify: "high",
            configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, [key]: false }),
          });
          assert.equal(r.creations, 1, `file ${key}: false must opt back into eager provisioning`);
          assert.equal(r.warnings.length, 0, `file ${key}: false is valid falsy, no warning`);
        }
        const rt = await classifyLazy("filestrtruthy", {
          notify: "high",
          configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, lazy_group: " YES " }),
        });
        assert.equal(rt.lazy, true, "file lazy_group: ' YES ' (string truthy) must enable lazy");
        assert.equal(rt.warnings.length, 0);
        const rf = await classifyLazy("filestrfalsy", {
          notify: "high",
          configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, lazyGroup: "off" }),
        });
        assert.equal(rf.creations, 1, "file lazyGroup: 'off' (string falsy) must opt back into eager provisioning");
        assert.equal(rf.warnings.length, 0);
      }
      {
        const r = await classifyLazy("fileblank-lazygrouptrue", {
          notify: "high",
          configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, lazy_group: " ", lazyGroup: true }),
        });
        assert.equal(r.lazy, true, "blank file lazy_group must fall through to lazyGroup:true");
        assert.equal(r.warnings.length, 0, "blank first alias must not warn");
        const rn = await classifyLazy("filenull-lazygrouptrue", {
          notify: "high",
          configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, lazy_group: null, lazyGroup: true }),
        });
        assert.equal(rn.lazy, true, "null file lazy_group must fall through to lazyGroup:true");
        assert.equal(rn.warnings.length, 0, "null first alias must not warn");
        const rn2 = await classifyLazy("filenullonly", {
          notify: "high",
          configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, lazy_group: null }),
        });
        assert.equal(rn2.lazy, true, "null-only file lazy_group is absent -> lazy default");
        assert.equal(rn2.creations, 0, "null-only file lazy_group is absent -> lazy default");
        assert.equal(rn2.warnings.length, 0, "null file lazy_group is absent, no warning");
        const rnum = await classifyLazy("filenumeric", {
          notify: "high",
          configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, lazy_group: 1 }),
        });
        assert.equal(rnum.creations, 1, "numeric file lazy_group is invalid and must disable lazy (eager)");
        assert.ok(rnum.warnings.length >= 1, "numeric file lazy_group must be logged as invalid");
        const rnum2 = await classifyLazy("filenumeric-lazygrouptrue", {
          notify: "high",
          configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, lazy_group: 1, lazyGroup: true }),
        });
        assert.equal(rnum2.creations, 1, "invalid first present file alias must win over lazyGroup:true (eager)");
        assert.ok(rnum2.warnings.length >= 1);
      }
      {
        const r = await classifyLazy("envblank-filetrue", {
          lazyGroup: "   ",
          notify: "high",
          configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, lazy_group: true }),
        });
        assert.equal(r.lazy, true, "blank env lazy value must fall through to file lazy_group:true");
        assert.equal(r.warnings.length, 0, "blank env lazy value must not warn");
        const rt = await classifyLazy("envinvalidtoken", {
          lazyGroup: `maybe-${TOKEN}`,
          notify: "high",
          configPath: writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25, lazy_group: true }),
        });
        assert.equal(rt.creations, 1, "invalid env value containing token must disable lazy (eager)");
        assert.ok(rt.warnings.length >= 1, "invalid token-bearing env value must be logged");
        assert.ok(rt.warnings.every((l) => !l.includes(TOKEN)), "invalid-lazy warning must not echo the raw token-bearing value");
      }
      {
        const r = await classifyLazy("default", { notify: "high" });
        assert.equal(r.lazy, true, "default (no env/file) must be lazy");
      }

      // Lazy poll idling + first-notify provisioning/send/invite/persist/reuse.
      const lazyStatePath = freshStatePath("lazy-first");
      let lazyChatId;
      {
        setEnv(baseUrl, { chatId: null, statePath: lazyStatePath, notify: "high" });
        resetServer("epoch-lazy-first", [
          { seq: 1, msg_id: 3601, text: "lazy hello", sender: "alice@example.org" },
        ]);
        state.sessionJoinQr = "delta://join/lazy-code";
        const fake = createFakePi({ sessionId: "lazy-first", sessionName: "Lazy Group" });
        mod.default(fake.pi);
        const stderrBefore = stderrLines.length;
        await fake.emit("session_start");
        await sleep(130);
        assert.equal(state.sessionCreations.length, 0, "lazy idle: no POST /sessions");
        assert.equal(state.inboxRequests.length, 0, "lazy idle: no GET /inbox");
        assert.equal(state.inboxQueries.length, 0, "lazy idle: no inbox queries");
        assert.equal(state.registrations.length, 0, "lazy idle: no registration");
        assert.ok(
          !notificationMessages(fake).some((l) => l.includes("failed")) &&
            !stderrLines.slice(stderrBefore).some((l) => l.includes("failed")),
          "lazy idle: no failure logs"
        );
        assert.equal(fs.existsSync(lazyStatePath), false, "lazy idle: no state file");

        await lazyNotify(fake, "lazy reply");
        await waitFor(() => state.sends.length === 1, "lazy first-notify send");
        assert.equal(state.sessionCreations.length, 1);
        assert.deepEqual(state.sessionCreations[0].payload, { name: "Lazy Group" });
        assert.equal(state.sessionCreations[0].authorized, true);
        lazyChatId = state.lastGroupChatId;
        assert.ok(Number.isInteger(lazyChatId) && lazyChatId > 0);
        assert.equal(state.sends[0].payload.chat_id, lazyChatId);
        assert.equal(state.sends[0].payload.text, "lazy reply");
        assert.ok(
          fake.notifications.some(
            (n) =>
              n.message.includes("delta://join/lazy-code") &&
              n.message.includes("Lazy Group") &&
              !n.message.includes(TOKEN)
          ),
          "lazy invite surfaced via ui.notify without token"
        );
        assert.ok(
          !stderrLines.slice(stderrBefore).some((l) => l.includes("delta://join/lazy-code")),
          "lazy invite must not be written to stderr in TUI"
        );
        const saved = readStateJson(lazyStatePath);
        assert.equal(saved.version, 3);
        assert.equal(saved.sessions["lazy-first"].group.chat_id, lazyChatId);
        assert.equal(saved.sessions["lazy-first"].group.name, "Lazy Group");
        assert.equal(saved.sessions["lazy-first"].targets.group.chat_id, lazyChatId);
        assert.equal(fs.statSync(lazyStatePath).mode & 0o777, 0o600);
        assert.ok(!fs.readFileSync(lazyStatePath, "utf8").includes(TOKEN));
        assertNoLockOrTmpLeftovers(lazyStatePath, "lazy first state");

        // Polls now use the provisioned group, register, and inject.
        await waitFor(() => fake.injections.some((i) => i.text === "lazy hello"), "lazy poll injection after provisioning");
        assert.ok(state.inboxQueries.some((q) => q.chat_id === String(lazyChatId)), "poll must use created chat_id");
        assert.ok(state.registrations.some((r) => r.chat_id === lazyChatId), "registration must use created chat_id");
        state.messages.push({ seq: 2, msg_id: 3602, text: "lazy second", sender: "alice@example.org" });
        await waitFor(() => fake.injections.some((i) => i.text === "lazy second"), "lazy second injection");

        await lazyNotify(fake, "lazy reply 2");
        await waitFor(() => state.sends.length === 2, "lazy second send");
        assert.equal(state.sessionCreations.length, 1, "second notify must reuse stored group");
        assert.equal(state.sends[1].payload.chat_id, lazyChatId);
        await fake.emit("session_shutdown", {});
      }

      // Stored-group reuse with lazy enabled (second fake, same state/session id).
      {
        state.sessionCreations.length = 0;
        state.sends.length = 0;
        state.messages.push({ seq: 3, msg_id: 3603, text: "lazy third", sender: "alice@example.org" });
        setEnv(baseUrl, { chatId: null, statePath: lazyStatePath, lazyGroup: "1", notify: "high" });
        const fake = createFakePi({ sessionId: "lazy-first", sessionName: "Lazy Group" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => fake.injections.some((i) => i.text === "lazy third"), "lazy reuse injection");
        await sleep(80);
        assert.equal(state.sessionCreations.length, 0, "lazy reuse: no POST /sessions");
        assert.ok(state.inboxQueries.some((q) => q.chat_id === String(lazyChatId)), "lazy reuse: poll uses stored chat id");
        assert.ok(
          !notificationMessages(fake).some((l) => l.includes("delta://join/lazy-code")),
          "lazy reuse: invite not re-surfaced"
        );
        await lazyNotify(fake, "lazy reply 3");
        await waitFor(() => state.sends.length === 1, "lazy reuse send");
        assert.equal(state.sends[0].payload.chat_id, lazyChatId);
        await fake.emit("session_shutdown", {});
      }

      // External (Delta Chat-originated) run with lazy + stored group and
      // notify=none: always answered, and reuses the stored group.
      {
        state.sessionCreations.length = 0;
        state.sends.length = 0;
        state.messages.push({ seq: 4, msg_id: 3604, text: "lazy external question", sender: "alice@example.org" });
        setEnv(baseUrl, { chatId: null, statePath: lazyStatePath, lazyGroup: "1", notify: "none" });
        const fake = createFakePi({ sessionId: "lazy-first", sessionName: "Lazy Group" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => fake.injections.some((i) => i.text === "lazy external question"), "lazy external injection");
        await lazyNotify(fake, "lazy external reply");
        await waitFor(() => state.sends.length === 1, "lazy external send despite notify=none");
        assert.equal(state.sends[0].payload.chat_id, lazyChatId);
        assert.equal(state.sessionCreations.length, 0, "external lazy run must reuse stored group");
        await fake.emit("session_shutdown", {});
      }

      // Notify gating: notify=none must not provision in lazy mode.
      {
        const sp = freshStatePath("lazy-none");
        setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "1", notify: "none" });
        resetServer("epoch-lazy-none", []);
        const fake = createFakePi({ sessionId: "lazy-none", sessionName: "Lazy None" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await sleep(80);
        await lazyNotify(fake, "must not provision");
        await sleep(80);
        assert.equal(state.sessionCreations.length, 0, "notify=none must not provision lazy group");
        assert.equal(state.sends.length, 0);
        await fake.emit("session_shutdown", {});
      }

      // Notify gating, low level: a short terminal run must not
      // provision; a long terminal run (past longRunMs) must.
      {
        const sp = freshStatePath("lazy-low-short");
        setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "1", notify: "low", longRunMs: 60000 });
        resetServer("epoch-lazy-low-short", []);
        const fake = createFakePi({ sessionId: "lazy-low-short", sessionName: "Lazy Low Short" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await lazyNotify(fake, "short run must not provision");
        await sleep(80);
        assert.equal(state.sessionCreations.length, 0, "notify=low short run must not provision lazy group");
        assert.equal(state.sends.length, 0);
        await fake.emit("session_shutdown", {});
      }
      {
        const sp = freshStatePath("lazy-low-long");
        setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "1", notify: "low", longRunMs: 50 });
        resetServer("epoch-lazy-low-long", []);
        const fake = createFakePi({ sessionId: "lazy-low-long", sessionName: "Lazy Low Long" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await fake.emit("agent_start");
        await fake.emit("message_end", { message: { role: "assistant", content: [{ type: "text", text: "long run reply" }] } });
        await sleep(90);
        await fake.emit("agent_settled", {});
        await waitFor(() => state.sends.length === 1, "lazy low long-run send");
        assert.equal(state.sessionCreations.length, 1, "notify=low long run must provision lazy group");
        assert.equal(state.sends[0].payload.chat_id, state.lastGroupChatId);
        assert.ok(fs.existsSync(sp), "lazy low long-run provisioning must persist group");
        await fake.emit("session_shutdown", {});
      }

      // Provisioning failure: skip send (that notification's text is
      // discarded, like a failed /send), dedupe the log, redact any
      // token echoed in the server error detail, retry provisioning
      // on later notifications.
      {
        const sp = freshStatePath("lazy-fail");
        setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "1", notify: "high" });
        resetServer("epoch-lazy-fail", []);
        state.failSessionsWithToken = true;
        const fake = createFakePi({ sessionId: "lazy-fail", sessionName: "Lazy Fail" });
        mod.default(fake.pi);
        const failLines = () =>
          notificationMessages(fake).filter((l) => l.includes("create session group failed"));
        await fake.emit("session_start");
        await sleep(80);
        assert.equal(state.sessionCreations.length, 0, "lazy fail: idle before first notify");
        await lazyNotify(fake, "dropped reply");
        await waitFor(() => failLines().length >= 1, "lazy provisioning failure log");
        await sleep(80);
        assert.equal(state.sends.length, 0, "failed lazy provisioning must skip send");
        assert.equal(fs.existsSync(sp), false, "failed lazy provisioning must not write state");
        assert.equal(failLines().length, 1);
        assert.ok(failLines().every((l) => !l.includes(TOKEN)), "provisioning failure log must redact token echoed by the server");
        assert.ok(failLines().some((l) => l.includes("***")), "provisioning failure log must show the redaction marker for the echoed token");
        const creationsBeforeRetry = state.sessionCreations.length;
        await lazyNotify(fake, "dropped reply 2");
        await waitFor(() => state.sessionCreations.length > creationsBeforeRetry, "lazy retry provisioning attempt");
        await sleep(40);
        assert.equal(state.sends.length, 0, "repeated failure still skips send");
        assert.equal(failLines().length, 1, "identical provisioning failures must be deduped");
        assert.ok(failLines().every((l) => !l.includes(TOKEN)), "deduped provisioning failure log must stay redacted");
        assert.ok(state.sessionCreations.length >= 2, "later notify must retry provisioning");
        state.failSessionsWithToken = false;
        await lazyNotify(fake, "recovered reply");
        await waitFor(() => state.sends.length === 1, "lazy recovery send");
        assert.equal(state.sends[0].payload.chat_id, state.lastGroupChatId);
        assert.ok(fs.existsSync(sp), "recovered lazy provisioning must persist group");
        assert.equal(readStateJson(sp).sessions["lazy-fail"].group.chat_id, state.lastGroupChatId);
        await fake.emit("session_shutdown", {});
      }

      // Concurrent notifications: two overlapping agent_settled handlers
      // while provisioning is in flight must share one POST /sessions
      // (single flight) — no duplicate group, no orphan overwrite — and
      // both replies go to that one group.
      {
        const sp = freshStatePath("lazy-concurrent");
        setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "1", notify: "high" });
        resetServer("epoch-lazy-concurrent", []);
        state.sessionDelayMs = 300;
        const fake = createFakePi({ sessionId: "lazy-concurrent", sessionName: "Lazy Concurrent" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await fake.emit("agent_start");
        await fake.emit("message_end", { message: { role: "assistant", content: [{ type: "text", text: "concurrent reply 1" }] } });
        const settled1 = fake.emit("agent_settled", {});
        await waitFor(() => state.inFlightSessions >= 1, "first concurrent provisioning in flight");
        await fake.emit("message_end", { message: { role: "assistant", content: [{ type: "text", text: "concurrent reply 2" }] } });
        const settled2 = fake.emit("agent_settled", {});
        await sleep(60);
        assert.equal(state.sessionCreations.length, 1, "concurrent ensureGroup must issue exactly one POST /sessions");
        await Promise.all([settled1, settled2]);
        state.sessionDelayMs = 0;
        await waitFor(() => state.sends.length === 2, "both concurrent replies sent");
        assert.equal(state.sessionCreations.length, 1, "concurrent provisioning must not create a second group");
        assert.equal(state.unregistrations.length, 0, "shared provisioning must not unregister any group");
        assert.ok(state.sends.every((s) => s.payload.chat_id === state.lastGroupChatId), "both replies must use the single provisioned group");
        assert.deepEqual(state.sends.map((s) => s.payload.text).sort(), ["concurrent reply 1", "concurrent reply 2"]);
        assert.equal(readStateJson(sp).sessions["lazy-concurrent"].group.chat_id, state.lastGroupChatId);
        await fake.emit("session_shutdown", {});
      }

      // Shutdown race in lazy notify provisioning: late group unregistered, no state/send.
      {
        const sp = freshStatePath("lazy-shutdown");
        setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "1", notify: "high" });
        resetServer("epoch-lazy-shutdown", []);
        state.sessionDelayMs = 300;
        const fake = createFakePi({ sessionId: "lazy-shutdown", sessionName: "Lazy Slow" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await sleep(60);
        assert.equal(state.sessionCreations.length, 0, "lazy shutdown race: idle before notify");
        await fake.emit("agent_start");
        await fake.emit("message_end", { message: { role: "assistant", content: [{ type: "text", text: "too late" }] } });
        const settled = fake.emit("agent_settled", {});
        await waitFor(() => state.inFlightSessions >= 1, "lazy provisioning in flight");
        await fake.emit("session_shutdown", {});
        await settled;
        await waitFor(() => state.unregistrations.length >= 1, "lazy orphan unregister");
        state.sessionDelayMs = 0;
        assert.deepEqual(state.unregistrations, [{ chat_id: state.lastGroupChatId }]);
        assert.equal(state.sends.length, 0, "shutdown during lazy provisioning must not send");
        assert.equal(state.registrations.length, 0);
        assert.equal(state.inboxQueries.length, 0);
        assert.equal(fs.existsSync(sp), false, "shutdown during lazy provisioning must write no state");
      }

      // Reload during in-flight lazy provisioning: old orphan unregistered,
      // new session provisions its own group on its first notify.
      {
        const sp = freshStatePath("lazy-reload-race");
        setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "1", notify: "high" });
        resetServer("epoch-lazy-reload-race", []);
        state.sessionDelayMs = 400;
        const fake = createFakePi({ sessionId: "lazy-race-old", sessionName: "Lazy Race" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await fake.emit("agent_start");
        await fake.emit("message_end", { message: { role: "assistant", content: [{ type: "text", text: "old reply" }] } });
        const settledOld = fake.emit("agent_settled", {});
        await waitFor(() => state.inFlightSessions >= 1, "old lazy provisioning in flight");
        fake.setSessionContext({ sessionId: "lazy-race-new" });
        await fake.emit("session_start");
        await fake.emit("agent_start");
        await fake.emit("message_end", { message: { role: "assistant", content: [{ type: "text", text: "new reply" }] } });
        await fake.emit("agent_settled", {});
        await settledOld;
        await waitFor(() => state.unregistrations.length >= 1, "lazy reload orphan unregister");
        state.sessionDelayMs = 0;
        assert.equal(state.sessionCreations.length, 2);
        assert.equal(state.sends.length, 1);
        assert.equal(state.sends[0].payload.text, "new reply");
        assert.equal(state.sends[0].payload.chat_id, state.lastGroupChatId);
        assert.notEqual(state.unregistrations[0].chat_id, state.lastGroupChatId);
        const saved = readStateJson(sp);
        assert.equal(saved.sessions["lazy-race-new"].group.chat_id, state.lastGroupChatId);
        assert.ok(!("lazy-race-old" in saved.sessions), "old lazy session must not be persisted");
        await fake.emit("session_shutdown", {});
      }

      // Explicit target + lazy: no provisioning, send goes to explicit chat id.
      {
        const r = await exerciseTarget(mod, baseUrl, {
          label: "lazy explicit target",
          epoch: "epoch-lazy-explicit",
          envOverrides: { chatId: CHAT_ID, lazyGroup: "1", notify: "high" },
        });
        assert.equal(r.sends[0].payload.chat_id, CHAT_ID);
        assert.equal(state.sessionCreations.length, 0, "explicit target must never call POST /sessions");
      }

      // Address target + lazy: lazy only applies in group mode, so an
      // address-targeted session polls/sends by address from the start
      // and never provisions a group.
      {
        const r = await exerciseTarget(mod, baseUrl, {
          label: "lazy address target",
          epoch: "epoch-lazy-address",
          envOverrides: { chatAddress: "alice@example.org", lazyGroup: "1", notify: "high" },
        });
        assert.equal(r.sends[0].payload.address, "alice@example.org");
        assert.equal(state.sessionCreations.length, 0, "address target + lazy must never call POST /sessions");
        assert.ok(r.queries.every((q) => q.address === "alice@example.org"), "address-target polls must use the address");
      }
    }

    // ---------------------------------------------------------------------
    // Scenario J: single default v3 state file (new id = new group, same
    // id = reuse), sanitized session keys inside `sessions`, sanitized
    // ids never create separate/traversal files
    // ---------------------------------------------------------------------
    {
      const home = freshHomeDir("groups");
      const prevHome = process.env.HOME;
      try {
        const agentDir = path.join(home, ".pi", "agent");
        const stateFile = path.join(agentDir, "deltachat-bridge-state.json");
        const runGroup = async (sessionId, epoch, label, seq = 1) => {
          setEnv(baseUrl, { chatId: null, lazyGroup: "0" });
          delete process.env.DELTACHAT_BRIDGE_STATE;
          delete process.env.PI_DC_BRIDGE_STATE;
          process.env.HOME = home;
          resetServer(epoch, [
            { seq, msg_id: 3200 + seq, text: `${label} question`, sender: "alice@example.org" },
          ]);
          const fake = createFakePi({ sessionId, sessionName: label });
          mod.default(fake.pi);
          await fake.emit("session_start");
          await waitFor(() => fake.injections.length === 1, `${label} injection`);
          const creations = state.sessionCreations.map((c) => ({ ...c.payload }));
          const chatId = Number(state.inboxQueries[0].chat_id);
          await fake.emit("session_shutdown", {});
          return { fake, creations, chatId };
        };

        const g1 = await runGroup("sess-one", "epoch-home-g1", "one");
        assert.deepEqual(g1.creations, [{ name: "one" }]);
        assert.ok(fs.existsSync(stateFile), "single default state file");
        assert.ok(Number.isInteger(g1.chatId) && g1.chatId > 0);
        let saved = readStateJson(stateFile);
        assert.equal(saved.version, 3);
        assert.equal(saved.sessions["sess-one"].group.chat_id, g1.chatId);
        assert.equal(saved.sessions["sess-one"].group.after, 1);
        assert.equal(fs.statSync(stateFile).mode & 0o777, 0o600);
        assert.ok(!fs.readFileSync(stateFile, "utf8").includes(TOKEN));
        assertNoLockOrTmpLeftovers(stateFile, "default state");
        assert.equal(
          fs.existsSync(path.join(agentDir, "deltachat-bridge-state.sess-one.json")),
          false,
          "no per-session state file"
        );

        const g2 = await runGroup("sess-two", "epoch-home-g2", "two");
        assert.deepEqual(g2.creations, [{ name: "two" }]);
        assert.ok(Number.isInteger(g2.chatId) && g2.chatId > 0);
        assert.notEqual(g2.chatId, g1.chatId, "distinct pi sessions must get distinct groups");
        saved = readStateJson(stateFile);
        assert.equal(saved.version, 3);
        assert.deepEqual(Object.keys(saved.sessions).sort(), ["sess-one", "sess-two"]);
        assert.equal(saved.sessions["sess-two"].group.chat_id, g2.chatId);
        assert.equal(
          saved.sessions["sess-one"].group.chat_id,
          g1.chatId,
          "sess-two write must not clobber sess-one entry"
        );

        // Reload with the same pi session id reuses group/cursor: no new
        // /sessions call, same chat id, next sequence injected.
        const g1again = await runGroup("sess-one", "epoch-home-g1", "one again", 2);
        assert.deepEqual(g1again.creations, [], "same session id must reuse its group");
        assert.equal(g1again.chatId, g1.chatId);
        saved = readStateJson(stateFile);
        assert.equal(saved.sessions["sess-one"].group.after, 2);
        assert.equal(saved.sessions["sess-two"].group.chat_id, g2.chatId, "reload write must not clobber sess-two");

        // Sanitized session id: traversal separators become underscores;
        // because sanitization altered the raw id, the v3 key is the
        // sanitized prefix plus a deterministic hash suffix (no
        // separate/traversal file is ever created).
        const evilRaw = "../evil/session!";
        const evilKey = hashedSessionKey(evilRaw, "_evil_session_");
        const g3 = await runGroup(evilRaw, "epoch-home-g3", "three");
        assert.equal(g3.creations.length, 1);
        assert.notEqual(g3.chatId, g1.chatId);
        assert.notEqual(g3.chatId, g2.chatId);
        saved = readStateJson(stateFile);
        assert.ok(saved.sessions[evilKey], "hashed sanitized session key in sessions map");
        assert.equal(saved.sessions[evilKey].group.chat_id, g3.chatId);
        assert.equal(
          saved.sessions["sess-one"].group.chat_id,
          g1.chatId,
          "sanitized-session write must not clobber earlier sessions"
        );
        assert.equal(
          fs.existsSync(path.join(agentDir, "deltachat-bridge-state._evil_session_.json")),
          false,
          "no separate sanitized state file"
        );
        assert.equal(
          fs.existsSync(path.join(agentDir, `deltachat-bridge-state.${evilKey}.json`)),
          false,
          "no hashed-key state file"
        );
        assert.equal(
          fs.existsSync(path.join(home, "evil", "session_.json")),
          false,
          "no traversal state file"
        );
        assertNoLockOrTmpLeftovers(stateFile, "default state after sanitized session");
      } finally {
        if (prevHome === undefined) delete process.env.HOME;
        else process.env.HOME = prevHome;
      }
    }

    // ---------------------------------------------------------------------
    // Scenario K: legacy shared v1 `deltachat-bridge-state.json` converts
    // in place to v3 for the current session (pipe suffix stripped, old
    // base rewritten not renamed, no .migrated/per-session file)
    // ---------------------------------------------------------------------
    {
      const home = freshHomeDir("legacy");
      const prevHome = process.env.HOME;
      const agentDir = path.join(home, ".pi", "agent");
      fs.mkdirSync(agentDir, { recursive: true });
      const legacyPath = path.join(agentDir, "deltachat-bridge-state.json");
      const legacyToken = "legacy-file-token-must-not-leak";
      fs.writeFileSync(
        legacyPath,
        JSON.stringify({
          version: 1,
          targets: {
            [`chat_id:${CHAT_ID}|work`]: { epoch: "epoch-legacy-migrate", after: 1, token: legacyToken },
          },
        })
      );
      try {
        setEnv(baseUrl);
        delete process.env.DELTACHAT_BRIDGE_STATE;
        delete process.env.PI_DC_BRIDGE_STATE;
        process.env.HOME = home;
        resetServer("epoch-legacy-migrate", [
          { seq: 1, msg_id: 2001, text: "already seen legacy", sender: "alice@example.org" },
          { seq: 2, msg_id: 2002, text: "new legacy message", sender: "alice@example.org" },
        ]);
        const fake = createFakePi();
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injections.some((i) => i.text === "new legacy message"),
          "legacy migration injection"
        );
        assert.equal(state.inboxQueries[0].after, "1", "legacy cursor must resume");
        await sleep(60);
        assert.deepEqual(fake.injections.map((i) => i.text), ["new legacy message"]);
        await fake.emit("session_shutdown", {});
        assert.ok(fs.existsSync(legacyPath), "legacy base file converted in place (not renamed away)");
        assert.equal(fs.existsSync(`${legacyPath}.migrated`), false, "no .migrated file");
        const converted = readStateJson(legacyPath);
        assert.equal(converted.version, 3);
        assert.deepEqual(converted.sessions["smoke-session-1"].targets, {
          [`chat_id:${CHAT_ID}`]: { epoch: "epoch-legacy-migrate", after: 2 },
        });
        assert.equal(
          fs.existsSync(path.join(agentDir, "deltachat-bridge-state.smoke-session-1.json")),
          false,
          "no per-session file created during conversion"
        );
        assert.equal(fs.statSync(legacyPath).mode & 0o777, 0o600);
        assert.ok(!fs.readFileSync(legacyPath, "utf8").includes(legacyToken), "legacy token must not be rewritten");
        assert.ok(!fs.readFileSync(legacyPath, "utf8").includes(TOKEN));
        assert.ok(stderrLines.every((line) => !line.includes(legacyToken)), "stderr must not contain legacy token");
        assertNoLockOrTmpLeftovers(legacyPath, "converted legacy state");
      } finally {
        if (prevHome === undefined) delete process.env.HOME;
        else process.env.HOME = prevHome;
      }
    }

    // ---------------------------------------------------------------------
    // Scenario K2: legacy shared v2 group converts in place to v3 for the
    // first session; a second new pi session gets its own group and does
    // not clobber/reimport the first entry (base file remains v3)
    // ---------------------------------------------------------------------
    {
      const home = freshHomeDir("legacy-group");
      const prevHome = process.env.HOME;
      const agentDir = path.join(home, ".pi", "agent");
      fs.mkdirSync(agentDir, { recursive: true });
      const legacyPath = path.join(agentDir, "deltachat-bridge-state.json");
      const legacyGroup = {
        chat_id: 700,
        name: "Legacy Group",
        epoch: "epoch-legacy-group2",
        after: 1,
      };
      fs.writeFileSync(
        legacyPath,
        JSON.stringify({
          version: 2,
          targets: { group: legacyGroup },
          group: legacyGroup,
        })
      );
      try {
        setEnv(baseUrl, { chatId: null });
        delete process.env.DELTACHAT_BRIDGE_STATE;
        delete process.env.PI_DC_BRIDGE_STATE;
        process.env.HOME = home;
        resetServer("epoch-legacy-group2", [
          { seq: 1, msg_id: 2101, text: "already seen legacy group", sender: "alice@example.org" },
          { seq: 2, msg_id: 2102, text: "new legacy group message", sender: "alice@example.org" },
        ]);
        const first = createFakePi({ sessionId: "legacy-one", sessionName: "Legacy One" });
        mod.default(first.pi);
        await first.emit("session_start");
        await waitFor(
          () => first.injections.some((i) => i.text === "new legacy group message"),
          "legacy group migration injection"
        );
        assert.equal(state.sessionCreations.length, 0, "legacy group must be reused");
        assert.equal(state.inboxQueries[0].chat_id, "700");
        assert.equal(state.inboxQueries[0].after, "1");
        await first.emit("session_shutdown", {});
        assert.ok(fs.existsSync(legacyPath), "legacy base converted in place");
        assert.equal(fs.existsSync(`${legacyPath}.migrated`), false, "no .migrated file");
        let saved = readStateJson(legacyPath);
        assert.equal(saved.version, 3);
        assert.equal(saved.sessions["legacy-one"].group.chat_id, 700);
        assert.equal(saved.sessions["legacy-one"].targets.group.chat_id, 700);

        // Second new pi session: its own newly created group, first
        // session's entry preserved in the same v3 file.
        setEnv(baseUrl, { chatId: null, lazyGroup: "0" });
        delete process.env.DELTACHAT_BRIDGE_STATE;
        delete process.env.PI_DC_BRIDGE_STATE;
        process.env.HOME = home;
        resetServer("epoch-legacy-group2", [
          { seq: 1, msg_id: 2201, text: "second session hello", sender: "alice@example.org" },
        ]);
        const second = createFakePi({ sessionId: "legacy-two", sessionName: "Legacy Two" });
        mod.default(second.pi);
        await second.emit("session_start");
        await waitFor(
          () => second.injections.some((i) => i.text === "second session hello"),
          "second session own-group injection"
        );
        assert.equal(state.sessionCreations.length, 1, "second session must create its own group");
        const ownChatId = state.lastGroupChatId;
        assert.ok(Number.isInteger(ownChatId) && ownChatId > 0 && ownChatId !== 700);
        assert.equal(state.inboxQueries[0].chat_id, String(ownChatId));
        await second.emit("session_shutdown", {});
        saved = readStateJson(legacyPath);
        assert.equal(saved.version, 3);
        assert.equal(saved.sessions["legacy-two"].group.chat_id, ownChatId);
        assert.equal(
          saved.sessions["legacy-one"].group.chat_id,
          700,
          "second session must not clobber the migrated legacy-one entry"
        );
        assert.equal(fs.existsSync(`${legacyPath}.migrated`), false);
        assertNoLockOrTmpLeftovers(legacyPath, "legacy-group state");
      } finally {
        if (prevHome === undefined) delete process.env.HOME;
        else process.env.HOME = prevHome;
      }
    }

    // ---------------------------------------------------------------------
    // Scenario K3: legacy sibling files import into the v3 sessions map:
    // `.default.json` maps to the current session only when absent,
    // `<component>.json` imports under its component key, imported
    // siblings are deleted after a successful v3 write, and
    // malformed/unsupported siblings are left untouched.
    // ---------------------------------------------------------------------
    {
      const home = freshHomeDir("legacy-default");
      const prevHome = process.env.HOME;
      const agentDir = path.join(home, ".pi", "agent");
      fs.mkdirSync(agentDir, { recursive: true });
      const stateFile = path.join(agentDir, "deltachat-bridge-state.json");
      const defaultPath = path.join(agentDir, "deltachat-bridge-state.default.json");
      const defaultGroup = {
        chat_id: 701,
        name: "Default Group",
        epoch: "epoch-legacy-default",
        after: 1,
      };
      fs.writeFileSync(
        defaultPath,
        JSON.stringify({ version: 2, targets: { group: defaultGroup }, group: defaultGroup })
      );
      const otherPath = path.join(agentDir, "deltachat-bridge-state.other-sess.json");
      const otherGroup = {
        chat_id: 702,
        name: "Other Group",
        epoch: "epoch-other-sess",
        after: 3,
      };
      fs.writeFileSync(
        otherPath,
        JSON.stringify({ version: 2, targets: { group: otherGroup }, group: otherGroup })
      );
      const badPath = path.join(agentDir, "deltachat-bridge-state.bad-one.json");
      fs.writeFileSync(badPath, "{not json");
      const unsupportedPath = path.join(agentDir, "deltachat-bridge-state.unsupported-one.json");
      fs.writeFileSync(
        unsupportedPath,
        JSON.stringify({
          version: 99,
          targets: { [`chat_id:${CHAT_ID}`]: { epoch: "epoch-unsupported", after: 9 } },
        })
      );
      try {
        setEnv(baseUrl, { chatId: null });
        delete process.env.DELTACHAT_BRIDGE_STATE;
        delete process.env.PI_DC_BRIDGE_STATE;
        process.env.HOME = home;
        resetServer("epoch-legacy-default", [
          { seq: 1, msg_id: 2301, text: "already seen default", sender: "alice@example.org" },
          { seq: 2, msg_id: 2302, text: "new default message", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "default-migrated-one", sessionName: "Migrated" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injections.some((i) => i.text === "new default message"),
          ".default.json migration injection"
        );
        assert.equal(state.sessionCreations.length, 0, ".default.json group must be reused");
        assert.equal(state.inboxQueries[0].chat_id, "701");
        assert.equal(state.inboxQueries[0].after, "1");
        await fake.emit("session_shutdown", {});
        const saved = readStateJson(stateFile);
        assert.equal(saved.version, 3);
        assert.equal(saved.sessions["default-migrated-one"].group.chat_id, 701);
        // Imported non-current sibling entries carry no updated_at and
        // are pruned on the first pass (7-day state pruning).
        assert.ok(
          !("other-sess" in saved.sessions),
          "no-timestamp imported non-current sibling entry must be pruned"
        );
        assert.equal(fs.existsSync(defaultPath), false, ".default.json sibling deleted after import");
        assert.equal(fs.existsSync(`${defaultPath}.migrated`), false, "no .migrated sibling");
        assert.equal(fs.existsSync(otherPath), false, "component sibling deleted after import");
        assert.equal(fs.readFileSync(badPath, "utf8"), "{not json", "malformed sibling left untouched");
        assert.ok(fs.existsSync(unsupportedPath), "unsupported sibling left untouched");
        assert.ok(!("bad-one" in saved.sessions), "malformed sibling must not be imported");
        assert.ok(!("unsupported-one" in saved.sessions), "unsupported sibling must not be imported");
        assertNoLockOrTmpLeftovers(stateFile, "sibling-import state");

        // No reimport on a later load: deleted siblings stay deleted and
        // the imported entries survive a fresh session's writes.
        setEnv(baseUrl, { chatId: null, lazyGroup: "0" });
        delete process.env.DELTACHAT_BRIDGE_STATE;
        delete process.env.PI_DC_BRIDGE_STATE;
        process.env.HOME = home;
        resetServer("epoch-legacy-default", [
          { seq: 3, msg_id: 2303, text: "after import hello", sender: "alice@example.org" },
        ]);
        const second = createFakePi({ sessionId: "post-import", sessionName: "Post Import" });
        mod.default(second.pi);
        await second.emit("session_start");
        await waitFor(
          () => second.injections.some((i) => i.text === "after import hello"),
          "post-import injection"
        );
        assert.equal(fs.existsSync(defaultPath), false, ".default.json must not reappear/reimport");
        assert.equal(fs.existsSync(otherPath), false, "component sibling must not reappear/reimport");
        await second.emit("session_shutdown", {});
        const saved2 = readStateJson(stateFile);
        assert.ok(!("other-sess" in saved2.sessions), "pruned sibling entry stays pruned");
        assert.equal(saved2.sessions["default-migrated-one"].group.chat_id, 701);
      } finally {
        if (prevHome === undefined) delete process.env.HOME;
        else process.env.HOME = prevHome;
      }
    }

    // ---------------------------------------------------------------------
    // Scenario K4: `.default.json` does NOT map onto a current session
    // that already has a v3 entry (existing entry wins); the handled
    // duplicate sibling is removed after the successful v3 write
    // ---------------------------------------------------------------------
    {
      const home = freshHomeDir("legacy-default-present");
      const prevHome = process.env.HOME;
      const agentDir = path.join(home, ".pi", "agent");
      fs.mkdirSync(agentDir, { recursive: true });
      const stateFile = path.join(agentDir, "deltachat-bridge-state.json");
      const existingGroup = {
        chat_id: 703,
        name: "Existing Group",
        epoch: "epoch-existing-default",
        after: 1,
      };
      fs.writeFileSync(
        stateFile,
        JSON.stringify({
          version: 3,
          sessions: {
            "already-here": {
              targets: { group: existingGroup },
              group: existingGroup,
            },
          },
        })
      );
      const defaultPath = path.join(agentDir, "deltachat-bridge-state.default.json");
      const defaultGroup = {
        chat_id: 704,
        name: "Default Group",
        epoch: "epoch-existing-default",
        after: 1,
      };
      fs.writeFileSync(
        defaultPath,
        JSON.stringify({ version: 2, targets: { group: defaultGroup }, group: defaultGroup })
      );
      try {
        setEnv(baseUrl, { chatId: null });
        delete process.env.DELTACHAT_BRIDGE_STATE;
        delete process.env.PI_DC_BRIDGE_STATE;
        process.env.HOME = home;
        resetServer("epoch-existing-default", [
          { seq: 2, msg_id: 2401, text: "existing group message", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "already-here", sessionName: "Already Here" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injections.some((i) => i.text === "existing group message"),
          "existing-entry injection"
        );
        assert.equal(state.sessionCreations.length, 0, "existing group must be reused");
        assert.equal(state.inboxQueries[0].chat_id, "703", ".default.json must not overwrite existing entry");
        await fake.emit("session_shutdown", {});
        const saved = readStateJson(stateFile);
        assert.equal(saved.sessions["already-here"].group.chat_id, 703);
        assert.ok(!("default" in saved.sessions), ".default.json must not import when current entry exists");
        assert.equal(fs.existsSync(defaultPath), false, "handled duplicate .default.json sibling is deleted after successful v3 write");
        assertNoLockOrTmpLeftovers(stateFile, "existing-entry default-sibling state");
      } finally {
        if (prevHome === undefined) delete process.env.HOME;
        else process.env.HOME = prevHome;
      }
    }

    // ---------------------------------------------------------------------
    // Scenario L: state lock (stale recovery, bounded wait) and explicit
    // DELTACHAT_BRIDGE_STATE v3 merge with no sibling scan
    // ---------------------------------------------------------------------
    {
      // Fresh empty-owner lock directory: a missing owner file is
      // treated as alive for the 2s grace period (the owner may be
      // mid-creation), then recovered as stale. Session start must
      // therefore take ~2s (not steal instantly, not wait the full
      // 5s timeout), after which state is written and cleaned up.
      {
        const sp = freshStatePath("lock-empty-owner");
        const lockPath = writeLockDir(sp, { emptyOwner: true });
        assert.ok(fs.statSync(lockPath).isDirectory(), "lock is a directory");
        setEnv(baseUrl, { statePath: sp });
        resetServer("epoch-lock-empty-owner", [
          { seq: 1, msg_id: 2501, text: "empty owner lock message", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "lock-empty-owner" });
        mod.default(fake.pi);
        const startedAt = Date.now();
        await fake.emit("session_start");
        const elapsed = Date.now() - startedAt;
        assert.ok(elapsed >= 1800, `fresh empty-owner lock must be honored for the grace period, waited ${elapsed}ms`);
        assert.ok(elapsed < 4500, `empty-owner lock must be recovered after grace, waited ${elapsed}ms`);
        await waitFor(
          () => fake.injections.some((i) => i.text === "empty owner lock message"),
          "empty owner lock injection"
        );
        await fake.emit("session_shutdown", {});
        const saved = readStateJson(sp);
        assert.equal(saved.version, 3);
        assert.equal(saved.sessions["lock-empty-owner"].targets[`chat_id:${CHAT_ID}`].after, 1);
        assert.equal(fs.statSync(sp).mode & 0o777, 0o600);
        assert.ok(!fs.readFileSync(sp, "utf8").includes(TOKEN));
        assertNoLockOrTmpLeftovers(sp, "empty-owner lock state");
      }

      // Stale lock directory by dead pid: recovered immediately via
      // the rename-to-stale path; stale temp files (including a
      // symlink temp, whose target must not be followed or harmed)
      // are cleaned while holding the lock.
      {
        const sp = freshStatePath("lock-stale-pid");
        const lockPath = writeLockDir(sp, { pid: deadPid(), nonce: "deadnonce" });
        assert.ok(fs.statSync(lockPath).isDirectory(), "stale lock is a directory");
        fs.writeFileSync(`${sp}.tmp-stale-junk`, "junk");
        const victimPath = `${sp}-victim.txt`;
        fs.writeFileSync(victimPath, "victim must survive");
        createdStatePaths.push(victimPath);
        fs.symlinkSync(victimPath, `${sp}.tmp-stale-link`);
        setEnv(baseUrl, { statePath: sp });
        resetServer("epoch-lock-stale-pid", [
          { seq: 1, msg_id: 2502, text: "stale pid lock message", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "lock-stale-pid" });
        mod.default(fake.pi);
        const startedAt = Date.now();
        await fake.emit("session_start");
        const elapsed = Date.now() - startedAt;
        assert.ok(elapsed < 3000, `dead-pid lock must be recovered promptly, waited ${elapsed}ms`);
        await waitFor(
          () => fake.injections.some((i) => i.text === "stale pid lock message"),
          "stale pid lock injection"
        );
        await fake.emit("session_shutdown", {});
        const saved = readStateJson(sp);
        assert.equal(saved.version, 3);
        assert.equal(saved.sessions["lock-stale-pid"].targets[`chat_id:${CHAT_ID}`].after, 1);
        assert.equal(fs.readFileSync(victimPath, "utf8"), "victim must survive", "symlink temp target must not be followed/harmed");
        assertNoLockOrTmpLeftovers(sp, "stale-pid lock state");
      }

      // Live pid with an old lock (old mtime and old owner timestamp):
      // never stolen on age alone. The load waits the bounded ~5s,
      // falls back to a read-only snapshot (no state file written),
      // and the foreign lock dir/owner survive untouched (release
      // ownership: a session that never acquired the lock, and its
      // saves, must not remove a foreign nonce's lock). Group mode
      // with failing /sessions avoids any save, so only the load
      // wait is exercised here; the successful-provisioning bounded
      // case is covered in Scenario M below.
      {
        const sp = freshStatePath("lock-live-old");
        const foreignNonce = "livenonceold";
        const lockPath = writeLockDir(sp, {
          pid: process.pid,
          nonce: foreignNonce,
          timestamp: Date.now() - 60000,
          ageMs: 60000,
        });
        const ownerBefore = fs.readFileSync(path.join(lockPath, "owner"), "utf8");
        setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "0" });
        resetServer("epoch-lock-live-old", [
          { seq: 1, msg_id: 2503, text: "must not inject under foreign lock", sender: "alice@example.org" },
        ]);
        state.failSessions = true;
        const fake = createFakePi({ sessionId: "lock-live-old", sessionName: "Live Old" });
        mod.default(fake.pi);
        const startedAt = Date.now();
        await fake.emit("session_start");
        const elapsed = Date.now() - startedAt;
        assert.ok(elapsed >= 4000, `bounded lock wait must wait (~5s), waited ${elapsed}ms`);
        assert.ok(elapsed < 9000, `bounded lock wait must give up, waited ${elapsed}ms`);
        assert.ok(
          notificationMessages(fake).some((l) => l.includes(`failed to save state file: ${sp}`)),
          "lock timeout load must notify path-only failure"
        );
        await waitFor(
          () => notificationMessages(fake).some((l) => l.includes("create session group failed")),
          "live-old lock provisioning failure"
        );
        assert.equal(state.inboxQueries.length, 0, "must not poll an undefined target");
        assert.equal(fake.injections.length, 0);
        assert.equal(fs.existsSync(sp), false, "lock-timeout load must not write a state file");
        await fake.emit("session_shutdown", {});
        assert.equal(fs.existsSync(sp), false, "no save may occur under a foreign live lock");
        assert.ok(fs.statSync(lockPath).isDirectory(), "foreign lock dir must not be removed");
        assert.equal(
          fs.readFileSync(path.join(lockPath, "owner"), "utf8"),
          ownerBefore,
          "foreign lock owner (nonce) must be untouched"
        );
        state.failSessions = false;
        deleteStateFile(sp);
      }

      // Explicit path: same v3 schema + shared merge across sessions,
      // and NO sibling scan (a sibling next to an explicit file in a
      // dedicated dir is neither imported nor deleted).
      {
        const dir = freshHomeDir("explicit");
        const sp = path.join(dir, "my-state.json");
        const siblingPath = path.join(dir, "deltachat-bridge-state.sibling-one.json");
        const siblingGroup = {
          chat_id: 705,
          name: "Sibling Group",
          epoch: "epoch-explicit-sibling",
          after: 1,
        };
        fs.writeFileSync(
          siblingPath,
          JSON.stringify({ version: 2, targets: { group: siblingGroup }, group: siblingGroup })
        );
        const runExplicit = async (sessionId, epoch, label) => {
          setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "0" });
          resetServer(epoch, [
            { seq: 1, msg_id: 2601, text: `${label} hello`, sender: "alice@example.org" },
          ]);
          const fake = createFakePi({ sessionId, sessionName: label });
          mod.default(fake.pi);
          await fake.emit("session_start");
          await waitFor(() => fake.injections.length === 1, `${label} explicit injection`);
          const chatId = Number(state.inboxQueries[0].chat_id);
          const creations = state.sessionCreations.length;
          await fake.emit("session_shutdown", {});
          return { chatId, creations };
        };
        const e1 = await runExplicit("exp-one", "epoch-explicit-1", "Exp One");
        assert.equal(e1.creations, 1);
        const e2 = await runExplicit("exp-two", "epoch-explicit-2", "Exp Two");
        assert.equal(e2.creations, 1);
        assert.notEqual(e1.chatId, e2.chatId);
        const saved = readStateJson(sp);
        assert.equal(saved.version, 3);
        assert.equal(saved.sessions["exp-one"].group.chat_id, e1.chatId, "explicit merge must preserve exp-one");
        assert.equal(saved.sessions["exp-two"].group.chat_id, e2.chatId);
        assert.ok(!("sibling-one" in saved.sessions), "explicit path must not scan siblings");
        assert.ok(fs.existsSync(siblingPath), "explicit path must not delete siblings");
        assert.equal(fs.statSync(sp).mode & 0o777, 0o600);
        assert.ok(!fs.readFileSync(sp, "utf8").includes(TOKEN));
        assertNoLockOrTmpLeftovers(sp, "explicit state");
      }
    }

    // ---------------------------------------------------------------------
    // Scenario M: bounded lock timeout with successful group provisioning
    // performs no save/clobber (load and every save wait ~5s, proceed
    // read-only/in-memory, and leave the existing file byte-identical
    // and the foreign lock untouched)
    // ---------------------------------------------------------------------
    {
      const sp = freshStatePath("lock-bounded-provision");
      const sentinelGroup = {
        chat_id: 706,
        name: "Sentinel Group",
        epoch: "epoch-lock-bounded-prov",
        after: 7,
      };
      const sentinel = JSON.stringify({
        version: 3,
        sessions: {
          sentinel: { targets: { group: sentinelGroup }, group: sentinelGroup },
        },
      });
      fs.writeFileSync(sp, sentinel, { mode: 0o600 });
      const lockPath = writeLockDir(sp, { pid: process.pid, nonce: "boundedprovnonce" });
      const ownerBefore = fs.readFileSync(path.join(lockPath, "owner"), "utf8");
      setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "0" });
      resetServer("epoch-lock-bounded-prov", [
        { seq: 1, msg_id: 2701, text: "bounded provision hello", sender: "alice@example.org" },
      ]);
      const fake = createFakePi({ sessionId: "lock-bounded-prov", sessionName: "Bounded Prov" });
      mod.default(fake.pi);
      await fake.emit("session_start");
      await waitFor(
        () => fake.injections.some((i) => i.text === "bounded provision hello"),
        "bounded provision injection",
        25000
      );
      await sleep(120);
      assert.equal(state.sessionCreations.length, 1, "provisioning must succeed in-memory under foreign lock");
      const provisionedChatId = Number(state.inboxQueries[0].chat_id);
      assert.ok(Number.isInteger(provisionedChatId) && provisionedChatId > 0);
      assert.equal(fs.readFileSync(sp, "utf8"), sentinel, "lock-timeout saves must not clobber/write the state file");
      assert.ok(!("lock-bounded-prov" in readStateJson(sp).sessions), "provisioned group must not be persisted without the lock");
      await fake.emit("session_shutdown", {});
      assert.equal(fs.readFileSync(sp, "utf8"), sentinel, "shutdown save under foreign lock must not write");
      assert.ok(fs.statSync(lockPath).isDirectory(), "foreign lock dir untouched after bounded provisioning");
      assert.equal(fs.readFileSync(path.join(lockPath, "owner"), "utf8"), ownerBefore, "foreign nonce untouched");
      deleteStateFile(sp);
    }

    // ---------------------------------------------------------------------
    // Scenario N: `__proto__` session key round-trips (Map/null-prototype
    // storage) and `a/b` vs `a_b` get distinct keys (raw-safe unchanged,
    // sanitized-altered gets a hash suffix)
    // ---------------------------------------------------------------------
    {
      const sp = freshStatePath("proto-keys");
      const runId = async (sessionId, epoch, label, seq = 1) => {
        setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "0" });
        resetServer(epoch, [
          { seq, msg_id: 2800 + seq, text: `${label} hello`, sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId, sessionName: label });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => fake.injections.length === 1, `${label} injection`);
        const chatId = Number(state.inboxQueries[0].chat_id);
        const creations = state.sessionCreations.length;
        await fake.emit("session_shutdown", {});
        return { chatId, creations };
      };
      const slashKey = hashedSessionKey("a/b", "a_b");
      const proto = await runId("__proto__", "epoch-proto", "Proto");
      assert.equal(proto.creations, 1);
      const slash = await runId("a/b", "epoch-slash", "Slash");
      const under = await runId("a_b", "epoch-under", "Under");
      assert.equal(slash.creations, 1);
      assert.equal(under.creations, 1);
      assert.notEqual(slash.chatId, under.chatId, "a/b and a_b must get distinct groups");
      assert.notEqual(slashKey, "a_b", "a/b hashed key must differ from raw a_b");
      // `__proto__` resumes its own group on reload (round-trip).
      const protoAgain = await runId("__proto__", "epoch-proto", "Proto Again", 2);
      assert.equal(protoAgain.creations, 0, "__proto__ session must reuse its group");
      assert.equal(protoAgain.chatId, proto.chatId);
      const raw = fs.readFileSync(sp, "utf8");
      assert.ok(raw.includes('"__proto__"'), "serialized state must contain the __proto__ key");
      const saved = JSON.parse(raw);
      assert.ok(Object.prototype.hasOwnProperty.call(saved.sessions, "__proto__"), "__proto__ is an own sessions key");
      assert.equal(saved.sessions["__proto__"].group.chat_id, proto.chatId);
      assert.equal(saved.sessions["__proto__"].group.after, 2);
      assert.equal(saved.sessions[slashKey].group.chat_id, slash.chatId, "a/b stored under hashed key");
      assert.equal(saved.sessions["a_b"].group.chat_id, under.chatId, "a_b stored under raw-safe key unchanged");
      assert.equal({}.group, undefined, "no prototype pollution from __proto__ key");
      assert.equal(fs.statSync(sp).mode & 0o777, 0o600);
      assert.ok(!raw.includes(TOKEN));
      assertNoLockOrTmpLeftovers(sp, "proto/keys state");
    }

    // ---------------------------------------------------------------------
    // Scenario O: malformed/unsupported main state file is preserved
    // byte-for-byte, never overwritten on save, and load falls back to
    // an empty read-only state (polling starts at after=0)
    // ---------------------------------------------------------------------
    {
      const cases = [
        ["invalid json", "{not json at all"],
        ["unsupported version", JSON.stringify({ version: 99, sessions: { x: { targets: {} } } })],
        ["array top level", "[]"],
        ["v3 sessions array", JSON.stringify({ version: 3, sessions: [] })],
      ];
      for (const [label, content] of cases) {
        const sp = writeStateFile(content);
        setEnv(baseUrl, { statePath: sp });
        resetServer("epoch-malformed-main", [
          { seq: 1, msg_id: 2901, text: `malformed main ${label}`, sender: "alice@example.org" },
        ]);
        const fake = createFakePi();
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injections.some((i) => i.text === `malformed main ${label}`),
          `malformed main (${label}) injection`
        );
        assert.equal(state.inboxQueries[0].after, "0", `malformed main (${label}) must start at 0`);
        await fake.emit("session_shutdown", {});
        assert.equal(fs.readFileSync(sp, "utf8"), content, `malformed main (${label}) must be preserved untouched`);
        assert.ok(
          notificationMessages(fake).some((l) => l.includes(sp)),
          `malformed main (${label}) failure must be notified path-only`
        );
        assertNoLockOrTmpLeftovers(sp, `malformed main ${label}`);
      }
    }

    // ---------------------------------------------------------------------
    // Scenario P: migration precedence on the default path —
    // (1) existing v3 entry, (2) current-session sibling,
    // (3) legacy shared base, (4) `.default.json` fallback —
    // processed deterministically (not filename order); every handled
    // sibling is deleted after a successful v3 write
    // ---------------------------------------------------------------------
    {
      const groupOf = (chatId, name, epoch, after) => ({ chat_id: chatId, name, epoch, after });
      const writeV2File = (p, g) =>
        fs.writeFileSync(p, JSON.stringify({ version: 2, targets: { group: g }, group: g }));
      const inHome = async (label, setup, run) => {
        const home = freshHomeDir(label);
        const prevHome = process.env.HOME;
        const agentDir = path.join(home, ".pi", "agent");
        fs.mkdirSync(agentDir, { recursive: true });
        try {
          const ctx = { home, agentDir, stateFile: path.join(agentDir, "deltachat-bridge-state.json") };
          setup(ctx);
          await run(ctx);
        } finally {
          if (prevHome === undefined) delete process.env.HOME;
          else process.env.HOME = prevHome;
        }
      };
      const runDefaultGroup = async (ctx, sessionId, epoch, messages) => {
        setEnv(baseUrl, { chatId: null });
        delete process.env.DELTACHAT_BRIDGE_STATE;
        delete process.env.PI_DC_BRIDGE_STATE;
        process.env.HOME = ctx.home;
        resetServer(epoch, messages);
        const fake = createFakePi({ sessionId, sessionName: sessionId });
        mod.default(fake.pi);
        await fake.emit("session_start");
        return fake;
      };

      // P1: current-session sibling beats legacy shared base and
      // `.default.json` (which sorts first by filename but is last
      // by precedence).
      await inHome("prec-current", (ctx) => {
        writeV2File(ctx.stateFile, groupOf(800, "Legacy Shared", "epoch-prec", 1));
        writeV2File(path.join(ctx.agentDir, "deltachat-bridge-state.prec-one.json"), groupOf(801, "Current Sibling", "epoch-prec", 5));
        writeV2File(path.join(ctx.agentDir, "deltachat-bridge-state.default.json"), groupOf(809, "Default Sibling", "epoch-prec", 1));
      }, async (ctx) => {
        const fake = await runDefaultGroup(ctx, "prec-one", "epoch-prec", [
          { seq: 5, msg_id: 3001, text: "seen by current sibling", sender: "alice@example.org" },
          { seq: 6, msg_id: 3002, text: "prec current wins", sender: "alice@example.org" },
        ]);
        await waitFor(() => fake.injections.some((i) => i.text === "prec current wins"), "P1 injection");
        assert.equal(state.sessionCreations.length, 0);
        assert.equal(state.inboxQueries[0].chat_id, "801", "current sibling must beat legacy shared and .default");
        assert.equal(state.inboxQueries[0].after, "5");
        assert.deepEqual(fake.injections.map((i) => i.text), ["prec current wins"]);
        await fake.emit("session_shutdown", {});
        const saved = readStateJson(ctx.stateFile);
        assert.equal(saved.version, 3);
        assert.equal(saved.sessions["prec-one"].group.chat_id, 801);
        assert.ok(!("default" in saved.sessions), ".default must not import when current sibling wins");
        assert.equal(fs.existsSync(path.join(ctx.agentDir, "deltachat-bridge-state.prec-one.json")), false, "current sibling handled/deleted");
        assert.equal(fs.existsSync(path.join(ctx.agentDir, "deltachat-bridge-state.default.json")), false, "skipped .default handled/deleted");
        assertNoLockOrTmpLeftovers(ctx.stateFile, "P1 state");
      });

      // P2: legacy shared base beats `.default.json`.
      await inHome("prec-legacy", (ctx) => {
        writeV2File(ctx.stateFile, groupOf(802, "Legacy Shared", "epoch-prec2", 1));
        writeV2File(path.join(ctx.agentDir, "deltachat-bridge-state.default.json"), groupOf(803, "Default Sibling", "epoch-prec2", 1));
      }, async (ctx) => {
        const fake = await runDefaultGroup(ctx, "prec-two", "epoch-prec2", [
          { seq: 2, msg_id: 3101, text: "prec legacy wins", sender: "alice@example.org" },
        ]);
        await waitFor(() => fake.injections.some((i) => i.text === "prec legacy wins"), "P2 injection");
        assert.equal(state.sessionCreations.length, 0);
        assert.equal(state.inboxQueries[0].chat_id, "802", "legacy shared must beat .default fallback");
        assert.equal(state.inboxQueries[0].after, "1");
        await fake.emit("session_shutdown", {});
        const saved = readStateJson(ctx.stateFile);
        assert.equal(saved.sessions["prec-two"].group.chat_id, 802);
        assert.ok(!("default" in saved.sessions));
        assert.equal(fs.existsSync(path.join(ctx.agentDir, "deltachat-bridge-state.default.json")), false, "duplicate .default handled/deleted");
        assertNoLockOrTmpLeftovers(ctx.stateFile, "P2 state");
      });

      // P3: existing v3 entries win over duplicate siblings for the
      // same keys; all handled duplicates are deleted.
      await inHome("prec-dup", (ctx) => {
        const g804 = groupOf(804, "Existing Current", "epoch-prec3", 1);
        const g806 = groupOf(806, "Existing Other", "epoch-prec3", 1);
        fs.writeFileSync(ctx.stateFile, JSON.stringify({
          version: 3,
          sessions: {
            "prec-three": { targets: { group: g804 }, group: g804, updated_at: Date.now() },
            "other-dup": { targets: { group: g806 }, group: g806, updated_at: Date.now() },
          },
        }));
        writeV2File(path.join(ctx.agentDir, "deltachat-bridge-state.prec-three.json"), groupOf(805, "Dup Current", "epoch-prec3", 9));
        writeV2File(path.join(ctx.agentDir, "deltachat-bridge-state.other-dup.json"), groupOf(807, "Dup Other", "epoch-prec3", 9));
        writeV2File(path.join(ctx.agentDir, "deltachat-bridge-state.default.json"), groupOf(808, "Dup Default", "epoch-prec3", 9));
      }, async (ctx) => {
        const fake = await runDefaultGroup(ctx, "prec-three", "epoch-prec3", [
          { seq: 2, msg_id: 3201, text: "prec existing wins", sender: "alice@example.org" },
        ]);
        await waitFor(() => fake.injections.some((i) => i.text === "prec existing wins"), "P3 injection");
        assert.equal(state.sessionCreations.length, 0);
        assert.equal(state.inboxQueries[0].chat_id, "804", "existing v3 entry must beat duplicate siblings");
        await fake.emit("session_shutdown", {});
        const saved = readStateJson(ctx.stateFile);
        assert.equal(saved.sessions["prec-three"].group.chat_id, 804);
        assert.equal(saved.sessions["other-dup"].group.chat_id, 806);
        assert.ok(!("default" in saved.sessions));
        for (const name of ["prec-three", "other-dup", "default"]) {
          assert.equal(
            fs.existsSync(path.join(ctx.agentDir, `deltachat-bridge-state.${name}.json`)),
            false,
            `duplicate handled sibling ${name} must be deleted`
          );
        }
        assertNoLockOrTmpLeftovers(ctx.stateFile, "P3 state");
      });
    }

    // ---------------------------------------------------------------------
    // Scenario Q: explicit custom path converts only its own legacy
    // main file (v2 group and v1 cursor), with no sibling scan
    // ---------------------------------------------------------------------
    {
      const dir = freshHomeDir("explicit-legacy");
      const sp = path.join(dir, "custom-state.json");
      const legacyGroup = { chat_id: 810, name: "Explicit Legacy", epoch: "epoch-exp-legacy", after: 1 };
      fs.writeFileSync(sp, JSON.stringify({ version: 2, targets: { group: legacyGroup }, group: legacyGroup }));
      const siblingPath = path.join(dir, "deltachat-bridge-state.sibling-x.json");
      const siblingGroup = { chat_id: 811, name: "Sibling X", epoch: "epoch-exp-legacy", after: 1 };
      fs.writeFileSync(siblingPath, JSON.stringify({ version: 2, targets: { group: siblingGroup }, group: siblingGroup }));
      setEnv(baseUrl, { chatId: null, statePath: sp });
      resetServer("epoch-exp-legacy", [
        { seq: 2, msg_id: 3301, text: "explicit legacy group message", sender: "alice@example.org" },
      ]);
      const fake = createFakePi({ sessionId: "exp-legacy", sessionName: "Exp Legacy" });
      mod.default(fake.pi);
      await fake.emit("session_start");
      await waitFor(() => fake.injections.some((i) => i.text === "explicit legacy group message"), "explicit v2 conversion injection");
      assert.equal(state.sessionCreations.length, 0, "explicit v2 group must be reused");
      assert.equal(state.inboxQueries[0].chat_id, "810");
      assert.equal(state.inboxQueries[0].after, "1");
      await fake.emit("session_shutdown", {});
      const saved = readStateJson(sp);
      assert.equal(saved.version, 3, "explicit v2 main must convert to v3 in place");
      assert.equal(saved.sessions["exp-legacy"].group.chat_id, 810);
      assert.ok(!("sibling-x" in saved.sessions), "explicit path must not import siblings");
      assert.ok(fs.existsSync(siblingPath), "explicit path must not delete siblings");
      assertNoLockOrTmpLeftovers(sp, "explicit v2 state");

      const sp1 = path.join(dir, "custom-v1.json");
      fs.writeFileSync(sp1, JSON.stringify({
        version: 1,
        targets: { [`chat_id:${CHAT_ID}`]: { epoch: "epoch-exp-v1", after: 3 } },
      }));
      setEnv(baseUrl, { statePath: sp1 });
      resetServer("epoch-exp-v1", [
        { seq: 4, msg_id: 3401, text: "explicit v1 resumed", sender: "alice@example.org" },
      ]);
      const fake1 = createFakePi();
      mod.default(fake1.pi);
      await fake1.emit("session_start");
      await waitFor(() => fake1.injections.some((i) => i.text === "explicit v1 resumed"), "explicit v1 injection");
      assert.equal(state.inboxQueries[0].after, "3", "explicit v1 cursor must resume");
      await fake1.emit("session_shutdown", {});
      const saved1 = readStateJson(sp1);
      assert.equal(saved1.version, 3, "explicit v1 main must convert to v3");
      assert.deepEqual(saved1.sessions["smoke-session-1"].targets[`chat_id:${CHAT_ID}`], { epoch: "epoch-exp-v1", after: 4 });
      assertNoLockOrTmpLeftovers(sp1, "explicit v1 state");
    }

    // ---------------------------------------------------------------------
    // Scenario R: reload/new session during in-flight provisioning —
    // the old poll must not inject, register, persist, or otherwise
    // mutate the new session's state; its orphaned group is
    // unregistered and only the new session's group is used/stored
    // ---------------------------------------------------------------------
    {
      const sp = freshStatePath("reload-race");
      setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "0" });
      resetServer("epoch-race-reload", [
        { seq: 1, msg_id: 3501, text: "race new hello", sender: "alice@example.org" },
      ]);
      state.sessionDelayMs = 400;
      const fake = createFakePi({ sessionId: "race-old", sessionName: "Race Group" });
      mod.default(fake.pi);
      await fake.emit("session_start");
      await waitFor(() => state.inFlightSessions >= 1, "old provisioning in flight");
      fake.setSessionContext({ sessionId: "race-new" });
      await fake.emit("session_start");
      await waitFor(() => state.inFlightSessions >= 2, "new provisioning in flight", 3000);
      await waitFor(
        () => fake.injections.some((i) => i.text === "race new hello"),
        "race new session injection",
        8000
      );
      await sleep(250);
      state.sessionDelayMs = 0;
      assert.equal(state.sessionCreations.length, 2, "both old and new provisioning requests were made");
      assert.equal(state.unregistrations.length, 1, "only the orphaned old group is unregistered before shutdown");
      const orphanChatId = state.unregistrations[0].chat_id;
      const newChatId = Number(state.inboxQueries[0].chat_id);
      assert.ok(Number.isInteger(orphanChatId) && Number.isInteger(newChatId));
      assert.notEqual(orphanChatId, newChatId, "old provisioning must not become the new session group");
      assert.ok(
        state.inboxQueries.every((q) => q.chat_id === String(newChatId)),
        "inbox must only be polled for the new session group"
      );
      assert.deepEqual(state.registrations, [{ chat_id: newChatId }], "old poll must not register its orphaned group");
      const saved = readStateJson(sp);
      assert.equal(saved.sessions["race-new"].group.chat_id, newChatId, "new session group persisted");
      assert.ok(!("race-old" in saved.sessions), "old in-flight provisioning must not be written to the new session");
      assert.ok(
        !Object.values(saved.sessions).some((e) => e.group && e.group.chat_id === orphanChatId),
        "orphaned old group must not appear in persisted state"
      );
      await fake.emit("session_shutdown", {});
      assertNoLockOrTmpLeftovers(sp, "reload race state");
    }

    // ---------------------------------------------------------------------
    // Scenario S: TUI-only sessions — present non-tui modes are inert
    // (zero bridge requests, no state load/migration/write, one
    // token-free stderr line); tui and missing mode stay active
    // ---------------------------------------------------------------------
    {
      const assertNoBridgeRequests = (label) => {
        assert.equal(state.requests.length, 0, `${label}: no bridge requests`);
        assert.equal(state.inboxRequests.length, 0, `${label}: no GET /inbox`);
        assert.equal(state.inboxQueries.length, 0, `${label}: no inbox queries`);
        assert.equal(state.registrations.length, 0, `${label}: no register`);
        assert.equal(state.unregistrations.length, 0, `${label}: no unregister`);
        assert.equal(state.sessionCreations.length, 0, `${label}: no POST /sessions`);
        assert.equal(state.sends.length, 0, `${label}: no /send`);
      };
      const assertOneInactiveLine = (label, before) => {
        const added = stderrLines.slice(before);
        assert.equal(added.length, 1, `${label}: exactly one stderr line`);
        const inactive = added.filter((l) => /inactive/i.test(l));
        assert.equal(inactive.length, 1, `${label}: exactly one inactive line`);
        assert.ok(!inactive[0].includes(TOKEN), `${label}: inactive line must not leak token`);
      };

      for (const mode of ["json", "print", "rpc"]) {
        const sp = freshStatePath(`mode-${mode}`);
        setEnv(baseUrl, { chatId: null, lazyGroup: "0", statePath: sp });
        resetServer(`epoch-mode-${mode}`, [
          { seq: 1, msg_id: 3901, text: `mode ${mode} question`, sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: `mode-${mode}`, sessionName: "Mode", mode });
        mod.default(fake.pi);
        const before = stderrLines.length;
        await fake.emit("session_start");
        await sleep(120);
        await fake.emit("agent_start");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: `mode ${mode} reply` }] },
        });
        await fake.emit("agent_settled", {});
        await fake.emit("session_shutdown", {});
        assertNoBridgeRequests(mode);
        assert.equal(fake.injections.length, 0, `${mode}: no injections while inert`);
        assert.equal(fs.existsSync(sp), false, `${mode}: no state file while inert`);
        assertOneInactiveLine(mode, before);
      }

      // Inert sessions must not load/migrate/write legacy state.
      {
        const home = freshHomeDir("mode-migrate");
        const prevHome = process.env.HOME;
        const agentDir = path.join(home, ".pi", "agent");
        fs.mkdirSync(agentDir, { recursive: true });
        const legacyPath = path.join(agentDir, "deltachat-bridge-state.json");
        const legacyContent = JSON.stringify({
          version: 1,
          targets: {
            [`chat_id:${CHAT_ID}|work`]: { epoch: "epoch-mode-migrate", after: 1 },
          },
        });
        fs.writeFileSync(legacyPath, legacyContent);
        try {
          setEnv(baseUrl);
          delete process.env.DELTACHAT_BRIDGE_STATE;
          delete process.env.PI_DC_BRIDGE_STATE;
          process.env.HOME = home;
          resetServer("epoch-mode-migrate", [
            { seq: 2, msg_id: 3902, text: "mode migrate question", sender: "alice@example.org" },
          ]);
          const fake = createFakePi({ sessionId: "mode-migrate", mode: "json" });
          mod.default(fake.pi);
          const before = stderrLines.length;
          await fake.emit("session_start");
          await sleep(60);
          await fake.emit("session_shutdown", {});
          assertNoBridgeRequests("mode-migrate");
          assert.equal(fs.readFileSync(legacyPath, "utf8"), legacyContent, "mode-migrate: legacy file byte-unchanged");
          assert.equal(fs.existsSync(`${legacyPath}.migrated`), false, "mode-migrate: no .migrated file");
          assertNoLockOrTmpLeftovers(legacyPath, "mode-migrate state");
          assertOneInactiveLine("mode-migrate", before);
        } finally {
          if (prevHome === undefined) delete process.env.HOME;
          else process.env.HOME = prevHome;
        }
      }

      // Active control: mode "tui" polls, injects, sends, unregisters.
      {
        const before = stderrLines.length;
        const r = await exerciseTarget(mod, baseUrl, {
          label: "mode tui active",
          epoch: "epoch-mode-tui",
          sessionContext: { sessionId: "mode-tui", sessionName: "Mode Tui", mode: "tui" },
        });
        assert.equal(r.sends.length, 1, "tui: reply sent");
        assert.equal(r.unregistrations.length, 1, "tui: unregistered on shutdown");
        assert.ok(!stderrLines.slice(before).some((l) => /inactive/i.test(l)), "tui: no inactive line");
      }

      // Active control: missing ctx.mode keeps legacy active behavior.
      {
        const before = stderrLines.length;
        const r = await exerciseTarget(mod, baseUrl, {
          label: "mode missing active",
          epoch: "epoch-mode-missing",
          sessionContext: { sessionId: "mode-missing", sessionName: "Mode Missing", mode: undefined },
        });
        assert.equal(r.sends.length, 1, "missing mode: reply sent");
        assert.equal(r.unregistrations.length, 1, "missing mode: unregistered on shutdown");
        assert.ok(!stderrLines.slice(before).some((l) => /inactive/i.test(l)), "missing mode: no inactive line");
      }

      // Case/whitespace normalization: "JSON"/" Json " are inert, as
      // with their lowercase forms.
      for (const [idx, mode] of ["JSON", " Json "].entries()) {
        const sp = freshStatePath(`mode-case-${idx}`);
        setEnv(baseUrl, { chatId: null, lazyGroup: "0", statePath: sp });
        resetServer(`epoch-mode-case-${idx}`, [
          { seq: 1, msg_id: 3903, text: `mode case ${idx} question`, sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: `mode-case-${idx}`, sessionName: "Mode", mode });
        mod.default(fake.pi);
        const before = stderrLines.length;
        await fake.emit("session_start");
        await sleep(120);
        await fake.emit("agent_start");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: `mode case ${idx} reply` }] },
        });
        await fake.emit("agent_settled", {});
        await fake.emit("session_shutdown", {});
        assertNoBridgeRequests(`mode ${JSON.stringify(mode)}`);
        assert.equal(fake.injections.length, 0, `mode ${JSON.stringify(mode)}: no injections while inert`);
        assert.equal(fs.existsSync(sp), false, `mode ${JSON.stringify(mode)}: no state file while inert`);
        assertOneInactiveLine(`mode ${JSON.stringify(mode)}`, before);
      }

      // A new session whose ctx omits mode after an inert session resets
      // sessionMode and becomes active (missing mode = active).
      {
        setEnv(baseUrl, { chatId: CHAT_ID });
        resetServer("epoch-mode-reset-absent", [
          { seq: 1, msg_id: 3906, text: "mode reset active", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "mode-reset-absent", mode: "rpc" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        const ctxNoMode = fake.makeCtx();
        delete ctxNoMode.mode;
        await fake.emit("session_start", undefined, ctxNoMode);
        await waitFor(
          () => fake.injections.some((i) => i.text === "mode reset active"),
          "missing-mode new session active after inert"
        );
        await fake.emit("session_shutdown", {});
      }

      // Blank/whitespace and non-string modes count as missing
      // (normalizedSessionMode returns undefined), so they stay active;
      // a padded/upper-case " TUI " normalizes to tui and is active too.
      for (const [idx, mode] of ["", "   ", null, 123, " TUI "].entries()) {
        const before = stderrLines.length;
        const r = await exerciseTarget(mod, baseUrl, {
          label: `mode blank-or-other ${idx}`,
          epoch: `epoch-mode-blank-${idx}`,
          sessionContext: { sessionId: `mode-blank-${idx}`, sessionName: "Mode Blank", mode },
        });
        assert.equal(r.sends.length, 1, `mode ${JSON.stringify(mode)}: treated as missing/tui, reply sent`);
        assert.equal(r.unregistrations.length, 1, `mode ${JSON.stringify(mode)}: unregistered on shutdown`);
        assert.ok(!stderrLines.slice(before).some((l) => /inactive/i.test(l)), `mode ${JSON.stringify(mode)}: no inactive line`);
      }

      // agent_settled defense in depth: a non-tui ctx.mode on the handler
      // itself suppresses the send even if session_start said tui.
      {
        setEnv(baseUrl, { notify: "high" });
        resetServer("epoch-mode-settled-ctx", [
          { seq: 1, msg_id: 3904, text: "settled ctx question", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "mode-settled-ctx", sessionName: "Mode Settled" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => fake.injections.some((i) => i.text === "settled ctx question"), "settled-ctx injection");
        await fake.emit("agent_start");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: "settled ctx reply" }] },
        });
        const jsonCtx = fake.makeCtx();
        jsonCtx.mode = "json";
        await fake.emit("agent_settled", {}, jsonCtx);
        await sleep(90);
        assert.equal(state.sends.length, 0, "agent_settled with json ctx.mode must not send");
        await fake.emit("agent_settled", {});
        await waitFor(() => state.sends.length === 1, "settled-ctx normal send");
        await fake.emit("session_shutdown", {});
      }

      // Active->inert during injection: the in-flight poll finishing
      // sendUserMessage after the transition must not advance/persist
      // the cursor (no state file while inert). Regression: the inert
      // branch previously left lastStartedGeneration matching the old
      // poll, taking the shutdown-only advance path.
      {
        const sp = freshStatePath("mode-active-inert-inject");
        setEnv(baseUrl, { statePath: sp });
        resetServer("epoch-mode-active-inert-inject", [
          { seq: 1, msg_id: 3905, text: "inject across inert transition", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "mode-active-inert-inject", sessionName: "Mode Race" });
        fake.setInjectionDelayMs(300);
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injectionStarts.some((i) => i.text === "inject across inert transition"),
          "injection started before inert transition"
        );
        assert.equal(fs.existsSync(sp), false, "no state written before the inert transition");
        const registrationsBefore = state.registrations.length;
        fake.setSessionContext({ mode: "json" });
        await fake.emit("session_start");
        await waitFor(() => fake.injections.length === 1, "injection completed across inert transition");
        await sleep(150);
        assert.equal(fs.existsSync(sp), false, "in-flight poll must not persist state after active->inert transition");
        assert.equal(state.registrations.length, registrationsBefore, "in-flight poll must not register after inert transition");
        assert.equal(state.unregistrations.length, 0, "inert transition itself must not unregister");
        fake.setInjectionDelayMs(0);
        await fake.emit("session_shutdown", {});
        assert.equal(fs.existsSync(sp), false, "inert shutdown must not write state for the raced poll");
      }

      // Active->inert during in-flight provisioning (POST /sessions):
      // the late-arriving group from the prior active generation must
      // still be unregistered (not suppressed by inertness) and no
      // state written.
      {
        const sp = freshStatePath("mode-active-inert-provision");
        setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "0" });
        resetServer("epoch-mode-active-inert-provision", []);
        state.sessionDelayMs = 400;
        const fake = createFakePi({ sessionId: "mode-active-inert-provision", sessionName: "Mode Provision" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => state.inFlightSessions >= 1, "provisioning in flight before inert transition");
        fake.setSessionContext({ mode: "json" });
        await fake.emit("session_start");
        await waitFor(() => state.unregistrations.length >= 1, "orphaned group unregistered after inert transition");
        state.sessionDelayMs = 0;
        assert.equal(state.sessionCreations.length, 1, "only the prior active provisioning request was made");
        assert.deepEqual(state.unregistrations, [{ chat_id: state.lastGroupChatId }], "late group from prior active generation must be unregistered after inert transition");
        assert.equal(state.inboxQueries.length, 0, "no inbox poll after inert transition");
        assert.equal(state.registrations.length, 0, "no registration for the orphaned group");
        assert.equal(state.sends.length, 0, "no send after inert transition");
        assert.equal(fs.existsSync(sp), false, "no state written for the orphaned group");
        await fake.emit("session_shutdown", {});
        await sleep(60);
        assert.equal(state.unregistrations.length, 1, "inert shutdown must not add another unregister");
      }

      // Active->inert during in-flight registration (POST
      // /inbox/register): the late registration from the prior active
      // generation must still be unregistered.
      {
        const sp = freshStatePath("mode-active-inert-register");
        setEnv(baseUrl, { statePath: sp });
        resetServer("epoch-mode-active-inert-register", []);
        state.registerDelayMs = 300;
        const fake = createFakePi({ sessionId: "mode-active-inert-register", sessionName: "Mode Register" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => state.inFlightRegister >= 1, "register in flight before inert transition");
        fake.setSessionContext({ mode: "json" });
        await fake.emit("session_start");
        await waitFor(() => state.unregistrations.length >= 1, "late registration unregistered after inert transition");
        state.registerDelayMs = 0;
        assert.deepEqual(state.registrations, [{ chat_id: CHAT_ID }]);
        assert.deepEqual(state.unregistrations, [{ chat_id: CHAT_ID }], "late registration from prior active generation must be unregistered after inert transition");
        await fake.emit("session_shutdown", {});
        await sleep(60);
        assert.equal(state.unregistrations.length, 1, "inert shutdown must not add another unregister");
        assert.equal(fs.existsSync(sp), false, "no state written while inert");
      }
    }

    // ---------------------------------------------------------------------
    // Scenario T: pruned-group signal + state updated_at pruning.
    // Group mode (lazy): a pruned stored group is cleared on poll, the
    // extension idles with no further requests to the dead id and no
    // error spam, and the next notification silently provisions a
    // fresh group and sends to it (no user prompt beyond stderr invite
    // surfacing semantics, which the fake does not surface here).
    // Eager mode: next tick provisions fresh. Explicit chat-id and
    // address targets ignore pruned. State entries: recent kept,
    // old/missing/invalid non-current pruned, current exempt+stamped,
    // invalid updated_at does not block the file, lock timeout leaves
    // the file untouched.
    // ---------------------------------------------------------------------
    {
      const DAY_MS = 7 * 24 * 60 * 60 * 1000;
      const nowMs = Date.now();
      const groupOf = (chatId, epoch, after) => ({ chat_id: chatId, name: "T Group", epoch, after });

      // T1: lazy pruned group -> clear, idle, silent re-provision on notify.
      {
        const sp = freshStatePath("pruned-lazy");
        const deadGroup = groupOf(900, "epoch-pruned-lazy", 1);
        fs.writeFileSync(sp, JSON.stringify({
          version: 3,
          sessions: {
            "pruned-lazy": {
              targets: { group: deadGroup },
              group: deadGroup,
              updated_at: nowMs - 1000,
            },
          },
        }));
        setEnv(baseUrl, { chatId: null, statePath: sp, notify: "high" });
        resetServer("epoch-pruned-lazy", [
          { seq: 2, msg_id: 4001, text: "must not inject from pruned", sender: "alice@example.org" },
        ]);
        state.prunedChatIds.add(900);
        const fake = createFakePi({ sessionId: "pruned-lazy", sessionName: "Pruned Lazy" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => {
          try {
            const s = readStateJson(sp);
            return s.sessions["pruned-lazy"] && !s.sessions["pruned-lazy"].group && !("group" in (s.sessions["pruned-lazy"].targets || {}));
          } catch { return false; }
        }, "pruned lazy group cleared from state");
        assert.equal(state.sessionCreations.length, 0, "pruned lazy: no provisioning while clearing");
        assert.equal(fake.injections.length, 0, "pruned lazy: pruned response messages must not inject");
        assert.ok(state.inboxQueries.some((q) => q.chat_id === "900"), "pruned lazy: polled dead id once");
        const reqCount = state.requests.length;
        const inboxCount = state.inboxQueries.length;
        await sleep(180);
        assert.equal(state.requests.length, reqCount, "pruned lazy: idle must make zero bridge requests");
        assert.equal(state.inboxQueries.length, inboxCount, "pruned lazy: no further polls of dead id while idle");
        assert.equal(state.sessionCreations.length, 0, "pruned lazy: still no provisioning while idle");
        assert.ok(
          !notificationMessages(fake).some((l) => l.includes("inbox poll failed")),
          "pruned lazy: no poll error spam"
        );
        assert.ok(
          !notificationMessages(fake).some((l) => l.includes(TOKEN)),
          "pruned lazy: no token in UI notifications"
        );

        // Next shouldNotify-passing notification silently provisions fresh.
        await fake.emit("agent_start");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: "pruned lazy reply" }] },
        });
        await fake.emit("agent_settled", {});
        await waitFor(() => state.sends.length === 1, "pruned lazy fresh-group send");
        assert.equal(state.sessionCreations.length, 1, "pruned lazy: exactly one fresh provisioning");
        const newChatId = state.sends[0].payload.chat_id;
        assert.ok(Number.isInteger(newChatId) && newChatId > 0 && newChatId !== 900, "pruned lazy: sent to fresh chat id");
        assert.equal(state.sends[0].payload.text, "pruned lazy reply");
        const saved = readStateJson(sp);
        assert.equal(saved.sessions["pruned-lazy"].group.chat_id, newChatId);
        assert.equal(saved.sessions["pruned-lazy"].targets.group.chat_id, newChatId);
        assert.ok(Number.isInteger(saved.sessions["pruned-lazy"].updated_at), "pruned lazy: updated_at stamped");
        await fake.emit("session_shutdown", {});
        assertNoLockOrTmpLeftovers(sp, "pruned lazy state");
      }

      // T2: eager pruned group -> next tick provisions fresh automatically.
      {
        const sp = freshStatePath("pruned-eager");
        const deadGroup = groupOf(901, "epoch-pruned-eager", 1);
        fs.writeFileSync(sp, JSON.stringify({
          version: 3,
          sessions: {
            "pruned-eager": { targets: { group: deadGroup }, group: deadGroup, updated_at: Date.now() - 1000 },
          },
        }));
        setEnv(baseUrl, { chatId: null, statePath: sp, lazyGroup: "0" });
        resetServer("epoch-pruned-eager", [
          { seq: 1, msg_id: 4101, text: "eager fresh hello", sender: "alice@example.org" },
        ]);
        state.prunedChatIds.add(901);
        const fake = createFakePi({ sessionId: "pruned-eager", sessionName: "Pruned Eager" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => state.sessionCreations.length === 1, "pruned eager fresh provisioning");
        await waitFor(() => fake.injections.some((i) => i.text === "eager fresh hello"), "pruned eager injection");
        const saved = readStateJson(sp);
        assert.ok(saved.sessions["pruned-eager"].group.chat_id !== 901, "pruned eager: fresh group stored");
        assert.equal(saved.sessions["pruned-eager"].group.chat_id, state.lastGroupChatId);
        await fake.emit("session_shutdown", {});
        assertNoLockOrTmpLeftovers(sp, "pruned eager state");
      }

      // T3: explicit chat_id target ignores pruned (poll/register/send unchanged).
      {
        const r = await exerciseTarget(mod, baseUrl, {
          label: "pruned explicit",
          epoch: "epoch-pruned-explicit",
          envOverrides: { chatId: CHAT_ID },
          prunedChatIds: [CHAT_ID],
        });
        assert.equal(r.fake.injections.length, 1, "pruned explicit: message still injected");
        assert.deepEqual(r.registrations, [{ chat_id: CHAT_ID }]);
        assert.equal(r.sends.length, 1);
        assert.equal(r.sends[0].payload.chat_id, CHAT_ID);
        assert.equal(state.sessionCreations.length, 0, "pruned explicit: no group provisioning");
      }

      // T4: address target ignores pruned (unchanged poll/register/send).
      {
        const r = await exerciseTarget(mod, baseUrl, {
          label: "pruned address",
          epoch: "epoch-pruned-address",
          forceNullChatId: true,
          envOverrides: { chatId: null, chatAddress: "alice@example.org" },
          prunedChatIds: [CHAT_ID],
        });
        assert.equal(r.fake.injections.length, 1, "pruned address: message still injected");
        assert.deepEqual(r.registrations, [{ address: "alice@example.org" }]);
        assert.equal(r.sends[0].payload.address, "alice@example.org");
        assert.equal(state.sessionCreations.length, 0, "pruned address: no group provisioning");
      }

      // T5: updated_at pruning at session_start under lock.
      {
        const sp = freshStatePath("ua-prune");
        const key = `chat_id:${CHAT_ID}`;
        const recentTs = nowMs - 1000;
        const stringRecentTs = nowMs - 2000;
        const oldTs = nowMs - DAY_MS - 1000;
        const entry = (after, extra = {}) => ({
          targets: { [key]: { epoch: "epoch-ua", after } },
          ...extra,
        });
        fs.writeFileSync(sp, JSON.stringify({
          version: 3,
          sessions: {
            "ua-current": entry(5, { updated_at: oldTs }),
            "ua-recent": entry(3, { updated_at: recentTs }),
            "ua-string-recent": entry(4, { updated_at: String(stringRecentTs) }),
            "ua-old": entry(1, { updated_at: oldTs }),
            "ua-missing": entry(1),
            "ua-invalid": entry(1, { updated_at: "nope" }),
            "ua-subagent-no-ts": entry(1),
          },
        }));
        setEnv(baseUrl, { statePath: sp });
        resetServer("epoch-ua", [
          { seq: 6, msg_id: 4201, text: "ua current hello", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "ua-current" });
        mod.default(fake.pi);
        const startedAt = Date.now();
        await fake.emit("session_start");
        await waitFor(() => fake.injections.some((i) => i.text === "ua current hello"), "ua current injection");
        assert.equal(state.inboxQueries[0].after, "5", "ua: invalid updated_at on other entries must not block file; current cursor resumes");
        await fake.emit("session_shutdown", {});
        const saved = readStateJson(sp);
        assert.deepEqual(
          Object.keys(saved.sessions).sort(),
          ["ua-current", "ua-recent", "ua-string-recent"],
          "ua: recent kept; old/missing/invalid/subagent non-current pruned"
        );
        assert.equal(saved.sessions["ua-recent"].updated_at, recentTs, "ua: recent non-current timestamp preserved on save");
        assert.equal(saved.sessions["ua-string-recent"].updated_at, stringRecentTs, "ua: string timestamp parsed and serialized as number");
        const cur = saved.sessions["ua-current"].updated_at;
        assert.ok(Number.isInteger(cur) && cur >= startedAt - 1000 && cur <= Date.now() + 1000, "ua: current exempt from 7-day pruning and restamped");
        assert.equal(fs.statSync(sp).mode & 0o777, 0o600, "ua: mode 0600");
        assert.ok(!fs.readFileSync(sp, "utf8").includes(TOKEN), "ua: no token in state");
        assertNoLockOrTmpLeftovers(sp, "ua state");
      }

      // T6: lock timeout leaves file untouched (no pruning/write).
      {
        const sp = freshStatePath("ua-lock");
        const content = JSON.stringify({
          version: 3,
          sessions: {
            "ua-lock-current": { targets: {} },
            "ua-lock-old": { targets: { group: groupOf(902, "epoch-ua-lock", 1) }, updated_at: nowMs - DAY_MS - 1000 },
          },
        });
        fs.writeFileSync(sp, content, { mode: 0o600 });
        const lockPath = writeLockDir(sp, { pid: process.pid, nonce: "ualocknonce" });
        setEnv(baseUrl, { chatId: null, statePath: sp });
        resetServer("epoch-ua-lock", []);
        const fake = createFakePi({ sessionId: "ua-lock-current", sessionName: "UA Lock" });
        mod.default(fake.pi);
        // emit() awaits the handler, which already waits out the
        // 5s state-lock timeout before returning; no extra sleep needed.
        await fake.emit("session_start");
        assert.equal(fs.readFileSync(sp, "utf8"), content, "ua lock: timeout must leave file byte-identical (no pruning/write)");
        assert.equal(state.requests.length, 0, "ua lock: lazy idle makes no requests");
        await fake.emit("session_shutdown", {});
        assert.equal(fs.readFileSync(sp, "utf8"), content, "ua lock: shutdown must not write under foreign lock");
        assert.ok(fs.statSync(lockPath).isDirectory(), "ua lock: foreign lock untouched");
        deleteStateFile(sp);
      }
    }

    // ---------------------------------------------------------------------
    // Scenario U: TUI configuration command (/deltachat)
    // ---------------------------------------------------------------------
    {
      const clearBridgeEnv = () => {
        for (const key of [
          ...TARGET_ENV_NAMES,
          "DELTACHAT_BRIDGE_URL",
          "DELTACHAT_BRIDGE_TOKEN",
          "DELTACHAT_BRIDGE_POLL_MS",
          "DELTACHAT_BRIDGE_NOTIFY",
          "DELTACHAT_BRIDGE_LONG_RUN_MS",
          "DELTACHAT_BRIDGE_CONFIG",
        ]) {
          delete process.env[key];
        }
      };

      // /deltachat status shows effective config, masks the token, and
      // reports env overrides.
      {
        clearBridgeEnv();
        const sp = freshStatePath("cmd-status-state");
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          address: "alice@example.org",
          notify: "high",
          poll_ms: 25,
          long_run_ms: 12345,
          lazy_group: false,
          group_name: "Status Group",
          unknown_key: { keep: true },
        });
        fs.chmodSync(configPath, 0o600);
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = sp;
        resetServer("epoch-cmd-status", []);
        const fake = createFakePi({ sessionId: "cmd-status" });
        mod.default(fake.pi);
        assert.ok(fake.commands.has("deltachat"), "/deltachat command must be registered");
        await fake.emit("session_start");
        const stderrBeforeStatus = stderrLines.length;
        await fake.runCommand("deltachat", "status");
        const msgs = notificationMessages(fake).join("\n");
        assert.ok(msgs.includes(`Delta Chat bridge config (${configPath})`), "status shows config path");
        assert.ok(msgs.includes(`url: ${baseUrl}`), "status shows URL");
        assert.ok(msgs.includes("token: set"), "status masks token as set");
        assert.ok(msgs.includes("target: address alice@example.org"), "status shows address target");
        assert.ok(msgs.includes("notify: high (long_run_ms=12345)"), "status shows notify settings");
        assert.ok(msgs.includes("poll_ms: 25"), "status shows poll interval");
        assert.ok(msgs.includes("lazy_group: off"), "status shows lazy group setting");
        assert.ok(msgs.includes("group_name: Status Group"), "status shows group name with explicit target");
        assert.ok(!msgs.includes(TOKEN), "status must not reveal token");
        assert.equal(
          stderrLines.length,
          stderrBeforeStatus,
          "TUI /deltachat status must not write raw stderr"
        );

        process.env.DELTACHAT_BRIDGE_NOTIFY = "low";
        await fake.runCommand("deltachat", "status");
        const envMsg = fake.notifications[fake.notifications.length - 1].message;
        assert.ok(envMsg.includes("notify: low"), "env override reflected in effective config");
        assert.ok(
          envMsg.includes("DELTACHAT_BRIDGE_NOTIFY"),
          "status lists overriding environment variable"
        );
        delete process.env.DELTACHAT_BRIDGE_NOTIFY;
        await fake.emit("session_shutdown", {});
      }

      // Interactive edits write the file atomically mode 0600, preserve
      // unknown keys, never display the token, and apply immediately by
      // restarting polling against the new target.
      {
        clearBridgeEnv();
        const sp = freshStatePath("cmd-edit-state");
        const token = TOKEN;
        const configPath = writeConfigFile({
          url: baseUrl,
          token,
          chat_id: 42,
          poll_ms: 25,
          unknown_key: "keep-me",
          group_name: "OldGroup",
        });
        fs.chmodSync(configPath, 0o600);
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = sp;
        resetServer("epoch-cmd-edit", [
          { seq: 1, msg_id: 7001, text: "before edit", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "cmd-edit" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injections.some((i) => i.text === "before edit"),
          "cmd edit baseline injection"
        );
        const responses = [
          { kind: "select", value: "Set target" },
          { kind: "select", value: "Chat ID" },
          { kind: "input", value: "99" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(responses.length, 0, "all scripted UI prompts consumed");
        const saved = JSON.parse(fs.readFileSync(configPath, "utf8"));
        assert.equal(saved.chat_id, 99, "saved new chat id");
        assert.equal(saved.address, undefined, "saved target has no stale address");
        assert.equal(saved.token, token, "saved config preserves token");
        assert.equal(saved.unknown_key, "keep-me", "saved config preserves unknown keys");
        assert.equal(fs.statSync(configPath).mode & 0o777, 0o600, "saved config is mode 0600");
        assert.ok(
          !fs.readdirSync(path.dirname(configPath)).some((name) =>
            name.startsWith(`${path.basename(configPath)}.tmp-`)
          ),
          "no leftover config temp file"
        );
        assert.ok(
          !notificationMessages(fake).some((m) => m.includes(token)),
          "token must not appear in UI notifications"
        );
        assert.ok(
          !stderrLines.some((m) => m.includes(token)),
          "token must not appear in stderr"
        );
        assert.ok(
          notificationMessages(fake).some((m) => m.includes("target set to chat_id 99")),
          "save confirmation shown"
        );
        await waitFor(
          () => state.inboxQueries.some((q) => q.chat_id === "99"),
          "command edit polls new target"
        );
        assert.ok(
          state.registrations.some((r) => r.chat_id === 99),
          "new target registered"
        );
        assert.ok(
          state.unregistrations.some((u) => u.chat_id === 42),
          "old target unregistered on config apply"
        );

        // Set a new token (never displayed), then clear it with '-'.
        const tokenResponses = [
          { kind: "select", value: "Set token" },
          { kind: "input", value: "cmd-new-secret-token" },
          { kind: "select", value: "Set token" },
          { kind: "input", value: "-" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = tokenResponses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(tokenResponses.length, 0);
        const cleared = JSON.parse(fs.readFileSync(configPath, "utf8"));
        assert.equal("token" in cleared, false, "token cleared from config");
        assert.ok(
          !notificationMessages(fake).some((m) => m.includes("cmd-new-secret-token")),
          "new token must not appear in notifications"
        );
        await fake.emit("session_shutdown", {});
      }

      // Invalid input is rejected without rewriting; cancel/escape keeps
      // the file untouched.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          poll_ms: 25,
          chat_id: 42,
        });
        fs.chmodSync(configPath, 0o600);
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-invalid-state");
        const before = fs.readFileSync(configPath, "utf8");
        const fake = createFakePi({ sessionId: "cmd-invalid" });
        mod.default(fake.pi);
        const responses = [
          { kind: "select", value: "Set target" },
          { kind: "select", value: "Chat ID" },
          { kind: "input", value: "not-a-number" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(responses.length, 0);
        assert.equal(
          fs.readFileSync(configPath, "utf8"),
          before,
          "invalid chat id must not rewrite config"
        );
        assert.ok(
          notificationMessages(fake).some((m) => m.includes("invalid chat id")),
          "invalid input reported"
        );
        assert.ok(
          !notificationMessages(fake).some((m) => m.includes(TOKEN)),
          "validation errors do not leak tokens"
        );

        // URL with embedded credentials is rejected without echoing it.
        const urlResponses = [
          { kind: "select", value: "Set bridge URL" },
          { kind: "input", value: "http://user:pass@example.org" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = urlResponses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(urlResponses.length, 0);
        assert.equal(fs.readFileSync(configPath, "utf8"), before, "credential URL must not rewrite config");
        assert.ok(
          notificationMessages(fake).some((m) => m.includes("invalid bridge URL")),
          "credential URL rejected"
        );
        assert.ok(
          !notificationMessages(fake).some((m) => m.includes("user:pass")),
          "rejected credential URL must not be echoed"
        );

        // Query/fragment/empty-userinfo URLs are rejected.
        for (const badUrl of [
          "http://host/?x=1",
          "http://host/#f",
          "http://@host",
          "http://host?",
          "http://host#",
          "http:/@host",
          "http:///@host",
          "http:host",
          "http:/host",
          "http:///host",
          "http:\\host",
          "http://host\n@evil.example",
          "http://host\r@evil.example",
          "http://host\t@evil.example",
        ]) {
          const badUrlResponses = [
            { kind: "select", value: "Set bridge URL" },
            { kind: "input", value: badUrl },
            { kind: "select", value: "Done" },
          ];
          fake.setUiResponder(({ kind, title }) => {
            const next = badUrlResponses.shift();
            assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
            assert.equal(next.kind, kind);
            return next.value;
          });
          await fake.runCommand("deltachat", "");
          assert.equal(badUrlResponses.length, 0);
          assert.equal(fs.readFileSync(configPath, "utf8"), before, `${badUrl}: not saved`);
          assert.ok(
            notificationMessages(fake).some((m) => m.includes("invalid bridge URL")),
            `${badUrl}: rejected as invalid bridge URL`
          );
        }

        // Poll intervals above Node's 32-bit timer max are rejected.
        const intervalResponses = [
          { kind: "select", value: "Set poll interval" },
          { kind: "input", value: "9999999999" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = intervalResponses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(intervalResponses.length, 0);
        assert.equal(fs.readFileSync(configPath, "utf8"), before, "huge poll interval must not rewrite config");
        assert.ok(
          notificationMessages(fake).some((m) => m.includes("invalid poll interval")),
          "huge poll interval rejected"
        );

        // Hex/non-decimal chat ids are rejected as non-integers.
        const hexResponses = [
          { kind: "select", value: "Set target" },
          { kind: "select", value: "Chat ID" },
          { kind: "input", value: "0x10" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = hexResponses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(hexResponses.length, 0);
        assert.equal(fs.readFileSync(configPath, "utf8"), before, "hex chat id must not rewrite config");
        assert.ok(
          notificationMessages(fake).some((m) => m.includes("invalid chat id")),
          "hex chat id rejected"
        );

        // Chat ids above Number.MAX_SAFE_INTEGER are rejected, not rounded.
        const bigIdResponses = [
          { kind: "select", value: "Set target" },
          { kind: "select", value: "Chat ID" },
          { kind: "input", value: "9007199254740993" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = bigIdResponses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(bigIdResponses.length, 0);
        assert.equal(fs.readFileSync(configPath, "utf8"), before, "unsafe chat id must not rewrite config");
        assert.ok(
          notificationMessages(fake).some((m) => m.includes("invalid chat id")),
          "unsafe chat id rejected"
        );
      }

      // Prompt titles show current non-secret values, never the current
      // token, and select dialogs show their current selection.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          address: "alice@example.org",
          group_name: "Title Group",
          notify: "low",
          lazy_group: false,
          poll_ms: 25,
          long_run_ms: 1500,
        });
        fs.chmodSync(configPath, 0o600);
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-title-state");
        resetServer("epoch-cmd-title", []);
        const fake = createFakePi({ sessionId: "cmd-title" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        const steps = [
          { menu: "Set bridge URL" },
          { menu: "Set token" },
          { menu: "Set poll interval" },
          { menu: "Set long-run threshold" },
          { menu: "Set group name" },
          { menu: "Set target", target: "Address" },
          { menu: "Set notification level", level: "low" },
          { menu: "Set lazy group provisioning", lazy: "Enabled (default)" },
          { menu: "Done" },
        ];
        let stepIndex = 0;
        let activeStep = null;
        fake.setUiResponder(({ kind, title }) => {
          if (kind === "select" && title.startsWith("Delta Chat bridge configuration")) {
            activeStep = null;
            const step = steps[stepIndex++];
            assert.ok(step, `extra menu prompt: ${title}`);
            if (step.menu === "Done") return "Done";
            activeStep = step;
            return step.menu;
          }
          const step = activeStep;
          assert.ok(step, `prompt without active step: ${kind} ${title}`);
          if (step.menu === "Set target") {
            if (kind === "select") {
              assert.ok(
                title.includes("current: address alice@example.org"),
                `target title shows current target: ${title}`
              );
              return step.target;
            }
            assert.ok(
              title.includes("alice@example.org"),
              `address title shows current address: ${title}`
            );
            return "";
          }
          if (step.menu === "Set notification level") {
            assert.equal(kind, "select");
            assert.ok(title.includes("current: low"), `notify title: ${title}`);
            return step.level;
          }
          if (step.menu === "Set lazy group provisioning") {
            assert.equal(kind, "select");
            assert.ok(title.includes("current: disabled"), `lazy title: ${title}`);
            return step.lazy;
          }
          assert.equal(kind, "input", `expected input for ${step.menu}`);
          if (step.menu === "Set bridge URL") {
            assert.ok(title.includes(baseUrl), `URL title current: ${title}`);
            return baseUrl;
          }
          if (step.menu === "Set token") {
            assert.ok(title.includes("Bridge token"), `token title: ${title}`);
            assert.ok(!title.includes(TOKEN), "token title must not show current token");
            return "";
          }
          if (step.menu === "Set poll interval") {
            assert.ok(title.includes("current: 25"), `poll title: ${title}`);
            return "25";
          }
          if (step.menu === "Set long-run threshold") {
            assert.ok(title.includes("current: 1500"), `long-run title: ${title}`);
            return "1500";
          }
          if (step.menu === "Set group name") {
            assert.ok(title.includes("Title Group"), `group name title: ${title}`);
            return "Title Group";
          }
          throw new Error(`unhandled prompt ${kind} ${title}`);
        });
        await fake.runCommand("deltachat", "");
        assert.equal(stepIndex, steps.length, "all title prompts consumed");
        await fake.emit("session_shutdown", {});
      }

      // Brand-new config file: every menu branch saves its value, creates
      // parent dirs mode 0700, writes mode 0600, reports env overrides
      // without echoing them, and writes no stderr in TUI.
      {
        clearBridgeEnv();
        const home = freshHomeDir("cmd-new");
        const configPath = path.join(home, "nested", "config.json");
        const sp = freshStatePath("cmd-new-state");
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = sp;
        const envSecret = "env-override-secret-must-not-echo";
        process.env.DELTACHAT_BRIDGE_TOKEN = envSecret;
        resetServer("epoch-cmd-new", []);
        const fake = createFakePi({ sessionId: "cmd-new" });
        mod.default(fake.pi);
        const responses = [
          { kind: "select", value: "Set bridge URL" },
          { kind: "input", value: baseUrl },
          { kind: "select", value: "Set token" },
          { kind: "input", value: TOKEN },
          { kind: "select", value: "Set group name" },
          { kind: "input", value: "Cmd Group" },
          { kind: "select", value: "Set notification level" },
          { kind: "select", value: "high" },
          { kind: "select", value: "Set lazy group provisioning" },
          { kind: "select", value: "Enabled (default)" },
          { kind: "select", value: "Set poll interval" },
          { kind: "input", value: "50" },
          { kind: "select", value: "Set long-run threshold" },
          { kind: "input", value: "500" },
          { kind: "select", value: "Set target" },
          { kind: "select", value: "Address" },
          { kind: "input", value: "Alice@Example.org" },
          { kind: "select", value: "Set target" },
          { kind: "select", value: "Group (auto-provision)" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        const stderrBeforeCreate = stderrLines.length;
        await fake.runCommand("deltachat", "");
        assert.equal(responses.length, 0, "all new-config prompts consumed");
        assert.equal(
          stderrLines.length,
          stderrBeforeCreate,
          "TUI /deltachat edits must not write raw stderr"
        );
        assert.ok(fs.existsSync(configPath), "new config file created");
        assert.equal(fs.statSync(configPath).mode & 0o777, 0o600, "new config is mode 0600");
        assert.equal(
          fs.statSync(path.dirname(configPath)).mode & 0o777,
          0o700,
          "new config parent dir is mode 0700"
        );
        assert.equal(fs.existsSync(`${configPath}.lock`), false, "no leftover config lock dir");
        assert.ok(
          !fs.readdirSync(path.dirname(configPath)).some((name) =>
            name.startsWith(`${path.basename(configPath)}.tmp-`)
          ),
          "no leftover config temp file"
        );
        const created = JSON.parse(fs.readFileSync(configPath, "utf8"));
        assert.equal(created.url, baseUrl);
        assert.equal(created.token, TOKEN);
        assert.equal(created.group_name, "Cmd Group");
        assert.equal(created.notify, "high");
        assert.equal(created.lazy_group, true);
        assert.equal(created.poll_ms, 50);
        assert.equal(created.long_run_ms, 500);
        assert.equal(created.address, undefined, "group target clears address");
        assert.equal(created.chat_id, undefined, "group target clears chat id");
        assert.ok(
          notificationMessages(fake).some(
            (m) => m.includes("DELTACHAT_BRIDGE_TOKEN") && m.includes("precedence")
          ),
          "env override warning shown after save"
        );
        assert.ok(
          !notificationMessages(fake).some((m) => m.includes(envSecret)),
          "env override warning must not echo env secret value"
        );
        assert.ok(
          !stderrLines.some((m) => m.includes(envSecret)),
          "env secret must not reach stderr"
        );
        delete process.env.DELTACHAT_BRIDGE_TOKEN;

        // Cancel/escape in a prompt leaves the config byte-identical.
        const savedBytes = fs.readFileSync(configPath, "utf8");
        const cancelResponses = [
          { kind: "select", value: "Set bridge URL" },
          { kind: "input", value: undefined },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = cancelResponses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(cancelResponses.length, 0);
        assert.equal(
          fs.readFileSync(configPath, "utf8"),
          savedBytes,
          "cancelled prompt must not rewrite config"
        );
        await fake.emit("session_shutdown", {});
      }

      // Mid-session config save waiting for an in-flight injection does not
      // drop the cursor advance or reinject the message after restart.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
        });
        fs.chmodSync(configPath, 0o600);
        const sp = freshStatePath("cmd-race-state");
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = sp;
        resetServer("epoch-cmd-race", [
          { seq: 1, msg_id: 7101, text: "race message", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "cmd-race" });
        fake.setInjectionDelayMs(300);
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injectionStarts.some((i) => i.text === "race message"),
          "cmd race injection started"
        );
        const responses = [
          { kind: "select", value: "Set poll interval" },
          { kind: "input", value: "30" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(responses.length, 0);
        assert.equal(
          state.unregistrations.length,
          0,
          "non-routing config change must not unregister the active target"
        );
        fake.setInjectionDelayMs(0);
        await sleep(120);
        assert.equal(
          fake.injections.filter((i) => i.text === "race message").length,
          1,
          "in-flight injection must not be reinjected after config restart"
        );
        assert.ok(
          state.inboxQueries.some((q) => q.after === "1"),
          "cursor advanced before new config poll resumed"
        );
        await fake.emit("session_shutdown", {});
      }

      // Failure dedupe baseline resets after a config save: the same poll
      // error is reported again against the new configuration.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
        });
        fs.chmodSync(configPath, 0o600);
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-dedupe-state");
        resetServer("epoch-cmd-dedupe", []);
        state.failInbox = true;
        const fake = createFakePi({ sessionId: "cmd-dedupe" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        const pollFailures = () =>
          notificationMessages(fake).filter((m) => m.includes("inbox poll failed"));
        await waitFor(() => pollFailures().length >= 1, "dedupe baseline failure");
        const responses = [
          { kind: "select", value: "Set poll interval" },
          { kind: "input", value: "30" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(responses.length, 0);
        await waitFor(
          () => pollFailures().length >= 2,
          "identical failure reported again after config save"
        );
        await fake.emit("session_shutdown", {});
      }

      // Unreadable config (a directory at the config path) is reported and
      // left untouched.
      {
        clearBridgeEnv();
        const dirPath = fs.mkdtempSync(
          path.join(os.tmpdir(), `deltachat-bridge-bad-config-dir-${process.pid}-`)
        );
        cleanupDirs.push(dirPath);
        process.env.DELTACHAT_BRIDGE_CONFIG = dirPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-unreadable-state");
        const fake = createFakePi({ sessionId: "cmd-unreadable" });
        mod.default(fake.pi);
        const responses = [
          { kind: "select", value: "Set bridge URL" },
          { kind: "input", value: "http://127.0.0.1:9999" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(responses.length, 0);
        assert.ok(fs.statSync(dirPath).isDirectory(), "directory config path preserved");
        assert.equal(fs.existsSync(`${dirPath}.lock`), false, "no leftover lock for failed config edit");
        assert.ok(
          notificationMessages(fake).some((m) => m.includes("could not read config file")),
          "unreadable config reported distinctly"
        );
      }

      // Oversized poll intervals from file/env are rejected with a warning
      // and fall back to the default instead of overflowing Node timers.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 9999999999,
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-bigpoll-state");
        const fake = createFakePi({ sessionId: "cmd-bigpoll" });
        mod.default(fake.pi);
        await fake.runCommand("deltachat", "status");
        let msgs = notificationMessages(fake).join("\n");
        assert.ok(msgs.includes("invalid poll interval"), "oversized file poll_ms warned");
        assert.ok(msgs.includes("poll_ms: 2000"), "oversized file poll_ms falls back to default");

        process.env.DELTACHAT_BRIDGE_POLL_MS = "9999999999";
        await fake.runCommand("deltachat", "status");
        msgs = notificationMessages(fake).join("\n");
        assert.ok(msgs.includes("invalid poll interval"), "oversized env poll_ms warned");
        assert.ok(msgs.includes("poll_ms: 2000"), "oversized env poll_ms falls back to default");
        delete process.env.DELTACHAT_BRIDGE_POLL_MS;
      }

      // Non-UI and unknown-arg paths: status usage only, no edits; an
      // unconfigured (blank URL) config prints the not-configured state.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({ url: "   " });
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-noui-state");
        const fake = createFakePi({ sessionId: "cmd-noui", hasUI: false });
        mod.default(fake.pi);
        const stderrBeforeNoUi = stderrLines.length;
        await fake.runCommand("deltachat", "status");
        assert.ok(
          stderrLines.slice(stderrBeforeNoUi).some((m) => m.includes("not configured")),
          "blank URL reports not configured via stderr when hasUI is false"
        );
        await fake.runCommand("deltachat", "bogus");
        assert.ok(
          stderrLines.some((m) =>
            m.includes("Usage: /deltachat [status|show|session on|off|global on|off]")
          ),
          "unknown arg shows usage"
        );
        await fake.runCommand("deltachat", "SHOW");
        assert.ok(
          stderrLines.filter((m) => m.includes("Delta Chat bridge config")).length >= 2,
          "status subcommand is case-insensitive"
        );
        const before = fs.readFileSync(configPath, "utf8");
        await fake.runCommand("deltachat", "");
        assert.equal(
          fs.readFileSync(configPath, "utf8"),
          before,
          "hasUI false command cannot edit config"
        );
        assert.equal(fake.notifications.length, 0, "hasUI false must not call ui.notify");
      }

      // Non-TUI mode rejects menu edits (no dead active state) while status
      // still works.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({ url: baseUrl, token: TOKEN, poll_ms: 25 });
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-rpc-state");
        const fake = createFakePi({ sessionId: "cmd-rpc", mode: "rpc" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        const before = fs.readFileSync(configPath, "utf8");
        await fake.runCommand("deltachat", "");
        assert.equal(fs.readFileSync(configPath, "utf8"), before, "non-TUI mode cannot edit");
        assert.ok(
          notificationMessages(fake).some((m) => m.includes("interactive TUI sessions")),
          "non-TUI mode edit rejection explained (real RPC hasUI true)"
        );
        await fake.emit("session_shutdown", {});
      }

      // Shutdown while /deltachat is awaiting a menu prompt aborts without
      // saving or restarting polling.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
        });
        fs.chmodSync(configPath, 0o600);
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-shutdown-menu-state");
        resetServer("epoch-cmd-shutdown-menu", []);
        const fake = createFakePi({ sessionId: "cmd-shutdown-menu" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        const before = fs.readFileSync(configPath, "utf8");
        fake.setUiResponder(async ({ kind, title }) => {
          assert.equal(kind, "select");
          assert.ok(title.includes("configuration"));
          await fake.emit("session_shutdown", {});
          return "Set poll interval";
        });
        await fake.runCommand("deltachat", "");
        assert.equal(fs.readFileSync(configPath, "utf8"), before, "shutdown during menu must not save");
        assert.ok(
          !notificationMessages(fake).some((m) => m.includes("poll interval set")),
          "stale menu must not notify after shutdown"
        );
      }

      // Shutdown while /deltachat awaits the async config lock aborts
      // cleanly without writing, notifying, or resurrecting polling.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
        });
        fs.chmodSync(configPath, 0o600);
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-shutdown-lock-state");
        resetServer("epoch-cmd-shutdown-lock", []);
        const fake = createFakePi({ sessionId: "cmd-shutdown-lock" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        const lockPath = writeLockDir(configPath, {
          pid: process.pid,
          nonce: "cfgshutdown",
        });
        const before = fs.readFileSync(configPath, "utf8");
        const responses = [
          { kind: "select", value: "Set poll interval" },
          { kind: "input", value: "30" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        const cmdPromise = fake.runCommand("deltachat", "");
        await sleep(50);
        await fake.emit("session_shutdown", {});
        await cmdPromise;
        assert.equal(fs.readFileSync(configPath, "utf8"), before, "shutdown during lock wait must not save");
        assert.ok(fs.statSync(lockPath).isDirectory(), "foreign lock untouched by aborted command");
        assert.ok(
          !notificationMessages(fake).some((m) => m.includes("could not lock config file")),
          "stale command must not report lock failure after shutdown"
        );
        fs.rmSync(lockPath, { recursive: true, force: true });
        const requestsAfterShutdown = state.requests.length;
        await sleep(120);
        assert.equal(
          state.requests.length,
          requestsAfterShutdown,
          "aborted restart must not resurrect polling after shutdown"
        );
      }

      // Shutdown during the in-flight poll wait before restart aborts the
      // restart and suppresses stale success notifications.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
        });
        fs.chmodSync(configPath, 0o600);
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-shutdown-wait-state");
        resetServer("epoch-cmd-shutdown-wait", [
          { seq: 1, msg_id: 7151, text: "shutdown race message", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "cmd-shutdown-wait" });
        fake.setInjectionDelayMs(300);
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injectionStarts.some((i) => i.text === "shutdown race message"),
          "shutdown race injection started"
        );
        const responses = [
          { kind: "select", value: "Set poll interval" },
          { kind: "input", value: "30" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        const cmdPromise = fake.runCommand("deltachat", "");
        await waitFor(
          () => JSON.parse(fs.readFileSync(configPath, "utf8")).poll_ms === 30,
          "config saved before restart wait"
        );
        await fake.emit("session_shutdown", {});
        await cmdPromise;
        const requestsAfterShutdown = state.requests.length;
        await sleep(150);
        assert.equal(
          state.requests.length,
          requestsAfterShutdown,
          "no polling resurrected after shutdown during in-flight poll wait"
        );
        assert.ok(
          !notificationMessages(fake).some((m) => m.includes("poll interval set to 30")),
          "stale success notification suppressed after shutdown"
        );
        fake.setInjectionDelayMs(0);
      }

      // Existing config parent directory mode is left unchanged.
      {
        clearBridgeEnv();
        const parentDir = fs.mkdtempSync(
          path.join(os.tmpdir(), `deltachat-bridge-existing-parent-${process.pid}-`)
        );
        cleanupDirs.push(parentDir);
        fs.chmodSync(parentDir, 0o755);
        const configPath = path.join(parentDir, "config.json");
        fs.writeFileSync(
          configPath,
          JSON.stringify({ url: baseUrl, token: TOKEN, chat_id: 42, poll_ms: 25 })
        );
        fs.chmodSync(configPath, 0o600);
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-parent-state");
        resetServer("epoch-cmd-parent", []);
        const fake = createFakePi({ sessionId: "cmd-parent" });
        mod.default(fake.pi);
        const responses = [
          { kind: "select", value: "Set notification level" },
          { kind: "select", value: "high" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(responses.length, 0);
        assert.equal(
          fs.statSync(parentDir).mode & 0o777,
          0o755,
          "existing parent directory mode must remain unchanged"
        );
        assert.equal(fs.statSync(configPath).mode & 0o777, 0o600);
        await fake.emit("session_shutdown", {});
      }

      // ui.notify throwing falls back to stderr without crashing.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-throw-state");
        const fake = createFakePi({ sessionId: "cmd-throw", notifyThrows: true });
        mod.default(fake.pi);
        const stderrBeforeThrow = stderrLines.length;
        await fake.runCommand("deltachat", "status");
        assert.equal(fake.notifications.length, 0);
        assert.ok(
          stderrLines
            .slice(stderrBeforeThrow)
            .some((m) => m.includes("Delta Chat bridge config")),
          "notify failure must fall back to stderr"
        );
      }

      // Credentials in a parseable config/env URL are stripped centrally,
      // warned without echo, and never shown in status.
      {
        clearBridgeEnv();
        const credUrl = baseUrl.replace("http://", "http://user:pass@");
        const sp = freshStatePath("cmd-cred-state");
        const configPath = writeConfigFile({
          url: credUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = sp;
        resetServer("epoch-cmd-cred", []);
        const fake = createFakePi({ sessionId: "cmd-cred" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => notificationMessages(fake).some((m) => m.includes("credentials are not supported")),
          "credential URL warning"
        );
        await fake.runCommand("deltachat", "status");
        const credStatus = notificationMessages(fake).join("\n");
        assert.ok(credStatus.includes(`url: ${baseUrl}`), "status shows credential-free URL");
        assert.ok(!credStatus.includes("user:pass"), "status must not echo URL credentials");
        assert.ok(
          !notificationMessages(fake).some((m) => m.includes("user:pass")),
          "notifications must not echo URL credentials"
        );
        assert.ok(
          !stderrLines.some((m) => m.includes("user:pass")),
          "stderr must not echo URL credentials"
        );
        await waitFor(
          () => state.inboxQueries.some((q) => q.chat_id === "42"),
          "stripped credential URL still polls normally"
        );
        await fake.emit("session_shutdown", {});

        // Malformed, query/fragment, scheme-less, or empty-userinfo URLs are
        // rejected centrally (polling disabled) without echoing credentials
        // or retargeting their query/host.
        const invalidCases = [
          ["http://user:secret@host:99999", "user:secret"],
          ["http://user:p@ss@host:99999", "p@ss"],
          ["user:pass@host", "user:pass"],
          ["//user:pass@host", "user:pass"],
          ["http://user:pa/ss@host", "user:pa/ss"],
          ["http://user:pa/ss@host?x=a@b", "user:pa/ss"],
          ["http://user:p?ss@host", "p?ss"],
          ["http://user:p#ss@host", "p#ss"],
          ["http://user:pass@host:99999?x=a@b", "user:pass"],
          ["http://user:pass@host:99999#x=a@b", "user:pass"],
          ["http://host:99999?x=a@b", "x=a@b"],
          ["http://host:badport?x=a@evil.example", "evil.example"],
          ["http://host:45x67?redirect=a@evil.example", "evil.example"],
          ["http://host:bad/path?x=a@b", "x=a@b"],
          ["http://localhost:45x67/?redirect=a@evil.example", "evil.example"],
          ["http://host/?x=1", "x=1"],
          ["http://host#", "http://host#"],
          ["http://@host", "@host"],
          ["http://host?", "http://host?"],
          ["http:/@host", "http:/@host"],
          ["http:///@host", "/@host"],
          ["http:host", "http:host"],
          ["http:/host", "http:/host"],
          ["http:///host", "http:///host"],
          ["http:\\host", "http:\\host"],
          ["http://host\n@evil.example", "evil.example"],
          ["http://host\r@evil.example", "evil.example"],
          ["http://host\t@evil.example", "evil.example"],
        ];
        for (const [rawUrl, secret] of invalidCases) {
          const badUrlConfig = writeConfigFile({
            url: rawUrl,
            token: TOKEN,
            chat_id: 42,
            poll_ms: 25,
          });
          process.env.DELTACHAT_BRIDGE_CONFIG = badUrlConfig;
          process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-cred-bad-state");
          const fake2 = createFakePi({ sessionId: "cmd-cred-bad" });
          mod.default(fake2.pi);
          await fake2.runCommand("deltachat", "status");
          const badStatus = notificationMessages(fake2).join("\n");
          assert.ok(
            badStatus.includes("url: invalid (polling disabled)"),
            `${rawUrl}: invalid URL status`
          );
          assert.ok(
            badStatus.includes("invalid bridge URL"),
            `${rawUrl}: invalid bridge URL warning`
          );
          assert.ok(
            !badStatus.includes(secret) &&
              !notificationMessages(fake2).some((m) => m.includes(secret)) &&
              !stderrLines.some((m) => m.includes(secret)),
            `${rawUrl}: URL credentials/query must never be echoed`
          );
          assert.ok(
            !badStatus.includes("url: http://evil.example") &&
              !badStatus.includes("url: http://b"),
            `${rawUrl}: query @ must not retarget host`
          );
        }

        // An invalid URL disables polling entirely (no fetch to any host).
        const blockedConfig = writeConfigFile({
          url: "http://user:secret@host:99999?x=a@evil.example",
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = blockedConfig;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-cred-blocked-state");
        resetServer("epoch-cmd-cred-blocked", []);
        const fakeBlocked = createFakePi({ sessionId: "cmd-cred-blocked" });
        mod.default(fakeBlocked.pi);
        await fakeBlocked.emit("session_start");
        await sleep(80);
        assert.equal(state.requests.length, 0, "invalid URL must not issue bridge requests");
        assert.ok(
          notificationMessages(fakeBlocked).some((m) => m.includes("invalid bridge URL")),
          "invalid URL session warning shown"
        );
        assert.ok(
          !notificationMessages(fakeBlocked).some((m) => m.includes("user:secret")),
          "invalid URL session warning must not echo credentials"
        );
        const stderrBeforeBlockedShutdown = stderrLines.length;
        await fakeBlocked.emit("session_shutdown", {});
        assert.equal(
          state.requests.length,
          0,
          "invalid URL session shutdown must not attempt unregister"
        );
        assert.ok(
          !stderrLines
            .slice(stderrBeforeBlockedShutdown)
            .some((m) => m.includes("unregister failed")),
          "invalid URL shutdown must not log unregister failure"
        );
      }

      // Async config lock: waits without blocking the event loop, then
      // reports lock failure; a dead-pid stale lock is recovered.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
        });
        fs.chmodSync(configPath, 0o600);
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-lock-state");
        resetServer("epoch-cmd-lock", []);
        const fake = createFakePi({ sessionId: "cmd-lock" });
        mod.default(fake.pi);
        const lockPath = writeLockDir(configPath, {
          pid: process.pid,
          nonce: "cfglive",
        });
        const before = fs.readFileSync(configPath, "utf8");
        const responses = [
          { kind: "select", value: "Set poll interval" },
          { kind: "input", value: "30" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        let ticked = false;
        const tickTimer = setTimeout(() => {
          ticked = true;
        }, 50);
        const started = Date.now();
        await fake.runCommand("deltachat", "");
        const elapsed = Date.now() - started;
        clearTimeout(tickTimer);
        assert.equal(responses.length, 0);
        assert.ok(ticked, "async config lock wait must keep the event loop responsive");
        assert.ok(elapsed >= 4000 && elapsed < 9000, `config lock timeout bounded, waited ${elapsed}ms`);
        assert.equal(fs.readFileSync(configPath, "utf8"), before, "locked config untouched");
        assert.ok(fs.statSync(lockPath).isDirectory(), "foreign config lock untouched");
        assert.ok(
          notificationMessages(fake).some((m) => m.includes("could not lock config file")),
          "config lock timeout reported"
        );
        fs.rmSync(lockPath, { recursive: true, force: true });

        // Dead-pid stale lock is recovered and the save succeeds.
        writeLockDir(configPath, { pid: deadPid(), nonce: "cfgdead" });
        const responses2 = [
          { kind: "select", value: "Set poll interval" },
          { kind: "input", value: "30" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses2.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(responses2.length, 0);
        const saved = JSON.parse(fs.readFileSync(configPath, "utf8"));
        assert.equal(saved.poll_ms, 30, "stale config lock recovered and save completed");
        assert.ok(
          !fs.readdirSync(path.dirname(configPath)).some((name) =>
            name.startsWith(`${path.basename(configPath)}.lock`)
          ),
          "no config lock/stale dir leftover"
        );
        await fake.emit("session_shutdown", {});
      }

      // Run capture state from a previous session must not leak into a new
      // session (stale assistant text or long-run timestamp).
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
          notify: "low",
          long_run_ms: 120,
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-stale-run-state");
        resetServer("epoch-cmd-stale-run", []);
        const fake = createFakePi({ sessionId: "cmd-stale-run" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await fake.emit("agent_start");
        await sleep(150);
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: "stale A text" }] },
        });
        await fake.emit("session_shutdown", {});

        // New session with no message_end must not post A's text.
        await fake.emit("session_start");
        await fake.emit("agent_settled", {});
        await sleep(60);
        assert.equal(state.sends.length, 0, "previous session text must not leak into new session");

        // Stale long-run timestamp must not make a new short run notify.
        await fake.emit("session_start");
        await fake.emit("agent_start");
        await sleep(150);
        await fake.emit("session_shutdown", {});
        await fake.emit("session_start");
        await fake.emit("agent_start");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: "D short reply" }] },
        });
        await fake.emit("agent_settled", {});
        await sleep(80);
        assert.equal(state.sends.length, 0, "previous session start time must not affect new session");
        await fake.emit("session_shutdown", {});
      }

      // Overlapping config saves serialize: the second waits for the first
      // restart and the final effective config keeps both changes.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
          notify: "low",
        });
        fs.chmodSync(configPath, 0o600);
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-overlap-state");
        resetServer("epoch-cmd-overlap", []);
        state.inboxDelayMs = 250;
        const fake = createFakePi({ sessionId: "cmd-overlap" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => state.inFlightInbox >= 1, "overlap initial delayed poll");
        const responses = [
          { kind: "select", value: "Set poll interval" },
          { kind: "input", value: "30" },
          { kind: "select", value: "Done" },
          { kind: "select", value: "Set notification level" },
          { kind: "select", value: "high" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        const cmd1 = fake.runCommand("deltachat", "");
        await waitFor(
          () => JSON.parse(fs.readFileSync(configPath, "utf8")).poll_ms === 30,
          "first overlap config saved"
        );
        const cmd2 = fake.runCommand("deltachat", "");
        await Promise.all([cmd1, cmd2]);
        assert.equal(responses.length, 0);
        const finalFile = JSON.parse(fs.readFileSync(configPath, "utf8"));
        assert.equal(finalFile.poll_ms, 30);
        assert.equal(finalFile.notify, "high");
        state.inboxDelayMs = 0;
        await fake.emit("agent_start");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: "overlap short reply" }] },
        });
        await fake.emit("agent_settled", {});
        await waitFor(() => state.sends.length === 1, "second save notify=high remains effective");
        assert.equal(state.sends[0].payload.text, "overlap short reply");
        await fake.emit("session_shutdown", {});
      }

      // Changing the bridge URL clears stored group/cursors for this session
      // instead of reusing an old group chat id against the new bridge;
      // token-only changes keep the stored group.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          lazy_group: true,
          poll_ms: 25,
        });
        fs.chmodSync(configPath, 0o600);
        const sp = freshStatePath("cmd-url-change-state");
        fs.writeFileSync(
          sp,
          JSON.stringify({
            version: 3,
            sessions: {
              "cmd-url-change": {
                targets: {
                  group: {
                    epoch: "epoch-cmd-url-change",
                    after: 5,
                    chat_id: 777,
                    name: "Old Group",
                  },
                },
                group: {
                  chat_id: 777,
                  name: "Old Group",
                  epoch: "epoch-cmd-url-change",
                  after: 5,
                },
                updated_at: Date.now(),
              },
            },
          }),
          { mode: 0o600 }
        );
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = sp;
        resetServer("epoch-cmd-url-change", []);
        const fake = createFakePi({ sessionId: "cmd-url-change", sessionName: "URL Change" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => state.inboxQueries.some((q) => q.chat_id === "777"),
          "stored old-bridge group polled"
        );
        const newUrl = `${baseUrl}/alt`;
        const responses = [
          { kind: "select", value: "Set bridge URL" },
          { kind: "input", value: newUrl },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(responses.length, 0);
        assert.ok(
          state.unregistrations.some((u) => u.chat_id === 777),
          "old bridge group unregistered on URL change"
        );
        const savedAfterUrl = readStateJson(sp);
        const entry = savedAfterUrl.sessions["cmd-url-change"];
        assert.equal(entry.group, undefined, "stored group cleared on URL change");
        assert.deepEqual(entry.targets, {}, "stored cursors cleared on URL change");
        assert.equal(entry.url, newUrl, "cleared entry records the new bridge URL");
        const queriesAfter = state.inboxQueries.length;
        await sleep(100);
        assert.equal(
          state.inboxQueries.length,
          queriesAfter,
          "old group chat id must not be polled after URL change"
        );
        assert.ok(
          !state.inboxQueries.slice(queriesAfter).some((q) => q.chat_id === "777"),
          "no reuse of old group id on new URL"
        );
        await fake.emit("session_shutdown", {});
      }

      // Token-only change keeps the stored group and cursors; a URL change
      // from an initially null config also clears stored state.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          lazy_group: true,
          poll_ms: 25,
        });
        fs.chmodSync(configPath, 0o600);
        const sp = freshStatePath("cmd-token-change-state");
        fs.writeFileSync(
          sp,
          JSON.stringify({
            version: 3,
            sessions: {
              "cmd-token-change": {
                targets: {
                  group: {
                    epoch: "epoch-cmd-token-change",
                    after: 5,
                    chat_id: 778,
                    name: "Kept Group",
                  },
                },
                group: {
                  chat_id: 778,
                  name: "Kept Group",
                  epoch: "epoch-cmd-token-change",
                  after: 5,
                },
                updated_at: Date.now(),
              },
            },
          }),
          { mode: 0o600 }
        );
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = sp;
        resetServer("epoch-cmd-token-change", []);
        const fake = createFakePi({ sessionId: "cmd-token-change", sessionName: "Token Change" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => state.inboxQueries.some((q) => q.chat_id === "778"),
          "stored group polled before token edit"
        );
        const queryCountBefore = state.inboxQueries.length;
        const regCountBefore = state.registrations.length;
        const regTokenCountBefore = state.registrationTokens.length;
        const rotatedToken = "rotated-secret-token";
        state.acceptedTokens.add(rotatedToken);
        const responses = [
          { kind: "select", value: "Set token" },
          { kind: "input", value: rotatedToken },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(responses.length, 0);
        const kept = readStateJson(sp).sessions["cmd-token-change"];
        assert.equal(kept.group.chat_id, 778, "token-only change keeps stored group");
        assert.equal(kept.targets.group.chat_id, 778, "token-only change keeps group cursor");
        assert.equal(kept.url, baseUrl, "token-only change keeps bridge URL");
        assert.equal(JSON.parse(fs.readFileSync(configPath, "utf8")).token, rotatedToken);
        assert.ok(
          state.unregistrations.some((u) => u.chat_id === 778),
          "token rotation unregisters old auth target then re-registers"
        );
        assert.ok(
          state.unregistrationTokens.includes(TOKEN),
          "old target unregistered with previous token"
        );
        await waitFor(
          () =>
            state.inboxQueries.length > queryCountBefore &&
            state.inboxQueries.some((q) => q.chat_id === "778") &&
            state.inboxAuthTokens.includes(rotatedToken) &&
            state.registrations
              .slice(regCountBefore)
              .some((r) => r.chat_id === 778) &&
            state.registrationTokens.slice(regTokenCountBefore).includes(rotatedToken),
          "stored group keeps polling/registering with rotated token"
        );
        await fake.emit("session_shutdown", {});

        // Null previous config (blank URL) + URL edit clears stored state.
        const blankConfig = writeConfigFile({ url: "   ", poll_ms: 25 });
        const spNull = freshStatePath("cmd-url-null-state");
        fs.writeFileSync(
          spNull,
          JSON.stringify({
            version: 3,
            sessions: {
              "cmd-url-null": {
                targets: {
                  group: {
                    epoch: "epoch-cmd-url-null",
                    after: 2,
                    chat_id: 779,
                    name: "Null Group",
                  },
                },
                group: {
                  chat_id: 779,
                  name: "Null Group",
                  epoch: "epoch-cmd-url-null",
                  after: 2,
                },
                updated_at: Date.now(),
              },
            },
          }),
          { mode: 0o600 }
        );
        process.env.DELTACHAT_BRIDGE_CONFIG = blankConfig;
        process.env.DELTACHAT_BRIDGE_STATE = spNull;
        resetServer("epoch-cmd-url-null", []);
        const fakeNull = createFakePi({ sessionId: "cmd-url-null" });
        mod.default(fakeNull.pi);
        const nullResponses = [
          { kind: "select", value: "Set bridge URL" },
          { kind: "input", value: baseUrl },
          { kind: "select", value: "Done" },
        ];
        fakeNull.setUiResponder(({ kind, title }) => {
          const next = nullResponses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fakeNull.runCommand("deltachat", "");
        assert.equal(nullResponses.length, 0);
        const clearedNull = readStateJson(spNull).sessions["cmd-url-null"];
        assert.equal(clearedNull.group, undefined, "null previous config URL change clears group");
        assert.deepEqual(clearedNull.targets, {}, "null previous config URL change clears cursors");
        await fakeNull.emit("session_shutdown", {});
      }

      // URL change state clear persists even if shutdown aborts the restart.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          lazy_group: true,
          poll_ms: 25,
        });
        fs.chmodSync(configPath, 0o600);
        const sp = freshStatePath("cmd-url-abort-state");
        fs.writeFileSync(
          sp,
          JSON.stringify({
            version: 3,
            sessions: {
              "cmd-url-abort": {
                targets: {
                  group: {
                    epoch: "epoch-cmd-url-abort",
                    after: 5,
                    chat_id: 780,
                    name: "Abort Group",
                  },
                },
                group: {
                  chat_id: 780,
                  name: "Abort Group",
                  epoch: "epoch-cmd-url-abort",
                  after: 5,
                },
                updated_at: Date.now(),
              },
            },
          }),
          { mode: 0o600 }
        );
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = sp;
        resetServer("epoch-cmd-url-abort", []);
        state.inboxDelayMs = 300;
        const fake = createFakePi({ sessionId: "cmd-url-abort", sessionName: "URL Abort" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => state.inboxQueries.some((q) => q.chat_id === "780"),
          "old group poll in flight before URL abort"
        );
        const newUrl = `${baseUrl}/alt`;
        const responses = [
          { kind: "select", value: "Set bridge URL" },
          { kind: "input", value: newUrl },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        const cmdPromise = fake.runCommand("deltachat", "");
        await waitFor(
          () => JSON.parse(fs.readFileSync(configPath, "utf8")).url === newUrl,
          "URL change saved before shutdown"
        );
        await fake.emit("session_shutdown", {});
        await cmdPromise;
        state.inboxDelayMs = 0;
        const afterAbort = readStateJson(sp).sessions["cmd-url-abort"];
        assert.equal(afterAbort.group, undefined, "URL change clear persists despite shutdown");
        assert.deepEqual(afterAbort.targets, {}, "URL change cursor clear persists despite shutdown");
      }

      // State entries recorded for a different bridge URL (including other
      // sessions) are ignored on load and the current session's stale entry
      // is cleared rather than reactivated if the URL changes back.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          lazy_group: true,
          poll_ms: 25,
        });
        fs.chmodSync(configPath, 0o600);
        const sp = freshStatePath("cmd-url-mismatch-state");
        fs.writeFileSync(
          sp,
          JSON.stringify({
            version: 3,
            sessions: {
              "cmd-url-mismatch": {
                targets: {
                  group: {
                    epoch: "epoch-cmd-url-mismatch",
                    after: 5,
                    chat_id: 781,
                    name: "Wrong URL Group",
                  },
                },
                group: {
                  chat_id: 781,
                  name: "Wrong URL Group",
                  epoch: "epoch-cmd-url-mismatch",
                  after: 5,
                },
                url: "http://other-bridge.invalid",
                updated_at: Date.now(),
              },
              "other-session": {
                targets: {
                  group: {
                    epoch: "epoch-cmd-url-mismatch",
                    after: 4,
                    chat_id: 782,
                    name: "Other Session Group",
                  },
                },
                group: {
                  chat_id: 782,
                  name: "Other Session Group",
                  epoch: "epoch-cmd-url-mismatch",
                  after: 4,
                },
                url: baseUrl,
                updated_at: Date.now(),
              },
            },
          }),
          { mode: 0o600 }
        );
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = sp;
        resetServer("epoch-cmd-url-mismatch", []);
        const fake = createFakePi({ sessionId: "cmd-url-mismatch", sessionName: "URL Mismatch" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await sleep(120);
        assert.equal(
          state.inboxQueries.length,
          0,
          "mismatched-URL stored group must not be polled"
        );
        const afterMismatch = readStateJson(sp);
        assert.equal(
          afterMismatch.sessions["cmd-url-mismatch"].group,
          undefined,
          "mismatched-URL entry cleared"
        );
        assert.deepEqual(
          afterMismatch.sessions["cmd-url-mismatch"].targets,
          {},
          "mismatched-URL cursors cleared"
        );
        assert.equal(
          afterMismatch.sessions["cmd-url-mismatch"].url,
          baseUrl,
          "cleared entry stamped with current URL"
        );
        assert.equal(
          afterMismatch.sessions["other-session"].group.chat_id,
          782,
          "other session entry preserved"
        );
        await fake.emit("session_shutdown", {});
      }

      // A settle arriving during a config restart waits for the new
      // generation and still sends its reply instead of being dropped.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
          notify: "high",
        });
        fs.chmodSync(configPath, 0o600);
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-settle-restart-state");
        resetServer("epoch-cmd-settle-restart", []);
        state.inboxDelayMs = 300;
        const fake = createFakePi({ sessionId: "cmd-settle-restart" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => state.inFlightInbox >= 1, "initial delayed inbox poll");
        const responses = [
          { kind: "select", value: "Set poll interval" },
          { kind: "input", value: "30" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        const cmdPromise = fake.runCommand("deltachat", "");
        await sleep(50);
        const settledPromise = (async () => {
          await fake.emit("agent_start");
          await fake.emit("message_end", {
            message: { role: "assistant", content: [{ type: "text", text: "restart settle reply" }] },
          });
          await fake.emit("agent_settled", {});
        })();
        await Promise.all([cmdPromise, settledPromise]);
        state.inboxDelayMs = 0;
        await waitFor(() => state.sends.length === 1, "settle reply sent after restart");
        assert.equal(state.sends[0].payload.text, "restart settle reply");
        assert.equal(state.sends[0].payload.chat_id, 42);
        await fake.emit("session_shutdown", {});
      }

      // A lazy-provisioning settle in flight when a config save starts is
      // awaited and completes (group kept, reply sent, no orphan cleanup).
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          poll_ms: 25,
          notify: "high",
        });
        fs.chmodSync(configPath, 0o600);
        const sp = freshStatePath("cmd-settle-group-state");
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = sp;
        resetServer("epoch-cmd-settle-group", []);
        state.sessionDelayMs = 300;
        const fake = createFakePi({ sessionId: "cmd-settle-group", sessionName: "Settle Group" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        const settledPromise = (async () => {
          await fake.emit("agent_start");
          await fake.emit("message_end", {
            message: { role: "assistant", content: [{ type: "text", text: "group settle reply" }] },
          });
          await fake.emit("agent_settled", {});
        })();
        await waitFor(() => state.inFlightSessions >= 1, "lazy provisioning in flight");
        const responses = [
          { kind: "select", value: "Set poll interval" },
          { kind: "input", value: "30" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        await settledPromise;
        state.sessionDelayMs = 0;
        await waitFor(() => state.sends.length === 1, "lazy group settle reply sent");
        assert.equal(state.sends[0].payload.text, "group settle reply");
        assert.equal(state.sessionCreations.length, 1, "single group provisioned across restart");
        assert.equal(state.sends[0].payload.chat_id, state.lastGroupChatId);
        assert.equal(state.unregistrations.length, 0, "in-flight group not unregistered as orphan");
        assert.ok(fs.existsSync(sp), "group state persisted after settle");
        await fake.emit("session_shutdown", {});
      }

      // A queued settle keeps its own run snapshot even when a new run
      // ends during the config-restart wait.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
          notify: "high",
        });
        fs.chmodSync(configPath, 0o600);
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-snap-state");
        resetServer("epoch-cmd-snap", []);
        state.inboxDelayMs = 300;
        const fake = createFakePi({ sessionId: "cmd-snap" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => state.inFlightInbox >= 1, "snap delayed poll");
        await fake.emit("agent_start");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: "queued old reply" }] },
        });
        const responses = [
          { kind: "select", value: "Set poll interval" },
          { kind: "input", value: "30" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        const cmdPromise = fake.runCommand("deltachat", "");
        await waitFor(
          () => JSON.parse(fs.readFileSync(configPath, "utf8")).poll_ms === 30,
          "snap config saved"
        );
        const firstSettle = fake.emit("agent_settled", {});
        await sleep(20);
        await fake.emit("agent_start");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: "new run reply" }] },
        });
        await Promise.all([cmdPromise, firstSettle]);
        state.inboxDelayMs = 0;
        await waitFor(
          () => state.sends.some((x) => x.payload.text === "queued old reply"),
          "queued settle sends old text"
        );
        assert.ok(
          !state.sends.some((x) => x.payload.text === "new run reply"),
          "new run text not stolen by queued settle"
        );
        await fake.emit("agent_settled", {});
        await waitFor(
          () => state.sends.some((x) => x.payload.text === "new run reply"),
          "second settle sends new run text"
        );
        assert.equal(state.sends.length, 2);
        await fake.emit("session_shutdown", {});
      }

      // Restart waits for an in-flight /send reply to finish before
      // completing the config apply.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
          notify: "high",
        });
        fs.chmodSync(configPath, 0o600);
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-sendwait-state");
        resetServer("epoch-cmd-sendwait", []);
        const fake = createFakePi({ sessionId: "cmd-sendwait" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        state.sendDelayMs = 800;
        await fake.emit("agent_start");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: "slow send reply" }] },
        });
        const settlePromise = fake.emit("agent_settled", {});
        await waitFor(() => state.inFlightSend >= 1, "send in flight");
        const responses = [
          { kind: "select", value: "Set poll interval" },
          { kind: "input", value: "30" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        let cmdResolved = false;
        let cmdSawSendResponses = null;
        const cmdPromise = fake.runCommand("deltachat", "").then(() => {
          cmdResolved = true;
          cmdSawSendResponses = state.sendResponses;
        });
        await waitFor(
          () => JSON.parse(fs.readFileSync(configPath, "utf8")).poll_ms === 30,
          "sendwait config saved"
        );
        await Promise.all([cmdPromise, settlePromise]);
        assert.equal(cmdResolved, true);
        assert.equal(
          cmdSawSendResponses,
          1,
          "restart waited for in-flight /send response before resolving"
        );
        assert.equal(state.inFlightSend, 0);
        assert.equal(state.sends.length, 1);
        assert.equal(state.sends[0].payload.text, "slow send reply");
        state.sendDelayMs = 0;
        await fake.emit("session_shutdown", {});
      }

      // Malformed/non-object config files are reported and never overwritten.
      for (const content of ["{ not json", "[]", "\"str\"", "null"]) {
        clearBridgeEnv();
        const malformedPath = path.join(
          os.tmpdir(),
          `deltachat-bridge-smoke-bad-config-${process.pid}-${++configCounter}.json`
        );
        fs.writeFileSync(malformedPath, content);
        createdStatePaths.push(malformedPath);
        process.env.DELTACHAT_BRIDGE_CONFIG = malformedPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("cmd-malformed-state");
        const fake = createFakePi({ sessionId: "cmd-malformed" });
        mod.default(fake.pi);
        const responses = [
          { kind: "select", value: "Set bridge URL" },
          { kind: "input", value: "http://127.0.0.1:9999" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(responses.length, 0);
        assert.equal(
          fs.readFileSync(malformedPath, "utf8"),
          content,
          `invalid config ${JSON.stringify(content)} must be preserved untouched`
        );
        assert.ok(
          notificationMessages(fake).some((m) => m.includes("not a valid JSON object")),
          "malformed config reported"
        );
      }
    }

    // ---------------------------------------------------------------------
    // Scenario V: global and per-session bridge connection toggles
    // ---------------------------------------------------------------------
    {
      const clearBridgeEnv = () => {
        for (const key of [
          ...TARGET_ENV_NAMES,
          "DELTACHAT_BRIDGE_URL",
          "DELTACHAT_BRIDGE_TOKEN",
          "DELTACHAT_BRIDGE_POLL_MS",
          "DELTACHAT_BRIDGE_NOTIFY",
          "DELTACHAT_BRIDGE_LONG_RUN_MS",
          "DELTACHAT_BRIDGE_CONFIG",
          "DELTACHAT_BRIDGE_ENABLED",
          "PI_DC_BRIDGE_ENABLED",
        ]) {
          delete process.env[key];
        }
      };

      // Global disabled in config: no bridge requests, injections, or sends;
      // enabling via direct command and menu resumes polling; disabling
      // unregisters and stops again.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
          enabled: false,
        });
        fs.chmodSync(configPath, 0o600);
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("toggle-global-state");
        resetServer("epoch-toggle-global", [
          { seq: 1, msg_id: 8101, text: "global enabled hello", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "toggle-global" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await sleep(80);
        assert.equal(state.requests.length, 0, "globally disabled session makes no requests");
        assert.equal(fake.injections.length, 0, "globally disabled session injects nothing");
        await fake.emit("agent_start");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: "must not send" }] },
        });
        await fake.emit("agent_settled", {});
        await sleep(40);
        assert.equal(state.sends.length, 0, "globally disabled session sends nothing");

        await fake.runCommand("deltachat", "status");
        const status = notificationMessages(fake).join("\n");
        assert.ok(status.includes("connection (global): disabled"), "status shows global disabled");
        assert.ok(status.includes("connection (session): enabled"), "status shows session enabled");

        await fake.runCommand("deltachat", "global on");
        assert.equal(JSON.parse(fs.readFileSync(configPath, "utf8")).enabled, true);
        await waitFor(
          () => fake.injections.some((i) => i.text === "global enabled hello"),
          "global enable polls and injects"
        );
        assert.ok(
          state.registrations.some((r) => r.chat_id === 42),
          "global enable registers target"
        );

        await fake.runCommand("deltachat", "global off");
        assert.equal(JSON.parse(fs.readFileSync(configPath, "utf8")).enabled, false);
        assert.ok(
          state.unregistrations.some((u) => u.chat_id === 42),
          "global disable unregisters target"
        );
        const reqAfterOff = state.requests.length;
        await sleep(80);
        assert.equal(state.requests.length, reqAfterOff, "global disable stops requests");
        await fake.runCommand("deltachat", "session on");
        assert.ok(
          notificationMessages(fake).some((m) => m.includes("enabled for this session (globally disabled)")),
          "session on reports globally disabled state"
        );
        assert.equal(state.requests.length, reqAfterOff, "globally disabled session on makes no requests");

        // Menu global toggle re-enables and polls a new message.
        state.messages.push({ seq: 2, msg_id: 8102, text: "menu global hello", sender: "alice@example.org" });
        const menuResponses = [
          { kind: "select", value: "Set global bridge connection" },
          { kind: "select", value: "Enabled" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = menuResponses.shift();
          assert.ok(next, `unexpected menu prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(menuResponses.length, 0);
        assert.equal(JSON.parse(fs.readFileSync(configPath, "utf8")).enabled, true);
        await waitFor(
          () => fake.injections.some((i) => i.text === "menu global hello"),
          "menu global enable polls and injects"
        );
        assert.equal(
          fake.injections.filter((i) => i.text === "global enabled hello").length,
          1,
          "global off/on preserves cursor without reinjecting seq 1"
        );
        await fake.emit("session_shutdown", {});
      }

      // Env enabled overrides file; invalid enabled warning disables.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
          enabled: true,
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("toggle-env-state");
        process.env.DELTACHAT_BRIDGE_ENABLED = "0";
        resetServer("epoch-toggle-env", [
          { seq: 1, msg_id: 8201, text: "env disabled message", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "toggle-env" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await sleep(80);
        assert.equal(state.requests.length, 0, "env enabled=0 disables connection");
        await fake.runCommand("deltachat", "status");
        const envStatus = notificationMessages(fake).join("\n");
        assert.ok(envStatus.includes("connection (global): disabled"));
        assert.ok(
          envStatus.includes("DELTACHAT_BRIDGE_ENABLED"),
          "status reports enabled env override"
        );
        await fake.emit("session_shutdown", {});

        process.env.DELTACHAT_BRIDGE_ENABLED = "maybe";
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("toggle-invalid-state");
        resetServer("epoch-toggle-invalid", []);
        const fakeInvalid = createFakePi({ sessionId: "toggle-invalid" });
        mod.default(fakeInvalid.pi);
        await fakeInvalid.emit("session_start");
        await waitFor(
          () => notificationMessages(fakeInvalid).some((m) => m.includes("invalid enabled setting")),
          "invalid enabled warning"
        );
        await fakeInvalid.runCommand("deltachat", "status");
        assert.ok(
          notificationMessages(fakeInvalid).some((m) => m.includes("connection (global): disabled")),
          "invalid enabled setting disables connection"
        );
        assert.equal(state.requests.length, 0);
        await fakeInvalid.emit("session_shutdown", {});
        delete process.env.DELTACHAT_BRIDGE_ENABLED;

        // Invalid enabled value in the config file also warns and disables.
        const badFileConfig = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
          enabled: "maybe",
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = badFileConfig;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("toggle-file-invalid-state");
        resetServer("epoch-toggle-file-invalid", [
          { seq: 1, msg_id: 8251, text: "file invalid message", sender: "alice@example.org" },
        ]);
        const fakeFileInvalid = createFakePi({ sessionId: "toggle-file-invalid" });
        mod.default(fakeFileInvalid.pi);
        await fakeFileInvalid.emit("session_start");
        await waitFor(
          () => notificationMessages(fakeFileInvalid).some((m) => m.includes("invalid enabled setting")),
          "invalid file enabled warning"
        );
        await fakeFileInvalid.runCommand("deltachat", "status");
        assert.ok(
          notificationMessages(fakeFileInvalid).some((m) => m.includes("connection (global): disabled")),
          "invalid file enabled setting disables connection"
        );
        assert.equal(state.requests.length, 0);
        await fakeFileInvalid.emit("session_shutdown", {});

        // File enabled aliases and the PI_DC_BRIDGE_ENABLED env alias.
        const aliasConfig = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
          bridge_enabled: false,
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = aliasConfig;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("toggle-alias-state");
        resetServer("epoch-toggle-alias", [
          { seq: 1, msg_id: 8261, text: "alias disabled", sender: "alice@example.org" },
        ]);
        const fakeAlias = createFakePi({ sessionId: "toggle-alias" });
        mod.default(fakeAlias.pi);
        await fakeAlias.emit("session_start");
        await sleep(60);
        assert.equal(state.requests.length, 0, "bridge_enabled:false disables connection");
        await fakeAlias.runCommand("deltachat", "status");
        assert.ok(
          notificationMessages(fakeAlias).join("\n").includes("connection (global): disabled"),
          "alias file enabled false shown in status"
        );
        await fakeAlias.emit("session_shutdown", {});

        const aliasCamelConfig = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
          bridgeEnabled: true,
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = aliasCamelConfig;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("toggle-env-alias-state");
        process.env.PI_DC_BRIDGE_ENABLED = "0";
        resetServer("epoch-toggle-env-alias", []);
        const fakeEnvAlias = createFakePi({ sessionId: "toggle-env-alias" });
        mod.default(fakeEnvAlias.pi);
        await fakeEnvAlias.emit("session_start");
        await sleep(60);
        assert.equal(state.requests.length, 0, "PI_DC_BRIDGE_ENABLED=0 disables connection");
        await fakeEnvAlias.runCommand("deltachat", "status");
        const envAliasStatus = notificationMessages(fakeEnvAlias).join("\n");
        assert.ok(envAliasStatus.includes("connection (global): disabled"));
        assert.ok(envAliasStatus.includes("PI_DC_BRIDGE_ENABLED"));
        await fakeEnvAlias.emit("session_shutdown", {});
        delete process.env.PI_DC_BRIDGE_ENABLED;

        const envTruthyConfig = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
          enabled: false,
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = envTruthyConfig;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("toggle-env-truthy-state");
        process.env.PI_DC_BRIDGE_ENABLED = "1";
        resetServer("epoch-toggle-env-truthy", [
          { seq: 1, msg_id: 8271, text: "env truthy enabled", sender: "alice@example.org" },
        ]);
        const fakeEnvTruthy = createFakePi({ sessionId: "toggle-env-truthy" });
        mod.default(fakeEnvTruthy.pi);
        await fakeEnvTruthy.emit("session_start");
        await waitFor(
          () => fakeEnvTruthy.injections.some((i) => i.text === "env truthy enabled"),
          "truthy env enable overrides file disabled"
        );
        await fakeEnvTruthy.emit("session_shutdown", {});
        delete process.env.PI_DC_BRIDGE_ENABLED;

        // Null config (blank URL) still reports persisted global disabled.
        const nullConfig = writeConfigFile({ url: "   ", enabled: false });
        process.env.DELTACHAT_BRIDGE_CONFIG = nullConfig;
        const fakeNullStatus = createFakePi({ sessionId: "toggle-null-status" });
        mod.default(fakeNullStatus.pi);
        await fakeNullStatus.runCommand("deltachat", "status");
        const nullStatus = notificationMessages(fakeNullStatus).join("\n");
        assert.ok(nullStatus.includes("not configured"));
        assert.ok(nullStatus.includes("connection (global): disabled"));

        // Session enabled message reflects invalid URL/target states.
        for (const [cfgObj, expected] of [
          [
            { url: "http://host:badport?x=1", token: TOKEN, chat_id: 42, poll_ms: 25 },
            "bridge URL invalid",
          ],
          [
            { url: baseUrl, token: TOKEN, chat_id: "bad", poll_ms: 25 },
            "target invalid",
          ],
        ]) {
          const badCfgPath = writeConfigFile(cfgObj);
          process.env.DELTACHAT_BRIDGE_CONFIG = badCfgPath;
          const fakeBadEnable = createFakePi({ sessionId: "toggle-bad-enable" });
          mod.default(fakeBadEnable.pi);
          await fakeBadEnable.runCommand("deltachat", "session on");
          assert.ok(
            notificationMessages(fakeBadEnable).some((m) => m.includes(expected)),
            `session on reports ${expected}`
          );
        }
      }

      // Per-session toggle: direct and menu toggles stop/resume polling and
      // registration; a new session_start resets the runtime toggle.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
          enabled: true,
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("toggle-session-state");
        resetServer("epoch-toggle-session", [
          { seq: 1, msg_id: 8301, text: "session before off", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "toggle-session" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injections.some((i) => i.text === "session before off"),
          "session baseline injection"
        );

        await fake.runCommand("deltachat", "session off");
        assert.ok(
          state.unregistrations.some((u) => u.chat_id === 42),
          "session disable unregisters target"
        );
        await fake.runCommand("deltachat", "status");
        const sessionStatus = notificationMessages(fake).join("\n");
        assert.ok(sessionStatus.includes("connection (global): enabled"));
        assert.ok(sessionStatus.includes("connection (session): disabled"));
        const reqAfterSessionOff = state.requests.length;
        state.messages.push({ seq: 2, msg_id: 8302, text: "must stay paused", sender: "alice@example.org" });
        await sleep(80);
        assert.equal(state.requests.length, reqAfterSessionOff, "session off stops polling");
        assert.ok(!fake.injections.some((i) => i.text === "must stay paused"));

        // Disabled session suppresses replies and clears stale run state.
        await fake.emit("agent_start");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: "disabled stale text" }] },
        });
        await fake.emit("agent_settled", {});
        await sleep(40);
        assert.equal(state.sends.length, 0, "session off suppresses settle sends");

        // A run that starts while disabled is ignored even if re-enabled
        // before its settle arrives.
        await fake.emit("agent_start");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: "re-enable leak text" }] },
        });

        await fake.runCommand("deltachat", "session on");
        await waitFor(
          () => fake.injections.some((i) => i.text === "must stay paused"),
          "session on resumes polling"
        );
        assert.equal(
          fake.injections.filter((i) => i.text === "session before off").length,
          1,
          "re-enable preserves cursor without reinjecting seq 1"
        );
        await fake.emit("agent_settled", {});
        await sleep(40);
        assert.equal(state.sends.length, 0, "disabled-period run must not send after re-enable");

        // A run that starts disabled stays suppressed even when its
        // message_end arrives after re-enable.
        await fake.runCommand("deltachat", "session off");
        await fake.emit("agent_start");
        await fake.runCommand("deltachat", "session on");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: "late message end text" }] },
        });
        await fake.emit("agent_settled", {});
        await sleep(40);
        assert.equal(
          state.sends.length,
          0,
          "disabled-start run suppressed through re-enable and late message_end"
        );

        // A run spanning a disable is also suppressed after re-enable.
        await fake.emit("agent_start");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: "spanning disable text" }] },
        });
        await fake.runCommand("deltachat", "session off");
        await fake.runCommand("deltachat", "session on");
        await fake.emit("agent_settled", {});
        await sleep(40);
        assert.equal(state.sends.length, 0, "run spanning disable suppressed after re-enable");

        // Session off during an in-flight injection drains the injection,
        // saves the cursor, and re-enable does not duplicate it.
        fake.setInjectionDelayMs(300);
        state.messages.push({ seq: 3, msg_id: 8303, text: "off race injection", sender: "alice@example.org" });
        await waitFor(
          () => fake.injectionStarts.some((i) => i.text === "off race injection"),
          "off race injection started"
        );
        await fake.runCommand("deltachat", "session off");
        fake.setInjectionDelayMs(0);
        assert.equal(
          fake.injections.filter((i) => i.text === "off race injection").length,
          1,
          "in-flight injection completes before session off returns"
        );
        await fake.runCommand("deltachat", "session on");
        await sleep(100);
        assert.equal(
          fake.injections.filter((i) => i.text === "off race injection").length,
          1,
          "re-enable does not duplicate the drained injection"
        );

        // Menu toggle off then on.
        const offResponses = [
          { kind: "select", value: "Disable bridge for this session" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = offResponses.shift();
          assert.ok(next, `unexpected menu prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(offResponses.length, 0);
        await fake.runCommand("deltachat", "status");
        assert.ok(
          notificationMessages(fake).join("\n").includes("connection (session): disabled"),
          "menu session off reflected in status"
        );
        const onResponses = [
          { kind: "select", value: "Enable bridge for this session" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = onResponses.shift();
          assert.ok(next, `unexpected menu prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(onResponses.length, 0);
        await fake.runCommand("deltachat", "status");
        assert.ok(
          notificationMessages(fake).join("\n").includes("connection (session): enabled"),
          "menu session on reflected in status"
        );

        // New session_start resets runtime session disable.
        await fake.runCommand("deltachat", "session off");
        state.messages.push({ seq: 4, msg_id: 8304, text: "new session resumes", sender: "alice@example.org" });
        await fake.emit("session_start");
        await waitFor(
          () => fake.injections.some((i) => i.text === "new session resumes"),
          "new session resets session toggle"
        );

        // A queued stale session-off task from the previous generation must
        // not disable the replacement session.
        state.sendDelayMs = 300;
        await fake.emit("agent_start");
        await fake.emit("message_end", {
          message: { role: "assistant", content: [{ type: "text", text: "hold send for off" }] },
        });
        const holdSettle = fake.emit("agent_settled", {});
        await waitFor(() => state.inFlightSend >= 1, "hold send in flight");
        const staleOff1 = fake.runCommand("deltachat", "session off");
        const staleOff2 = fake.runCommand("deltachat", "session off");
        await fake.emit("session_start");
        await Promise.all([staleOff1, staleOff2, holdSettle]);
        state.sendDelayMs = 0;
        await fake.runCommand("deltachat", "status");
        assert.ok(
          notificationMessages(fake).join("\n").includes("connection (session): enabled"),
          "queued stale session off must not disable replacement session"
        );
        state.messages.push({ seq: 5, msg_id: 8305, text: "replacement still polls", sender: "alice@example.org" });
        await waitFor(
          () => fake.injections.some((i) => i.text === "replacement still polls"),
          "replacement session still polls after stale session off"
        );
        await fake.emit("session_shutdown", {});
      }

      // A failed unregister during session off is retried on session on.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("toggle-off-retry-state");
        resetServer("epoch-toggle-off-retry", [
          { seq: 1, msg_id: 8351, text: "off retry baseline", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "toggle-off-retry" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injections.some((i) => i.text === "off retry baseline"),
          "off retry baseline injection"
        );
        state.failUnregister = true;
        await fake.runCommand("deltachat", "session off");
        state.failUnregister = false;
        const unregBeforeOn = state.unregistrations.length;
        await fake.runCommand("deltachat", "session on");
        await waitFor(
          () => state.unregistrations.length > unregBeforeOn,
          "session on retries failed pending unregister"
        );
        assert.equal(state.unregistrations[state.unregistrations.length - 1].chat_id, 42);
        await fake.emit("session_shutdown", {});
      }

      // Failed unregister during global off retries on global re-enable;
      // permanent 401 unregister failures are not retried.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("toggle-global-retry-state");
        resetServer("epoch-toggle-global-retry", [
          { seq: 1, msg_id: 8451, text: "global retry baseline", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "toggle-global-retry" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injections.some((i) => i.text === "global retry baseline"),
          "global retry baseline injection"
        );
        state.failUnregister = true;
        state.failUnregisterError = "upstream HTTP 404";
        await fake.runCommand("deltachat", "global off");
        state.failUnregister = false;
        state.failUnregisterError = "unregister boom";
        const unregBeforeOn = state.unregistrations.length;
        await fake.runCommand("deltachat", "global on");
        await waitFor(
          () => state.unregistrations.length > unregBeforeOn,
          "global on retries pending unregister"
        );
        assert.equal(state.unregistrations[state.unregistrations.length - 1].chat_id, 42);
        await fake.emit("session_shutdown", {});

        // Permanent 401 is dropped from pending retries.
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("toggle-global-401-state");
        resetServer("epoch-toggle-global-401", [
          { seq: 1, msg_id: 8452, text: "global 401 baseline", sender: "alice@example.org" },
        ]);
        const fake401 = createFakePi({ sessionId: "toggle-global-401" });
        mod.default(fake401.pi);
        await fake401.emit("session_start");
        await waitFor(
          () => fake401.injections.some((i) => i.text === "global 401 baseline"),
          "global 401 baseline injection"
        );
        state.failUnregister = true;
        state.failUnregisterStatus = 401;
        await fake401.runCommand("deltachat", "global off");
        state.failUnregister = false;
        state.failUnregisterStatus = 500;
        const attemptsAfterOff = state.unregistrations.length;
        await fake401.runCommand("deltachat", "global on");
        await sleep(80);
        assert.equal(
          state.unregistrations.length,
          attemptsAfterOff,
          "permanent 401 unregister failure is not retried"
        );
        await fake401.emit("session_shutdown", {});
      }

      // Inert session shutdown neither issues requests nor clears pending
      // unregisters.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("toggle-inert-pending-state");
        resetServer("epoch-toggle-inert-pending", [
          { seq: 1, msg_id: 8481, text: "inert pending baseline", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "toggle-inert-pending" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injections.some((i) => i.text === "inert pending baseline"),
          "inert pending baseline injection"
        );
        state.failUnregister = true;
        await fake.runCommand("deltachat", "global off");
        state.failUnregister = false;
        const attemptsBeforeInert = state.unregistrations.length;
        const reqBeforeInert = state.requests.length;
        fake.setSessionContext({ mode: "rpc" });
        await fake.emit("session_start");
        await fake.emit("session_shutdown", {});
        assert.equal(
          state.requests.length,
          reqBeforeInert,
          "inert shutdown makes no unregister requests"
        );
        assert.equal(state.unregistrations.length, attemptsBeforeInert);
      }

      // Direct toggles are rejected in non-UI sessions without touching config.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
          enabled: true,
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("toggle-noui-state");
        const before = fs.readFileSync(configPath, "utf8");
        const fake = createFakePi({ sessionId: "toggle-noui", hasUI: false });
        mod.default(fake.pi);
        const stderrBefore = stderrLines.length;
        for (const cmd of ["session off", "session on", "global off", "global on"]) {
          await fake.runCommand("deltachat", cmd);
        }
        assert.equal(fs.readFileSync(configPath, "utf8"), before);
        assert.equal(fake.notifications.length, 0);
        assert.equal(
          stderrLines
            .slice(stderrBefore)
            .filter((m) => m.includes("only in interactive TUI sessions")).length,
          4,
          "direct toggles rejected in hasUI false sessions"
        );
      }

      // A stale session_shutdown awaiting unregister must not re-enable a
      // replacement session that disabled itself meanwhile.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("toggle-shutdown-race-state");
        resetServer("epoch-toggle-shutdown-race", [
          { seq: 1, msg_id: 8491, text: "shutdown race baseline", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "toggle-shutdown-race" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injections.some((i) => i.text === "shutdown race baseline"),
          "shutdown race baseline injection"
        );
        state.unregisterDelayMs = 250;
        const oldShutdown = fake.emit("session_shutdown", {});
        await fake.emit("session_start");
        await fake.runCommand("deltachat", "session off");
        await oldShutdown;
        state.unregisterDelayMs = 0;
        await fake.runCommand("deltachat", "status");
        assert.ok(
          notificationMessages(fake).join("\n").includes("connection (session): disabled"),
          "stale shutdown must not re-enable replacement session"
        );
        await fake.emit("session_shutdown", {});
      }

      // Shutdown interrupted by a replacement session still remembers the
      // active target for later cleanup.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("toggle-shutdown-gen-state");
        resetServer("epoch-toggle-shutdown-gen", [
          { seq: 1, msg_id: 8495, text: "shutdown gen baseline", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "toggle-shutdown-gen" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injections.some((i) => i.text === "shutdown gen baseline"),
          "shutdown gen baseline injection"
        );
        state.failUnregister = true;
        const responses = [
          { kind: "select", value: "Set target" },
          { kind: "select", value: "Chat ID" },
          { kind: "input", value: "43" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(responses.length, 0);
        state.messages.push({ seq: 2, msg_id: 8496, text: "target 43 up", sender: "alice@example.org" });
        await waitFor(
          () => fake.injections.some((i) => i.text === "target 43 up"),
          "target 43 active"
        );
        await waitFor(
          () => state.registrations.some((r) => r.chat_id === 43),
          "target 43 registered"
        );
        state.failUnregister = false;
        state.unregisterDelayMs = 200;
        const oldShutdown = fake.emit("session_shutdown", {});
        fs.writeFileSync(
          configPath,
          JSON.stringify({ url: baseUrl, token: TOKEN, chat_id: 99, poll_ms: 25 })
        );
        await fake.emit("session_start");
        await oldShutdown;
        state.unregisterDelayMs = 0;
        const unregBeforeReplacementShutdown = state.unregistrations.length;
        await fake.emit("session_shutdown", {});
        const replacementShutdownUnregs = state.unregistrations.slice(
          unregBeforeReplacementShutdown
        );
        assert.ok(
          replacementShutdownUnregs.some((u) => u.chat_id === 43),
          "active target remembered across interrupted shutdown"
        );
      }

      // Failed unregister for an old target stays pending and is retried on
      // shutdown alongside the newly active target.
      {
        clearBridgeEnv();
        const configPath = writeConfigFile({
          url: baseUrl,
          token: TOKEN,
          chat_id: 42,
          poll_ms: 25,
        });
        process.env.DELTACHAT_BRIDGE_CONFIG = configPath;
        process.env.DELTACHAT_BRIDGE_STATE = freshStatePath("toggle-pending-unreg-state");
        resetServer("epoch-toggle-pending-unreg", [
          { seq: 1, msg_id: 8401, text: "target A hello", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "toggle-pending-unreg" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injections.some((i) => i.text === "target A hello"),
          "pending unregister baseline injection"
        );
        state.failUnregister = true;
        const responses = [
          { kind: "select", value: "Set target" },
          { kind: "select", value: "Chat ID" },
          { kind: "input", value: "99" },
          { kind: "select", value: "Done" },
        ];
        fake.setUiResponder(({ kind, title }) => {
          const next = responses.shift();
          assert.ok(next, `unexpected UI prompt: ${kind} ${title}`);
          assert.equal(next.kind, kind);
          return next.value;
        });
        await fake.runCommand("deltachat", "");
        assert.equal(responses.length, 0);
        state.messages.push({ seq: 2, msg_id: 8402, text: "target B hello", sender: "alice@example.org" });
        await waitFor(
          () => fake.injections.some((i) => i.text === "target B hello"),
          "new target B injects after failed old unregister"
        );
        await waitFor(
          () => state.registrations.some((r) => r.chat_id === 99),
          "new target B registers"
        );
        state.failUnregister = false;
        const unregBeforeShutdown = state.unregistrations.length;
        await fake.emit("session_shutdown", {});
        const shutdownUnregs = state.unregistrations.slice(unregBeforeShutdown);
        assert.ok(
          shutdownUnregs.some((u) => u.chat_id === 42),
          "shutdown retries pending old-target unregister"
        );
        assert.ok(
          shutdownUnregs.some((u) => u.chat_id === 99),
          "shutdown unregisters active new target"
        );
      }
    }

    assert.ok(
      stderrLines.every((line) => !line.includes(TOKEN)),
      "stderr must not contain the token"
    );
    assert.ok(
      allUiNotificationMessages.every((line) => !line.includes(TOKEN)),
      "UI notifications must not contain the token"
    );
  } finally {
    for (const dir of cleanupDirs) {
      try { fs.rmSync(dir, { recursive: true, force: true }); } catch { /* ignore */ }
    }
    for (const p of createdStatePaths) deleteStateFile(p);
    process.stderr.write = originalStderrWrite;
  }

  await new Promise((resolve) => server.close(resolve));
  process.stdout.write("extension smoke test passed\n");
}

main().catch((error) => {
  process.stderr.write(`${error && error.stack ? error.stack : String(error)}\n`);
  try {
    server.close();
  } catch {
    // ignore
  }
  process.exit(1);
});
