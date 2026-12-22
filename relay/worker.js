// Relay between the phone (long-polls) and a client (sends commands). KEY is a Worker secret.

export const LIMITS = {
  cmdBytes: 1 << 20,          // /cmd request body
  resultBytes: 2 << 20,       // /result request body (GitHub returns files up to 1 MB, as base64)
  storedBytes: 8 << 20,       // all results held at once
  results: 20,
  queue: 50,
  waiters: 50,
  resultTtlMs: 10 * 60 * 1000,
  bodyMs: 10000,              // time allowed to send a request body
  waitMs: 25000,
  windowMs: 60000,
  rate: { phone: 240, asker: 60 }, // requests per window, per key
};

const ROUTES = { "/poll": "GET", "/result": "POST", "/cmd": "POST", "/fetch": "GET", "/status": "GET" };
const ASKER_ROUTES = ["/cmd", "/fetch", "/status"];
// Fields each command may carry besides "cmd": [required, optional].
const COMMANDS = {
  ping: [[], ["repo"]], list: [["repo"], ["path"]], read: [["repo", "path"], []],
  write: [["repo", "path", "data"], []], mkdir: [["repo", "path"], []], delete: [["repo", "path"], []],
  move: [["repo", "path", "to"], []], check: [["request"], []],
};
const MAX_LENGTH = { repo: 400, path: 1024, to: 1024, request: 64, data: LIMITS.cmdBytes };
const ID = /^[0-9a-fA-F-]{1,64}$/;

const reply = (text, status) => new Response(text, { status });
const isObject = v => v !== null && typeof v === "object" && !Array.isArray(v);

export function validCommand(body) {
  if (!isObject(body) || typeof body.cmd !== "string" || !Object.hasOwn(COMMANDS, body.cmd)) return false;
  const [required, optional] = COMMANDS[body.cmd];
  const allowed = [...required, ...optional];
  if (!required.every(k => Object.hasOwn(body, k))) return false;
  return Object.keys(body).every(k => k === "cmd"
    || (allowed.includes(k) && typeof body[k] === "string" && body[k].length <= MAX_LENGTH[k]));
}

export function validResult(body) {
  return isObject(body) && Object.keys(body).every(k => k === "id" || k === "result")
    && typeof body.id === "string" && ID.test(body.id) && isObject(body.result);
}

// Reads at most `max` bytes within `ms`, then parses. Returns { value, size } or { status }.
async function readJSON(req, max, ms) {
  if (Number(req.headers.get("Content-Length") ?? 0) > max) return { status: 413 };
  if (!req.body) return { status: 400 };
  const reader = req.body.getReader(), chunks = [];
  let size = 0, late = false;
  const timer = setTimeout(() => { late = true; reader.cancel().catch(() => {}); }, ms);
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (late) return { status: 408 };
      if (done) break;
      size += value.byteLength;
      if (size > max) { reader.cancel().catch(() => {}); return { status: 413 }; }
      chunks.push(value);
    }
    const bytes = new Uint8Array(size);
    let at = 0;
    for (const c of chunks) { bytes.set(c, at); at += c.byteLength; }
    return { value: JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes)), size };
  } catch {
    return { status: 400 };
  } finally {
    clearTimeout(timer);
  }
}

// Compares digests, so the time taken says nothing about the key.
async function sameSecret(sent, key) {
  if (!key) return false;
  const digest = async s => new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)));
  const [a, b] = await Promise.all([digest(sent), digest(`Bearer ${key}`)]);
  return a.reduce((diff, byte, i) => diff | (byte ^ b[i]), 0) === 0;
}

