#!/usr/bin/env node
// Isolated smoke test for extensions/deltachat-bridge.ts.
// Runs a fake control API and a fake pi API, no real Delta Chat or model needed.

import assert from "node:assert/strict";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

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
      session: url.searchParams.get("session"),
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

function createFakePi() {
  const handlers = new Map();
  const injections = [];
  const injectionStarts = [];
  let failInjectionOnce = false;
  let injectionDelayMs = 0;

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

  const emit = async (event, payload) => {
    const handler = handlers.get(event);
    if (handler) await handler(payload);
  };

  return {
    pi,
    injections,
    injectionStarts,
    emit,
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
  "DELTACHAT_BRIDGE_SESSION",
  "PI_DC_BRIDGE_SESSION",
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

  if (overrides.session !== undefined) {
    process.env[overrides.sessionEnv || "DELTACHAT_BRIDGE_SESSION"] = overrides.session;
  }
  if (overrides.notify !== undefined) {
    process.env.DELTACHAT_BRIDGE_NOTIFY = overrides.notify;
  }
  if (overrides.longRunMs !== undefined) {
    process.env.DELTACHAT_BRIDGE_LONG_RUN_MS = String(overrides.longRunMs);
  }
}

function resetServer(epoch, messages = []) {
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
}

let configCounter = 0;
function writeConfigFile(obj) {
  const p = path.join(
    os.tmpdir(),
    `deltachat-bridge-smoke-config-${process.pid}-${++configCounter}.json`
  );
  fs.writeFileSync(p, JSON.stringify(obj));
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

async function exerciseTarget(mod, baseUrl, { label, envOverrides = {}, epoch, forceNullChatId = false, text }) {
  const question = text || `${label} question`;
  const reply = `${label} reply`;
  setEnv(baseUrl, envOverrides);
  resetServer(epoch, [{ seq: 1, msg_id: 401, text: question, sender: "alice@example.org" }]);
  state.forceNullChatId = forceNullChatId;
  const fake = createFakePi();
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

    // Not configured: stderr mentions both CHAT_ADDRESS and CHAT_ID.
    {
      setEnv(baseUrl, { chatId: null });
      resetServer("epoch-not-configured");
      const nc = createFakePi();
      mod.default(nc.pi);
      const before = stderrLines.length;
      await nc.emit("session_start");
      await waitFor(
        () => stderrLines.slice(before).some((l) => l.includes("not configured")),
        "not-configured stderr"
      );
      const line = stderrLines.slice(before).find((l) => l.includes("not configured"));
      assert.ok(line.includes("CHAT_ADDRESS"), line);
      assert.ok(line.includes("CHAT_ID"), line);
      await nc.emit("session_shutdown", {});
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
      const key = `chat_id:${CHAT_ID}|default`;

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
        version: 1,
        targets: { [key]: { epoch: "epoch-reload", after: 2 } },
      });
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
      assert.deepEqual(saved2.targets[key], { epoch: "epoch-reload-new", after: 1 });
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
    // Scenario I: named sessions via env, file keys, invalid fallback
    // ---------------------------------------------------------------------
    {
      const r = await exerciseTarget(mod, baseUrl, {
        label: "session env",
        epoch: "epoch-session-env",
        envOverrides: { session: " Work " },
      });
      assert.equal(r.queries[0].session, "work");
      assert.deepEqual(r.registrations, [{ chat_id: CHAT_ID, session: "work" }]);
      assert.deepEqual(r.unregistrations, [{ chat_id: CHAT_ID, session: "work" }]);
      assert.equal(r.sends[0].payload.session, "work");
      assert.equal(r.sends[0].payload.text, r.reply, "extension must not add the [session] prefix");
    }
    {
      const r = await exerciseTarget(mod, baseUrl, {
        label: "session alias env",
        epoch: "epoch-session-alias",
        envOverrides: { session: "Other", sessionEnv: "PI_DC_BRIDGE_SESSION" },
      });
      assert.equal(r.queries[0].session, "other");
      assert.deepEqual(r.registrations, [{ chat_id: CHAT_ID, session: "other" }]);
    }
    for (const key of ["session", "session_name", "sessionName"]) {
      const cfgPath = writeConfigFile({
        url: baseUrl,
        token: TOKEN,
        poll_ms: 25,
        [key]: " Work ",
      });
      const r = await exerciseTarget(mod, baseUrl, {
        label: `file session ${key}`,
        epoch: `epoch-session-file-${key}`,
        envOverrides: { configPath: cfgPath },
      });
      assert.equal(r.queries[0].session, "work", `file key ${key}`);
      assert.deepEqual(r.registrations, [{ chat_id: CHAT_ID, session: "work" }]);
      assert.equal(r.sends[0].payload.session, "work");
    }
    {
      // Explicit `default` counts as configured and is sent.
      const r = await exerciseTarget(mod, baseUrl, {
        label: "explicit default session",
        epoch: "epoch-session-default",
        envOverrides: { session: "default" },
      });
      assert.equal(r.queries[0].session, "default");
      assert.deepEqual(r.registrations, [{ chat_id: CHAT_ID, session: "default" }]);
      const saved = JSON.parse(fs.readFileSync(r.statePath, "utf8"));
      assert.deepEqual(Object.keys(saved.targets), [`chat_id:${CHAT_ID}|default`]);
    }
    {
      // Invalid session: warning plus legacy mode (no session field anywhere).
      const before = stderrLines.length;
      const r = await exerciseTarget(mod, baseUrl, {
        label: "invalid session",
        epoch: "epoch-session-invalid",
        envOverrides: { session: "bad name!" },
      });
      assert.ok(
        stderrLines.slice(before).some((l) => l.includes("ignoring invalid session name")),
        "invalid session must warn"
      );
      assert.equal(r.queries[0].session, null);
      assert.deepEqual(r.registrations, [{ chat_id: CHAT_ID }]);
      assert.deepEqual(r.unregistrations, [{ chat_id: CHAT_ID }]);
      assert.ok(!("session" in r.sends[0].payload), "legacy send must omit session");
    }

    // ---------------------------------------------------------------------
    // Scenario J: per-session default state files in one HOME do not clobber
    // ---------------------------------------------------------------------
    {
      const home = freshHomeDir("multi");
      const prevHome = process.env.HOME;
      const runDefaultPath = async (session, epoch, label) => {
        setEnv(baseUrl);
        delete process.env.DELTACHAT_BRIDGE_STATE;
        delete process.env.PI_DC_BRIDGE_STATE;
        process.env.HOME = home;
        if (session !== undefined) process.env.DELTACHAT_BRIDGE_SESSION = session;
        resetServer(epoch, [
          { seq: 1, msg_id: 1901, text: `${label} question`, sender: "alice@example.org" },
        ]);
        const fake = createFakePi();
        mod.default(fake.pi);
        await fake.emit("session_start");
        await waitFor(() => fake.injections.length === 1, `${label} injection`);
        const queries = state.inboxQueries.map((q) => ({ ...q }));
        await fake.emit("session_shutdown", {});
        return { fake, queries };
      };
      try {
        const agentDir = path.join(home, ".pi", "agent");
        const workState = path.join(agentDir, "deltachat-bridge-state.work.json");
        const otherState = path.join(agentDir, "deltachat-bridge-state.other.json");
        const defaultState = path.join(agentDir, "deltachat-bridge-state.default.json");

        const w = await runDefaultPath("work", "epoch-home-work", "work home");
        assert.equal(w.queries[0].session, "work");
        assert.ok(fs.existsSync(workState), "work session state file");
        const workContent = fs.readFileSync(workState, "utf8");
        assert.deepEqual(JSON.parse(workContent).targets, {
          [`chat_id:${CHAT_ID}|work`]: { epoch: "epoch-home-work", after: 1 },
        });

        const o = await runDefaultPath("other", "epoch-home-other", "other home");
        assert.equal(o.queries[0].session, "other");
        assert.ok(fs.existsSync(otherState), "other session state file");
        assert.equal(
          fs.readFileSync(workState, "utf8"),
          workContent,
          "other session must not clobber work state"
        );
        assert.deepEqual(JSON.parse(fs.readFileSync(otherState, "utf8")).targets, {
          [`chat_id:${CHAT_ID}|other`]: { epoch: "epoch-home-other", after: 1 },
        });

        const d = await runDefaultPath(undefined, "epoch-home-default", "default home");
        assert.equal(d.queries[0].session, null);
        assert.ok(fs.existsSync(defaultState), "legacy session state file");
        assert.deepEqual(JSON.parse(fs.readFileSync(defaultState, "utf8")).targets, {
          [`chat_id:${CHAT_ID}|default`]: { epoch: "epoch-home-default", after: 1 },
        });
      } finally {
        if (prevHome === undefined) delete process.env.HOME;
        else process.env.HOME = prevHome;
        delete process.env.DELTACHAT_BRIDGE_SESSION;
      }
    }

    // ---------------------------------------------------------------------
    // Scenario K: legacy default state file migrates to per-session file
    // ---------------------------------------------------------------------
    {
      const home = freshHomeDir("legacy");
      const prevHome = process.env.HOME;
      const agentDir = path.join(home, ".pi", "agent");
      fs.mkdirSync(agentDir, { recursive: true });
      fs.writeFileSync(
        path.join(agentDir, "deltachat-bridge-state.json"),
        JSON.stringify({
          version: 1,
          targets: { [`chat_id:${CHAT_ID}`]: { epoch: "epoch-legacy-migrate", after: 1 } },
        })
      );
      try {
        setEnv(baseUrl);
        delete process.env.DELTACHAT_BRIDGE_STATE;
        delete process.env.PI_DC_BRIDGE_STATE;
        delete process.env.DELTACHAT_BRIDGE_SESSION;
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
        assert.equal(state.inboxQueries[0].session, null);
        await sleep(60);
        assert.deepEqual(fake.injections.map((i) => i.text), ["new legacy message"]);
        await fake.emit("session_shutdown", {});
        const migrated = path.join(agentDir, "deltachat-bridge-state.default.json");
        assert.ok(fs.existsSync(migrated), "legacy state must migrate to per-session default file");
        assert.deepEqual(JSON.parse(fs.readFileSync(migrated, "utf8")).targets, {
          [`chat_id:${CHAT_ID}|default`]: { epoch: "epoch-legacy-migrate", after: 2 },
        });
      } finally {
        if (prevHome === undefined) delete process.env.HOME;
        else process.env.HOME = prevHome;
      }
    }

    // ---------------------------------------------------------------------
    // Scenario L: explicit shared state file keeps per-session keys under
    // sequential use (processes run one after another here; concurrent
    // processes sharing one explicit path can clobber each other, so use
    // distinct paths per process); legacy keys without a suffix resume
    // as `default`
    // ---------------------------------------------------------------------
    {
      const sp = freshStatePath("shared");
      await exerciseTarget(mod, baseUrl, {
        label: "shared work",
        epoch: "epoch-shared",
        envOverrides: { session: "work", statePath: sp },
      });
      await exerciseTarget(mod, baseUrl, {
        label: "shared other",
        epoch: "epoch-shared",
        envOverrides: { session: "other", statePath: sp },
      });
      const saved = JSON.parse(fs.readFileSync(sp, "utf8"));
      assert.deepEqual(saved.targets[`chat_id:${CHAT_ID}|work`], { epoch: "epoch-shared", after: 1 });
      assert.deepEqual(saved.targets[`chat_id:${CHAT_ID}|other`], { epoch: "epoch-shared", after: 1 });

      const sp2 = writeStateFile({
        version: 1,
        targets: { [`chat_id:${CHAT_ID}`]: { epoch: "epoch-explicit-legacy", after: 1 } },
      });
      setEnv(baseUrl, { statePath: sp2 });
      resetServer("epoch-explicit-legacy", [
        { seq: 2, msg_id: 2101, text: "explicit legacy resumed", sender: "alice@example.org" },
      ]);
      const fake = createFakePi();
      mod.default(fake.pi);
      await fake.emit("session_start");
      await waitFor(
        () => fake.injections.some((i) => i.text === "explicit legacy resumed"),
        "explicit legacy key injection"
      );
      assert.equal(state.inboxQueries[0].after, "1");
      await fake.emit("session_shutdown", {});
      assert.deepEqual(JSON.parse(fs.readFileSync(sp2, "utf8")).targets, {
        [`chat_id:${CHAT_ID}|default`]: { epoch: "epoch-explicit-legacy", after: 2 },
      });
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
