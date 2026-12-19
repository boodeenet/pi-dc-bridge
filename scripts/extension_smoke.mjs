#!/usr/bin/env node
// Isolated smoke test for extensions/deltachat-bridge.ts.
// Runs a fake control API and a fake pi API, no real Delta Chat or model needed.

import assert from "node:assert/strict";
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
  sends: [],
};

const server = http.createServer((req, res) => {
  const url = new URL(req.url, "http://127.0.0.1");
  const authorized = req.headers.authorization === `Bearer ${TOKEN}`;

  if (url.pathname === "/inbox" && req.method === "GET") {
    state.inboxRequests.push(Number(url.searchParams.get("after")));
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
    const after = Number(url.searchParams.get("after") ?? "0");
    const chatId = Number(url.searchParams.get("chat_id"));
    const messages = state.messages.filter((m) => m.seq > after);
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ chat_id: chatId, epoch: state.epoch, messages }));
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
      res.end(JSON.stringify({ ok: true, chat_id: payload.chat_id, message_id: state.sends.length }));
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
  let failInjectionOnce = false;

  const pi = {
    on(event, handler) {
      handlers.set(event, handler);
    },
    sendUserMessage(text, options) {
      if (failInjectionOnce) {
        failInjectionOnce = false;
        throw new Error("inject boom");
      }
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
    emit,
    failNextInjection() {
      failInjectionOnce = true;
    },
  };
}

function setEnv(baseUrl, overrides = {}) {
  process.env.DELTACHAT_BRIDGE_URL = baseUrl;
  process.env.DELTACHAT_BRIDGE_TOKEN = TOKEN;
  process.env.DELTACHAT_BRIDGE_CHAT_ID = String(CHAT_ID);
  process.env.DELTACHAT_BRIDGE_POLL_MS = "25";
  process.env.DELTACHAT_BRIDGE_CONFIG = path.join(
    os.tmpdir(),
    `deltachat-bridge-smoke-missing-${process.pid}.json`
  );

  for (const key of ["DELTACHAT_BRIDGE_NOTIFY", "DELTACHAT_BRIDGE_LONG_RUN_MS"]) {
    delete process.env[key];
  }

  if (overrides.notify !== undefined) {
    process.env.DELTACHAT_BRIDGE_NOTIFY = overrides.notify;
  }
  if (overrides.longRunMs !== undefined) {
    process.env.DELTACHAT_BRIDGE_LONG_RUN_MS = String(overrides.longRunMs);
  }
}

function resetServer(epoch, messages = []) {
  state.epoch = epoch;
  state.messages = messages;
  state.failInbox = false;
  state.inboxRequests.length = 0;
  state.sends.length = 0;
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

    assert.ok(
      stderrLines.every((line) => !line.includes(TOKEN)),
      "stderr must not contain the token"
    );
  } finally {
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
