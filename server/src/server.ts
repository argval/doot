import type { ServerWebSocket } from "bun";
import { createBilling, type Billed, type Polar } from "./billing.ts";
import type { Db, User } from "./db.ts";
import { access, type Access } from "./plans.ts";
import { Refusal, UPSTREAMS, checkGeminiText, checkSarvamTranslate, isRoute, openLive, parseFrame, type LiveRules, type Route, type Upstreams } from "./relay.ts";
import { createSignIn, type Google } from "./signin.ts";

export type Keys = Partial<Record<Route, string>>;

export type ServerOptions = {
  db: Db;
  keys: Keys;
  upstreams?: Upstreams;
  /** Sign in with Google. Without it, the sign-in calls answer 503 and only the admin makes tokens. */
  google?: Google;
  /** Payments with Polar. Without it, no plan is for sale and the admin gives the plans. */
  polar?: Polar;
  port?: number;
  hostname?: string;
  now?: () => number;
  /** How often an open live session saves its usage. A crash loses at most this much. */
  saveEveryMs?: number;
  /** Longest wait for the speech service to accept the relay's connection. */
  connectTimeoutMs?: number;
};

/** Every error code a client can get. The Doot core maps them to messages and account states. */
type ErrorCode = "unauthorized" | Exclude<Access["kind"], "ok"> | Refusal["code"] | "rate_limited" | "upstream_unavailable";

/** The relay's own close codes. A provider close with one of these numbers is sent as 1011. */
const CLOSE = { bad_request: 4400, minutes_used_up: 4402, model_not_allowed: 4403, replaced: 4409 } as const;

/** A text body is a few captions. Larger bodies are refused. */
const MAX_TEXT_BODY = 64 * 1024;
/** Audio that waits for a slow speech service. A client that sends far faster than real time is cut off. */
const MAX_BUFFERED = 8 * 1024 * 1024;
const TEXT_TIMEOUT_MS = 20_000;

function refuse(status: number, code: ErrorCode, message: string, headers: Record<string, string> = {}): Response {
  return Response.json({ error: code, message }, { status, headers: { "X-Doot-Error": code, ...headers } });
}

const REFUSALS = {
  unauthorized: () => refuse(401, "unauthorized", "Sign in to Doot again."),
  no_plan: () => refuse(402, "no_plan", "This account has no active plan."),
  minutes_used_up: () => refuse(402, "minutes_used_up", "The minutes of this period are used up."),
  upstream: () => refuse(502, "upstream_unavailable", "The speech service is not available. Try again."),
} as const;

function refuseRules(refusal: Refusal): Response {
  return refuse(refusal.code === "bad_request" ? 400 : 403, refusal.code, refusal.message);
}

/** A close code that a WebSocket peer may send. Others (1005, 1006, TLS) only describe a failure. */
function sendable(code: number): number {
  const reserved = code < 1000 || [1004, 1005, 1006, 1015].includes(code) || (code > 1014 && code < 3000) || code > 4999;
  return reserved || Object.values(CLOSE).some((own) => own === code) ? 1011 : code;
}

/**
 * A token bucket for each key: `burst` calls at once, then `perMinute`.
 * Returns 0 when the call may run, or the seconds to wait.
 */
function limiter(burst: number, perMinute: number, now: () => number) {
  // ponytail: in memory and never cleaned. One process and few users; use a store when there is more than one server.
  const buckets = new Map<string, { tokens: number; at: number }>();
  return (key: string): number => {
    const time = now();
    const bucket = buckets.get(key) ?? { tokens: burst, at: time };
    bucket.tokens = Math.min(burst, bucket.tokens + ((time - bucket.at) / 60_000) * perMinute);
    bucket.at = time;
    buckets.set(key, bucket);
    if (bucket.tokens < 1) return Math.ceil(((1 - bucket.tokens) / perMinute) * 60);
    bucket.tokens -= 1;
    return 0;
  };
}

type Frame = string | ArrayBuffer;

/** An accepted connection to a speech service, with the frames that arrived before the client was ready. */
type Upstream = { socket: WebSocket; held: Frame[]; closed: { code: number; reason: string } | null };

/** Connects to the speech service. Resolves to `null` when it does not open in time. */
function connectUpstream(rules: LiveRules, timeoutMs: number): Promise<Upstream | null> {
  // `headers` is Bun's extension of the WebSocket constructor.
  const socket = new WebSocket(rules.url, { headers: rules.headers });
  socket.binaryType = "arraybuffer";
  const upstream: Upstream = { socket, held: [], closed: null };
  socket.onmessage = (event: MessageEvent<Frame>) => upstream.held.push(event.data);
  return new Promise((resolve) => {
    const fail = () => {
      clearTimeout(timer);
      socket.onopen = socket.onclose = socket.onerror = null;
      socket.close();
      resolve(null);
    };
    const timer = setTimeout(fail, timeoutMs);
    socket.onerror = socket.onclose = fail;
    socket.onopen = () => {
      clearTimeout(timer);
      socket.onerror = null;
      socket.onclose = (event) => (upstream.closed = { code: event.code, reason: event.reason });
      resolve(upstream);
    };
  });
}

