#!/usr/bin/env node
// Isolated smoke test for extensions/deltachat-bridge.ts.
// Runs a fake control API and a fake pi API, no real Delta Chat or model needed.

import assert from "node:assert/strict";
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
  sessionJoinQr: null,
  sessionDelayMs: 0,
  inFlightSessions: 0,
  nextGroupChatId: 555,
  lastGroupChatId: null,
};

const server = http.createServer((req, res) => {
  const url = new URL(req.url, "http://127.0.0.1");
  const authorized = req.headers.authorization === `Bearer ${TOKEN}`;

  if (url.pathname === "/inbox" && req.method === "GET") {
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
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ chat_id: chatId, epoch: state.epoch, messages }));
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
        state.unregistrations.push(payload);
        respond();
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
      res.writeHead(200, { "content-type": "application/json" });
      res.end(
        JSON.stringify({
          ok: true,
          chat_id: payload.chat_id ?? state.addressChatId ?? null,
          message_id: state.sends.length,
        })
      );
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

function createFakePi(ctxOpts = {}) {
  const handlers = new Map();
  const injections = [];
  const notifications = [];
  const injectionStarts = [];
  let failInjectionOnce = false;
  let injectionDelayMs = 0;
  const sessionCtx = {
    sessionId: "smoke-session-1",
    sessionName: undefined,
    cwd: "/tmp/smoke-project",
    ...ctxOpts,
  };

  const makeCtx = () => ({
    cwd: sessionCtx.cwd,
    ui: {
      notify(message, kind) {
        notifications.push({ message, kind });
      },
    },
    sessionManager: {
      getSessionId: () => sessionCtx.sessionId,
      getSessionName: () => sessionCtx.sessionName,
      getCwd: () => sessionCtx.cwd,
    },
  });

  const pi = {
    on(event, handler) {
      handlers.set(event, handler);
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
    injections,
    notifications,
    injectionStarts,
    emit,
    makeCtx,
    setSessionContext(patch) { Object.assign(sessionCtx, patch); },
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
    fs.unlinkSync(`${p}.lock`);
  } catch {
    // ignore missing/already-cleaned lock files
  }
  try {
    const dir = path.dirname(p);
    const base = path.basename(p);
    for (const name of fs.readdirSync(dir)) {
      if (name.startsWith(`${base}.tmp-`)) {
        try {
          fs.unlinkSync(path.join(dir, name));
        } catch {
          // ignore
        }
      }
    }
  } catch {
    // ignore
  }
}


function assertNoLockOrTmpLeftovers(statePath, label = "state") {
  assert.equal(fs.existsSync(`${statePath}.lock`), false, `${label}: no leftover lock file`);
  const dir = path.dirname(statePath);
  const base = path.basename(statePath);
  assert.ok(
    !fs.readdirSync(dir).some((n) => n.startsWith(`${base}.tmp-`)),
    `${label}: no leftover temp state file`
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
  state.failSessions = false;
  state.sessionJoinQr = null;
  state.sessionDelayMs = 0;
  state.inFlightSessions = 0;
  state.lastGroupChatId = null;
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

async function exerciseTarget(mod, baseUrl, { label, envOverrides = {}, epoch, forceNullChatId = false, text, sessionContext }) {
  const question = text || `${label} question`;
  const reply = `${label} reply`;
  setEnv(baseUrl, envOverrides);
  resetServer(epoch, [{ seq: 1, msg_id: 401, text: question, sender: "alice@example.org" }]);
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
      () => stderrLines.some((line) => line.includes("inject failed")),
      "stderr injection failure"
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

    // Bridge outage is logged once per outage, without secrets, and polling recovers.
    const pollFailureLines = () => stderrLines.filter((line) => line.includes("inbox poll failed"));
    state.failInbox = true;
    await waitFor(() => pollFailureLines().length >= 1, "stderr outage failure");
    await sleep(120);
    assert.equal(pollFailureLines().length, 1, "repeated poll failures must be logged once");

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
      assert.deepEqual(JSON.parse(content), {
        version: 3,
        sessions: {
          "smoke-session-1": {
            targets: { [key]: { epoch: "epoch-reload", after: 2 } },
          },
        },
      });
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
        setEnv(baseUrl, { chatId: null, ...envOverrides });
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
        setEnv(baseUrl, { chatId: null, statePath: sp });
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
        setEnv(baseUrl, { chatId: null, statePath: sp });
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

      // join_qr on creation is surfaced via stderr + ctx.ui.notify (no token),
      // and is not re-surfaced when the stored group is reused.
      {
        const sp = freshStatePath("group-joinqr");
        setEnv(baseUrl, { chatId: null, statePath: sp });
        resetServer("epoch-group-joinqr", [
          { seq: 1, msg_id: 3051, text: "joinqr hello", sender: "alice@example.org" },
        ]);
        state.sessionJoinQr = "delta://join/invite-code-123";
        const fake = createFakePi({ sessionId: "grp-joinqr", sessionName: "Invite Group" });
        mod.default(fake.pi);
        const before = stderrLines.length;
        await fake.emit("session_start");
        await waitFor(() => fake.injections.some((i) => i.text === "joinqr hello"), "join_qr injection");
        await waitFor(
          () => stderrLines.slice(before).some((l) => l.includes("delta://join/invite-code-123")),
          "join_qr stderr"
        );
        const line = stderrLines.slice(before).find((l) => l.includes("delta://join/invite-code-123"));
        assert.ok(line.includes("Invite Group"), "invite log includes group name");
        assert.ok(
          line.includes(String(state.lastGroupChatId)),
          "invite log includes chat_id"
        );
        assert.ok(!line.includes(TOKEN), "invite log must not leak token");
        assert.ok(
          fake.notifications.some(
            (n) =>
              n.message.includes("delta://join/invite-code-123") &&
              n.message.includes("Invite Group") &&
              !n.message.includes(TOKEN)
          ),
          "invite surfaced via ctx.ui.notify without token"
        );
        assert.ok(!fs.readFileSync(sp, "utf8").includes(TOKEN));
        await fake.emit("session_shutdown", {});

        // Reload reuses the stored group: no /sessions call, no re-surface.
        state.sessionCreations.length = 0;
        state.messages = [
          { seq: 1, msg_id: 3051, text: "joinqr hello", sender: "alice@example.org" },
          { seq: 2, msg_id: 3052, text: "joinqr second", sender: "alice@example.org" },
        ];
        setEnv(baseUrl, { chatId: null, statePath: sp });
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
        assert.equal(fake2.notifications.length, 0, "no notify on reuse");
        await fake2.emit("session_shutdown", {});
      }

      // Provisioning failure: logged (redacted), no poll of undefined target, retries.
      {
        const sp = freshStatePath("group-fail");
        setEnv(baseUrl, { chatId: null, statePath: sp });
        resetServer("epoch-group-fail", [
          { seq: 1, msg_id: 3101, text: "after provision", sender: "alice@example.org" },
        ]);
        state.failSessions = true;
        const fake = createFakePi({ sessionId: "grp-fail", sessionName: "Fail Group" });
        mod.default(fake.pi);
        const before = stderrLines.length;
        await fake.emit("session_start");
        await waitFor(
          () => stderrLines.slice(before).some((l) => l.includes("create session group failed")),
          "provisioning failure log"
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
        setEnv(baseUrl, { chatId: null, statePath: sp });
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
        const before = stderrLines.length;
        await fake.emit("session_start");
        await sleep(130);
        assert.equal(state.sessionCreations.length, 0, `${label}: must not call POST /sessions`);
        assert.equal(state.inboxQueries.length, 0, `${label}: polling must be disabled`);
        assert.ok(
          stderrLines.slice(before).some((l) => l.includes("invalid explicit bridge target")),
          `${label}: clear stderr warning required`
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
          setEnv(baseUrl, { chatId: null });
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

        // Sanitized session id: traversal separators become underscores
        // as a key inside the single file (no separate/traversal file).
        const g3 = await runGroup("../evil/session!", "epoch-home-g3", "three");
        assert.equal(g3.creations.length, 1);
        assert.notEqual(g3.chatId, g1.chatId);
        assert.notEqual(g3.chatId, g2.chatId);
        saved = readStateJson(stateFile);
        assert.ok(saved.sessions["_evil_session_"], "sanitized session key in sessions map");
        assert.equal(saved.sessions["_evil_session_"].group.chat_id, g3.chatId);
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
        setEnv(baseUrl, { chatId: null });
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
        assert.equal(
          saved.sessions["other-sess"].group.chat_id,
          702,
          "component sibling must import under its component key"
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
        setEnv(baseUrl, { chatId: null });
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
        assert.equal(saved2.sessions["other-sess"].group.chat_id, 702);
        assert.equal(saved2.sessions["default-migrated-one"].group.chat_id, 701);
      } finally {
        if (prevHome === undefined) delete process.env.HOME;
        else process.env.HOME = prevHome;
      }
    }

    // ---------------------------------------------------------------------
    // Scenario K4: `.default.json` does NOT map onto a current session
    // that already has a v3 entry (existing entry wins, sibling left)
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
        assert.ok(fs.existsSync(defaultPath), "unimported .default.json sibling is left in place");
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
      // Stale lock by old mtime (live pid): recovered, state written v3,
      // lock cleaned up, mode 0600, no token.
      {
        const sp = freshStatePath("lock-stale-mtime");
        const lockPath = `${sp}.lock`;
        fs.writeFileSync(lockPath, String(process.pid), { mode: 0o600 });
        const old = new Date(Date.now() - 60000);
        fs.utimesSync(lockPath, old, old);
        setEnv(baseUrl, { statePath: sp });
        resetServer("epoch-lock-stale-mtime", [
          { seq: 1, msg_id: 2501, text: "stale mtime lock message", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "lock-stale-mtime" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injections.some((i) => i.text === "stale mtime lock message"),
          "stale mtime lock injection"
        );
        await fake.emit("session_shutdown", {});
        const saved = readStateJson(sp);
        assert.equal(saved.version, 3);
        assert.equal(saved.sessions["lock-stale-mtime"].targets[`chat_id:${CHAT_ID}`].after, 1);
        assert.equal(fs.statSync(sp).mode & 0o777, 0o600);
        assert.ok(!fs.readFileSync(sp, "utf8").includes(TOKEN));
        assertNoLockOrTmpLeftovers(sp, "stale-mtime lock state");
      }

      // Stale lock by dead pid (fresh mtime): recovered the same way.
      {
        const sp = freshStatePath("lock-stale-pid");
        const lockPath = `${sp}.lock`;
        const child = spawnSync(process.execPath, ["-e", ""], { stdio: "ignore" });
        assert.ok(Number.isInteger(child.pid) && child.pid > 0, "spawnSync must report a pid");
        fs.writeFileSync(lockPath, String(child.pid), { mode: 0o600 });
        setEnv(baseUrl, { statePath: sp });
        resetServer("epoch-lock-stale-pid", [
          { seq: 1, msg_id: 2502, text: "stale pid lock message", sender: "alice@example.org" },
        ]);
        const fake = createFakePi({ sessionId: "lock-stale-pid" });
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(
          () => fake.injections.some((i) => i.text === "stale pid lock message"),
          "stale pid lock injection"
        );
        await fake.emit("session_shutdown", {});
        const saved = readStateJson(sp);
        assert.equal(saved.version, 3);
        assert.equal(saved.sessions["lock-stale-pid"].targets[`chat_id:${CHAT_ID}`].after, 1);
        assertNoLockOrTmpLeftovers(sp, "stale-pid lock state");
      }

      // Bounded wait: a fresh lock owned by a live pid is not stolen; the
      // load gives up after ~5s (path-only log), proceeds safely without
      // removing the foreign lock, and provisioning of an undefined
      // target keeps failing without polling. (Group mode with failing
      // /sessions avoids any save, so only the load wait is exercised.)
      {
        const sp = freshStatePath("lock-bounded");
        const lockPath = `${sp}.lock`;
        fs.writeFileSync(lockPath, String(process.pid), { mode: 0o600 });
        setEnv(baseUrl, { chatId: null, statePath: sp });
        resetServer("epoch-lock-bounded", [
          { seq: 1, msg_id: 2503, text: "must not inject under foreign lock", sender: "alice@example.org" },
        ]);
        state.failSessions = true;
        const fake = createFakePi({ sessionId: "lock-bounded", sessionName: "Bounded" });
        mod.default(fake.pi);
        const before = stderrLines.length;
        const startedAt = Date.now();
        await fake.emit("session_start");
        const elapsed = Date.now() - startedAt;
        assert.ok(elapsed >= 4000, `bounded lock wait must wait (~5s), waited ${elapsed}ms`);
        assert.ok(elapsed < 9000, `bounded lock wait must give up, waited ${elapsed}ms`);
        await waitFor(
          () => stderrLines.slice(before).some((l) => l.includes("create session group failed")),
          "bounded lock provisioning failure"
        );
        assert.equal(state.inboxQueries.length, 0, "must not poll an undefined target");
        assert.equal(fake.injections.length, 0);
        await fake.emit("session_shutdown", {});
        assert.ok(fs.existsSync(lockPath), "foreign lock must not be removed by a session that never acquired it");
        assert.ok(fs.readFileSync(lockPath, "utf8").includes(String(process.pid)), "foreign lock content untouched");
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
          setEnv(baseUrl, { chatId: null, statePath: sp });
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

    assert.ok(
      stderrLines.every((line) => !line.includes(TOKEN)),
      "stderr must not contain the token"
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
