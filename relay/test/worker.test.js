import { test } from "node:test";
import assert from "node:assert/strict";
import worker, { Room, LIMITS } from "../worker.js";

function setup(over = {}) {
  const room = new Room(null, null, { ...LIMITS, waitMs: 30, bodyMs: 30, ...over });
  const env = { KEY: "phone-key", ASK_KEY: "ask-key", ROOM: { idFromName: n => n, get: () => room } };
  const call = (path, { key = "phone-key", method = "GET", body } = {}) => worker.fetch(new Request("https://r" + path, {
    method, headers: { Authorization: `Bearer ${key}` }, body, duplex: "half" }), env);
  const cmd = (body, key = "ask-key") => call("/cmd", { key, method: "POST", body: typeof body === "string" ? body : JSON.stringify(body) });
  const result = body => call("/result", { method: "POST", body: JSON.stringify(body) });
  return { room, env, call, cmd, result };
}

test("authorization matrix", async () => {
  const { call, env } = setup();
  for (const path of ["/poll", "/result", "/cmd", "/fetch", "/status", "/x"]) {
    assert.equal((await call(path, { key: "wrong" })).status, 401);
    const asker = (await call(path, { key: "ask-key" })).status;
    assert.equal(asker === 401, !["/cmd", "/fetch", "/status"].includes(path), path);
  }
  env.KEY = env.ASK_KEY = undefined;
  assert.equal((await call("/status", { key: "undefined" })).status, 401);
});

test("methods and unknown routes", async () => {
  const { call } = setup();
  for (const [path, method] of [["/poll", "POST"], ["/status", "DELETE"], ["/fetch", "POST"], ["/cmd", "GET"], ["/result", "PUT"]])
    assert.equal((await call(path, { method })).status, 405, path);
  assert.equal((await call("/nope")).status, 404);
});

test("malformed and oversized commands leave nothing behind", async () => {
  const { cmd, room } = setup({ cmdBytes: 200 });
  const bad = ["{", "null", "[]", '"a"', "3", "{}", { cmd: "rm" }, { cmd: "__proto__" }, { cmd: "ping", extra: "1" },
    { cmd: "ping", id: "x" }, { cmd: "read", repo: "a/b@c" }, { cmd: "read", repo: "a/b@c", path: 1 }];
  for (const body of bad) assert.equal((await cmd(body)).status, 400, JSON.stringify(body));
  assert.equal((await cmd({ cmd: "ping", repo: "a".repeat(300) })).status, 413);
  assert.equal(room.queue.length + room.waiting.size, 0);
});

test("stalled body times out", async () => {
  const { call, room } = setup();
  const res = await call("/cmd", { method: "POST", body: new ReadableStream({ start() {} }) });
  assert.equal(res.status, 408);
  assert.equal(room.waiting.size, 0);
});

test("command round trip", async () => {
  const { cmd, call, result, room } = setup({ waitMs: 1000 });
  const sent = cmd({ cmd: "ping" });
  const { commands } = await (await call("/poll")).json();
  assert.equal(commands[0].cmd, "ping");
  await result({ id: commands[0].id, result: { ok: true } });
  assert.deepEqual((await (await sent).json()).result, { ok: true });
  assert.equal(room.waiting.size + room.results.size + room.stored, 0);
});

test("timeout cleans up the waiter", async () => {
  const { cmd, room } = setup();
  assert.equal((await (await cmd({ cmd: "ping" })).json()).result, null);
  assert.equal(room.waiting.size, 0);
});

test("queue bound holds for concurrent commands", async () => {
  const { cmd, room } = setup({ queue: 2 });
  const statuses = await Promise.all([1, 2, 3, 4].map(() => cmd({ cmd: "ping" }).then(r => r.status)));
  assert.equal(statuses.filter(s => s === 429).length, 2);
  assert.equal(room.queue.length, 2);
});

test("result schema, count, bytes and expiry bounds", async () => {
  const { result, room } = setup({ results: 2, storedBytes: 150, resultBytes: 200 });
  for (const body of [[], { id: 1, result: {} }, { id: "a", result: "x" }, { id: "a", result: {}, z: 1 }])
    assert.equal((await result(body)).status, 400);
  assert.equal((await result({ id: "a", result: { d: "x".repeat(300) } })).status, 413);
  for (const id of ["a", "b", "c"]) await result({ id, result: {} });
  assert.deepEqual([...room.results.keys()], ["b", "c"]);
  await result({ id: "d", result: { d: "x".repeat(100) } });
  assert.ok(room.stored <= 150);
  room.limits.resultTtlMs = 0;
  room.expire();
  assert.equal(room.results.size + room.stored, 0);
});

test("rate limit is per key, not per id", async () => {
  const { call } = setup({ rate: { phone: 5, asker: 2 } });
  const get = id => call(`/fetch?id=${id}`, { key: "ask-key" }).then(r => r.status);
  assert.deepEqual([await get("a"), await get("b"), await get("c")], [200, 200, 429]);
  assert.equal((await call("/status")).status, 200);
});