/**
 * Starts the Doot server: account calls, the live relay, and the text relay.
 * The relay forwards frames unchanged, counts the audio a client sends, and stops at the plan's limit.
 */
export function createServer(options: ServerOptions) {
  const { db, keys } = options;
  const upstreams = options.upstreams ?? UPSTREAMS;
  const now = options.now ?? Date.now;
  const saveEveryMs = options.saveEveryMs ?? 15_000;
  const connectTimeoutMs = options.connectTimeoutMs ?? 8_000;
  /** The one live session of each user. */
  const lives = new Map<string, Live>();
  const textLimits = { gemini: limiter(10, 20, now), sarvam: limiter(30, 120, now) };
  const signIn = options.google ? createSignIn(options.google, db, now) : null;
  const billing = options.polar ? createBilling(options.polar, db, now) : null;

  /**
   * One relayed live session. It is `open` until `end`, which saves the usage and closes both sockets.
   * `end` runs once: for a client close, a provider close, a refused message, the limit, or a replacement.
   */
  class Live {
    readonly id = crypto.randomUUID();
    client: ServerWebSocket<Live> | null = null;
    private state: "open" | "ended" = "open";
    private unsavedMs = 0;
    private sentMs = 0;
    private readonly timer: ReturnType<typeof setInterval>;

    constructor(
      readonly user: User,
      readonly route: Route,
      readonly rules: LiveRules,
      private readonly upstream: Upstream,
      private remainingMs: number,
    ) {
      this.timer = setInterval(() => this.save(), saveEveryMs);
    }

    /** Audio counted but not yet in the database. */
    get pendingMs(): number {
      return this.unsavedMs;
    }

    /** The client socket is open: send what the service already said, then pipe the rest. */
    attach(client: ServerWebSocket<Live>): void {
      this.client = client;
      const { socket, held, closed } = this.upstream;
      for (const frame of held.splice(0)) client.send(frame);
      if (closed) return this.end(sendable(closed.code), closed.reason);
      socket.onmessage = (event: MessageEvent<Frame>) => client.send(event.data);
      socket.onclose = (event) => this.end(sendable(event.code), event.reason);
    }

    /** Checks and counts one client frame, then forwards the JSON that was checked. */
    receive(frame: string | Buffer): void {
      if (this.state === "ended") return;
      const message = typeof frame === "string" ? parseFrame(frame) : null;
      const result = message ? this.rules.check(message) : new Refusal("bad_request", "A message must be a JSON object in a text frame.");
      if (result instanceof Refusal) {
        console.warn(`live ${this.id} refused: ${result.message}`);
        return this.end(CLOSE[result.code], result.code);
      }
      if (this.upstream.socket.bufferedAmount > MAX_BUFFERED) {
        console.warn(`live ${this.id} refused: the client sends faster than the service reads`);
        return this.end(CLOSE.bad_request, "bad_request");
      }
      this.upstream.socket.send(JSON.stringify(message));
      this.unsavedMs += result;
      this.sentMs += result;
      this.remainingMs -= result;
      if (this.remainingMs <= 0) this.end(CLOSE.minutes_used_up, "minutes_used_up");
    }

    /**
     * Writes the whole milliseconds counted since the last save. The fraction stays for the
     * next save; the last save of a session rounds it up, so no audio is lost.
     */
    private save(last = false): void {
      const whole = last ? Math.ceil(this.unsavedMs) : Math.floor(this.unsavedMs);
      if (whole > 0) {
        db.addUsage(this.user.id, this.id, this.route, whole, now());
        this.unsavedMs = Math.max(0, this.unsavedMs - whole);
      }
    }

    /** The client socket is gone, so `end` must not close it again. */
    clientClosed(code: number, reason: string): void {
      this.client = null;
      this.end(code, reason);
    }

    end(code: number, reason: string): void {
      if (this.state === "ended") return;
      this.state = "ended";
      clearInterval(this.timer);
      this.save(true);
      if (lives.get(this.user.id) === this) lives.delete(this.user.id);
      this.upstream.socket.onmessage = this.upstream.socket.onclose = null;
      this.upstream.socket.close();
      this.client?.close(code, reason);
      console.log(`live ${this.id} ${this.route} user ${this.user.id}: ${Math.round(this.sentMs / 1000)} s, closed ${code} ${reason}`);
    }
  }

  /** The session token of a request, or `null`. */
  function bearer(request: Request): string | null {
    return /^Bearer (\S+)$/.exec(request.headers.get("authorization") ?? "")?.[1] ?? null;
  }

  function authed(request: Request): User | null {
    const token = bearer(request);
    return token ? db.userForToken(token) : null;
  }

  /** The user's subscription and the audio used in its period. Audio that an open live session has not saved yet counts as used. */
  function standing(user: User) {
    const subscription = db.subscription(user.id);
    const usedMs = subscription ? db.usedMs(user.id, subscription.periodStart) + (lives.get(user.id)?.pendingMs ?? 0) : 0;
    return { subscription, usedMs };
  }

  function accessFor(user: User): Access {
    const { subscription, usedMs } = standing(user);
    return access(subscription, usedMs, now());
  }

  function account(user: User): Response {
    const { subscription, usedMs } = standing(user);
    return Response.json({
      email: user.email,
      plan: subscription?.plan ?? null,
      status: subscription?.status ?? null,
      periodEnd: subscription ? new Date(subscription.periodEnd).toISOString() : null,
      allowanceSeconds: Math.floor((subscription?.allowanceMs ?? 0) / 1000),
      usedSeconds: Math.floor(usedMs / 1000),
      access: access(subscription, usedMs, now()).kind,
      plans: billing?.plans(user) ?? [],
    });
  }

  /**
   * Opens a live session: checks the account and the URL, connects to the speech service,
   * then upgrades the client. A newer session of the same user replaces the older one.
   */
  async function live(request: Request, server: Bun.Server<Live>, url: URL, route: Route, rest: string): Promise<Response | undefined> {
    const user = authed(request);
    if (!user) return REFUSALS.unauthorized();
    const early = accessFor(user);
    if (early.kind !== "ok") return REFUSALS[early.kind]();
    const key = keys[route];
    if (!key) return REFUSALS.upstream();
    const rules = openLive(route, rest, url, key, upstreams);
    if (rules instanceof Refusal) return refuseRules(rules);
    if (request.headers.get("upgrade")?.toLowerCase() !== "websocket") return new Response("Upgrade Required", { status: 426 });

    const upstream = await connectUpstream(rules, connectTimeoutMs);
    if (!upstream) return REFUSALS.upstream();
    // The connect took time. The token can be signed out since the first check.
    if (!authed(request)) {
      upstream.socket.close();
      return REFUSALS.unauthorized();
    }
    // The older session saves its usage in `end`, so the access below includes it.
    lives.get(user.id)?.end(CLOSE.replaced, "replaced");
    const current = accessFor(user);
    if (current.kind !== "ok") {
      upstream.socket.close();
      return REFUSALS[current.kind]();
    }
    const session = new Live(user, route, rules, upstream, current.remainingMs);
    lives.set(user.id, session);
    if (server.upgrade(request, { data: session })) return undefined;
    session.end(1011, "upgrade failed");
    return new Response("Upgrade Required", { status: 426 });
  }

  /** Forwards one text call (name learning or Sarvam translation) with the real key. */
  async function text(request: Request, kind: "gemini" | "sarvam"): Promise<Response> {
    if (!authed(request)) return REFUSALS.unauthorized();
    // A client can send the body slowly. So the account is checked after the body is read,
    // with no wait between that check and the provider call.
    const raw = await request.text();
    const user = authed(request);
    if (!user) return REFUSALS.unauthorized();
    const allowed = accessFor(user);
    if (allowed.kind !== "ok") return REFUSALS[allowed.kind]();
    const key = keys[kind];
    if (!key) return REFUSALS.upstream();
    const wait = textLimits[kind](user.id);
    if (wait > 0) return refuse(429, "rate_limited", "Too many requests.", { "Retry-After": String(wait) });

    if (Buffer.byteLength(raw, "utf8") > MAX_TEXT_BODY) return refuse(400, "bad_request", "The body is too large.");
    let body: unknown;
    try {
      body = JSON.parse(raw);
    } catch {
      return refuse(400, "bad_request", "The body must be JSON.");
    }
    const refusal = kind === "gemini" ? checkGeminiText(body) : checkSarvamTranslate(body);
    if (refusal) return refuseRules(refusal);

    const target = kind === "gemini" ? upstreams.geminiText : upstreams.sarvamTranslate;
    const keyHeader = kind === "gemini" ? "x-goog-api-key" : "api-subscription-key";
    let reply: Response;
    try {
      reply = await fetch(target, { method: "POST", headers: { "content-type": "application/json", [keyHeader]: key }, body: raw, signal: AbortSignal.timeout(TEXT_TIMEOUT_MS) });
    } catch (error) {
      console.warn(`text ${kind} failed: ${error instanceof Error ? error.name : "unknown error"}`);
      return REFUSALS.upstream();
    }
    // The provider refused the relay's own key. The client can do nothing about it.
    if (reply.status === 401 || reply.status === 403) {
      console.error(`text ${kind}: the provider refused the server key (HTTP ${reply.status})`);
      return REFUSALS.upstream();
    }
    const headers: Record<string, string> = { "content-type": reply.headers.get("content-type") ?? "application/json" };
    const retryAfter = reply.headers.get("retry-after");
    if (retryAfter) headers["retry-after"] = retryAfter;
    return new Response(reply.body, { status: reply.status, headers });
  }

  /** The three sign-in calls. They take no session token: they are how a client gets one. */
  async function auth(request: Request, url: URL): Promise<Response | null> {
    const step = /^\/v1\/auth\/(google\/start|google\/callback|exchange)$/.exec(url.pathname)?.[1];
    if (!step || request.method !== (step === "exchange" ? "POST" : "GET")) return null;
    if (!signIn) return new Response("Sign-in is not set up on this server.", { status: 503 });
    if (step === "google/start") {
      const target = signIn.start(url.searchParams.get("challenge"));
      return target ? Response.redirect(target, 302) : refuse(400, "bad_request", "The sign-in request is not valid.");
    }
    if (step === "google/callback") return new Response(null, { status: 302, headers: { Location: await signIn.callback(url.searchParams) } });
    const body: unknown = await request.json().catch(() => null);
    const { code, verifier } = typeof body === "object" && body !== null ? (body as Record<string, unknown>) : {};
    const session = signIn.exchange(code, verifier);
    return session ? Response.json(session, { headers: { "Cache-Control": "no-store" } }) : refuse(400, "bad_request", "The sign-in code is not valid. Sign in again.");
  }

  /** The checkout and the portal for a signed-in user, and Polar's webhook (signed by Polar, no session token). */
  async function bill(request: Request, path: string): Promise<Response | null> {
    const step = /^\/v1\/billing\/(checkout|portal|webhook)$/.exec(path)?.[1];
    if (!step || request.method !== "POST") return null;
    if (step === "webhook") return billing ? new Response(null, { status: await billing.webhook(request.headers, await request.text()) }) : new Response("Not Found", { status: 404 });
    const body: unknown = step === "checkout" ? await request.json().catch(() => null) : null;
    const user = authed(request);
    if (!user) return REFUSALS.unauthorized();
    if (!billing) return refuse(502, "upstream_unavailable", "Payments are not available. Try again.");
    const plan = typeof body === "object" && body !== null ? (body as Record<string, unknown>).plan : undefined;
    const result: Billed = step === "checkout" ? await billing.checkout(user, plan) : await billing.portal(user);
    return "url" in result ? Response.json(result) : refuse(result.error === "bad_request" ? 400 : 502, result.error, result.message);
  }

  const server = Bun.serve<Live>({
    port: options.port ?? 8787,
    hostname: options.hostname ?? "127.0.0.1",
    maxRequestBodySize: 1024 * 1024,
    async fetch(request, server) {
      const url = new URL(request.url);
      const path = url.pathname;
      if (path === "/healthz") {
        try {
          db.ping();
          return new Response("ok");
        } catch (error) {
          console.error(`healthz: the database does not answer: ${error instanceof Error ? error.message : "unknown error"}`);
          return new Response("database unavailable", { status: 503 });
        }
      }

      const liveMatch = /^\/v1\/live\/([a-z]+)(\/.*)?$/.exec(path);
      if (liveMatch?.[1] && isRoute(liveMatch[1]) && request.method === "GET") return live(request, server, url, liveMatch[1], liveMatch[2] ?? "");

      if (request.method === "POST" && path === "/v1/text/gemini") return text(request, "gemini");
      if (request.method === "POST" && path === "/v1/text/sarvam/translate") return text(request, "sarvam");

      if (path === "/v1/account" && request.method === "GET") {
        const user = authed(request);
        return user ? account(user) : REFUSALS.unauthorized();
      }
      const signedIn = await auth(request, url);
      if (signedIn) return signedIn;
      const billed = await bill(request, path);
      if (billed) return billed;
      if (path === "/v1/auth/signout" && request.method === "POST") {
        const token = bearer(request);
        if (token) db.revokeSession(token);
        return new Response(null, { status: 204 });
      }
      return new Response("Not Found", { status: 404 });
    },
    websocket: {
      maxPayloadLength: 1024 * 1024,
      open: (socket) => socket.data.attach(socket),
      message: (socket, frame) => socket.data.receive(frame),
      close: (socket, code, reason) => socket.data.clientClosed(code, reason),
    },
  });

  return {
    url: `http://${server.hostname}:${server.port}`,
    /** Ends every live session (their usage is saved) and stops the server. */
    async stop(): Promise<void> {
      for (const session of [...lives.values()]) session.end(1001, "server stopping");
      await server.stop(true);
    },
  };
}
