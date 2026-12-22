// Relay between the phone (long-polls) and a client (sends commands). KEY is a Worker secret.
export default {
  async fetch(req, env) {
    // KEY is the phone's. ASK_KEY can only send commands and read their answers.
    const sent = req.headers.get("Authorization");
    const phone = env.KEY && sent === `Bearer ${env.KEY}`;
    const asker = env.ASK_KEY && sent === `Bearer ${env.ASK_KEY}`;
    const path = new URL(req.url).pathname;
    if (!phone && !(asker && ["/cmd", "/fetch", "/status"].includes(path)))
      return new Response("no", { status: 401 });
    return env.ROOM.get(env.ROOM.idFromName("main")).fetch(req);
  },
};

export class Room {
  constructor() { this.queue = []; this.wake = null; this.results = new Map(); this.waiting = new Map(); this.phone = 0; }
  wait(set, ms = 25000) { return new Promise(r => { const t = setTimeout(r, ms); set(v => { clearTimeout(t); r(v); }); }); }
  async fetch(req) {
    const url = new URL(req.url), path = url.pathname, json = x => Response.json(x);
    if (path === "/poll") {
      this.phone = Date.now();
      if (!this.queue.length) await this.wait(f => (this.wake = f));
      return json({ commands: this.queue.splice(0) });
    }
    if (path === "/result") {
      const { id, result } = await req.json();
      this.results.set(id, result);
      if (this.results.size > 20) this.results.delete(this.results.keys().next().value);
      this.waiting.get(id)?.(result);
      return json({ ok: true });
    }
    if (path === "/status") return json({ phoneSecondsAgo: this.phone ? (Date.now() - this.phone) / 1000 : null });
    if (path === "/fetch") { const id = url.searchParams.get("id"); const result = this.results.get(id) ?? null; this.results.delete(id); return json({ id, result }); }
    if (path === "/cmd" && req.method === "POST") {
      if (this.queue.length >= 50) return new Response("busy", { status: 429 });
      const id = crypto.randomUUID();
      const done = this.wait(f => this.waiting.set(id, f));
      this.queue.push({ ...(await req.json()), id });
      this.wake?.();
      const result = await done;
      this.waiting.delete(id);
      if (result) this.results.delete(id);
      return json({ id, result: result ?? null });
    }
    return new Response("not found", { status: 404 });
  }
}