export default {
  async fetch(req, env) {
    // KEY is the phone's. ASK_KEY can only send commands and read their answers.
    const sent = req.headers.get("Authorization") ?? "";
    const phone = await sameSecret(sent, env.KEY);
    const asker = !phone && await sameSecret(sent, env.ASK_KEY);
    const path = new URL(req.url).pathname;
    if (!phone && !(asker && ASKER_ROUTES.includes(path))) return reply("no", 401);
    if (!Object.hasOwn(ROUTES, path)) return reply("not found", 404);
    if (req.method !== ROUTES[path]) return new Response("method not allowed", { status: 405, headers: { Allow: ROUTES[path] } });
    const inner = new Request(req);
    inner.headers.set("X-WQ-Role", phone ? "phone" : "asker");
    inner.headers.delete("Authorization");
    return env.ROOM.get(env.ROOM.idFromName("main")).fetch(inner);
  },
};

export class Room {
  constructor(_state, _env, limits = LIMITS) {
    this.limits = limits;
    this.queue = []; this.wake = null; this.results = new Map(); this.stored = 0;
    this.waiting = new Map(); this.phone = 0; this.used = {};
  }
  // Resolves with the value handed to `set`'s callback, or undefined after waitMs.
  wait(set) {
    return new Promise(r => {
      const done = v => { clearTimeout(t); r(v); };
      const t = setTimeout(done, this.limits.waitMs);
      set(done);
    });
  }
  limited(role) {
    const now = Date.now();
    let u = this.used[role];
    if (!u || now - u.start >= this.limits.windowMs) u = this.used[role] = { start: now, count: 0 };
    return ++u.count > this.limits.rate[role];
  }
  drop(id) {
    const held = this.results.get(id);
    if (held) { this.stored -= held.size; this.results.delete(id); }
  }
  expire() {
    const old = Date.now() - this.limits.resultTtlMs;
    for (const [id, held] of this.results) if (held.at <= old) this.drop(id);
  }
  async fetch(req) {
    const url = new URL(req.url), path = url.pathname, json = x => Response.json(x);
    const role = req.headers.get("X-WQ-Role") === "phone" ? "phone" : "asker";
    if (this.limited(role)) return reply("slow down", 429);
    this.expire();
    if (path === "/poll") {
      this.phone = Date.now();
      this.wake?.(); // an earlier poll has been replaced
      if (!this.queue.length) await this.wait(f => (this.wake = f));
      // A phone that hung up must not take the commands with it.
      return json({ commands: req.signal?.aborted ? [] : this.queue.splice(0) });
    }
    if (path === "/result") {
      const body = await readJSON(req, this.limits.resultBytes, this.limits.bodyMs);
      if (body.status) return reply("bad request", body.status);
      if (!validResult(body.value)) return reply("bad request", 400);
      const { id, result } = body.value;
      this.drop(id);
      this.results.set(id, { result, size: body.size, at: Date.now() });
      this.stored += body.size;
      while (this.results.size > this.limits.results || this.stored > this.limits.storedBytes)
        this.drop(this.results.keys().next().value);
      this.waiting.get(id)?.(result);
      return json({ ok: true });
    }
    if (path === "/status") return json({ phoneSecondsAgo: this.phone ? (Date.now() - this.phone) / 1000 : null });
    if (path === "/fetch") {
      const id = url.searchParams.get("id") ?? "";
      if (!ID.test(id)) return reply("bad request", 400);
      const result = this.results.get(id)?.result ?? null;
      this.drop(id);
      return json({ id, result });
    }
    if (path === "/cmd") {
      const body = await readJSON(req, this.limits.cmdBytes, this.limits.bodyMs);
      if (body.status) return reply("bad request", body.status);
      if (!validCommand(body.value)) return reply("bad request", 400);
      // Checked after the body is in: nothing awaits between here and the push.
      if (this.queue.length >= this.limits.queue || this.waiting.size >= this.limits.waiters) return reply("busy", 429);
      const id = crypto.randomUUID();
      const done = this.wait(f => this.waiting.set(id, f));
      this.queue.push({ ...body.value, id });
      this.wake?.();
      try {
        const result = await done;
        if (result) this.drop(id);
        return json({ id, result: result ?? null });
      } finally {
        this.waiting.delete(id);
      }
    }
    return reply("not found", 404);
  }
}
