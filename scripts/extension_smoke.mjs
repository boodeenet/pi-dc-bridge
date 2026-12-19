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

async function main() {
  const port = await listen();
  const baseUrl = `http://127.0.0.1:${port}`;

  process.env.DELTACHAT_BRIDGE_URL = baseUrl;
  process.env.DELTACHAT_BRIDGE_TOKEN = TOKEN;
  process.env.DELTACHAT_BRIDGE_CHAT_ID = String(CHAT_ID);
  process.env.DELTACHAT_BRIDGE_POLL_MS = "25";
  process.env.DELTACHAT_BRIDGE_CONFIG = path.join(
    os.tmpdir(),
    `deltachat-bridge-smoke-missing-${process.pid}.json`
  );

  const handlers = new Map();
  const injections = [];
  let failInjectionOnce = false;

  const fakePi = {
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
    mod.default(fakePi);

    // 1. Incoming inbox messages are injected in order with steer delivery.
    state.messages = [
      { seq: 1, msg_id: 101, text: "first from dc", sender: "alice@example.org" },
      { seq: 2, msg_id: 102, text: "second from dc", sender: "alice@example.org" },
    ];

    await emit("session_start");
    await waitFor(() => injections.length === 2, "initial inbox injection");

    assert.deepEqual(
      injections.map((i) => i.text),
      ["first from dc", "second from dc"]
    );
    assert.deepEqual(injections[0].options, { deliverAs: "steer" });
    assert.deepEqual(injections[1].options, { deliverAs: "steer" });
    assert.ok(state.inboxRequests.includes(0));
    await waitFor(() => state.inboxRequests.includes(2), "after cursor advance");
    await sleep(90);
    assert.equal(injections.length, 2, "polling must be idempotent");

    // 2. Failed injection does not advance `after`; the message is retried.
    state.messages.push({ seq: 3, msg_id: 103, text: "retry me", sender: "alice@example.org" });
    failInjectionOnce = true;
    await waitFor(() => injections.some((i) => i.text === "retry me"), "retried injection");
    await waitFor(
      () => stderrLines.some((line) => line.includes("inject failed")),
      "stderr injection failure"
    );
    assert.equal(injections.filter((i) => i.text === "retry me").length, 1);
    await waitFor(() => state.inboxRequests.includes(3), "cursor after retry");

    // 3. One settle produces one /send for the latest assistant text; empty skipped.
    await emit("message_end", {
      message: {
        role: "assistant",
        content: [
          { type: "thinking", thinking: "hidden" },
          { type: "text", text: "reply from assistant" },
        ],
      },
    });
    await emit("agent_settled", {});
    await waitFor(() => state.sends.length === 1, "assistant reply send");

    assert.equal(state.sends[0].payload.chat_id, CHAT_ID);
    assert.equal(state.sends[0].payload.text, "reply from assistant");
    assert.equal(state.sends[0].authorized, true);

    await emit("agent_settled", {});
    await emit("message_end", { message: { role: "assistant", content: [] } });
    await emit("agent_settled", {});
    await sleep(90);
    assert.equal(state.sends.length, 1, "settle without new text must not resend");

    await emit("message_end", {
      message: { role: "assistant", content: [{ type: "text", text: "second reply" }] },
    });
    await emit("agent_settled", {});
    await waitFor(() => state.sends.length === 2, "second assistant reply");
    assert.equal(state.sends[1].payload.text, "second reply");

    // 4. Epoch change resets the cursor and injects messages from the new epoch.
    state.epoch = "epoch-2";
    state.messages = [
      { seq: 1, msg_id: 201, text: "after bridge restart", sender: "alice@example.org" },
    ];
    await waitFor(
      () => injections.some((i) => i.text === "after bridge restart"),
      "post-epoch reset injection"
    );
    assert.ok(state.inboxRequests.filter((n) => n === 0).length >= 2);

    // 5. Bridge outage is logged without secrets and polling recovers.
    state.failInbox = true;
    await waitFor(
      () => stderrLines.some((line) => line.includes("inbox poll failed")),
      "stderr outage failure"
    );

    state.failInbox = false;
    state.messages.push({ seq: 2, msg_id: 202, text: "bridge back", sender: "alice@example.org" });
    await waitFor(
      () => injections.some((i) => i.text === "bridge back"),
      "recovery after outage"
    );

    assert.ok(
      stderrLines.every((line) => !line.includes(TOKEN)),
      "stderr must not contain the token"
    );

    await emit("session_shutdown", {});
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
