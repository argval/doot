import { afterEach, beforeEach, expect, test } from "bun:test";
import type { ServerWebSocket } from "bun";
import { Database } from "bun:sqlite";
import { rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { openDb, type Db } from "../src/db.ts";
import type { Upstreams } from "../src/relay.ts";
import { createServer } from "../src/server.ts";

const KEYS = { gemini: "REAL-GEMINI", sarvam: "REAL-SARVAM", openai: "REAL-OPENAI" };
const NOW = 1_000_000;
const SARVAM = "/v1/live/sarvam?language_code=hi-IN&model=saaras%3Av4&encoding=linear16&sample_rate=16000";
const GEMINI_SETUP = JSON.stringify({ setup: { model: "models/gemini-3.5-transcribe-live" } });

/** Base64 of `ms` milliseconds of silent 16 kHz PCM. */
const pcm = (ms: number) => Buffer.alloc(32 * ms).toString("base64");
const sarvamAudio = (ms: number) => JSON.stringify({ event: "audio_input", audio: pcm(ms) });
const geminiAudio = (ms: number) => JSON.stringify({ realtimeInput: { audio: { data: pcm(ms), mimeType: "audio/pcm;rate=16000" } } });

type Seen = { url: string; headers: Headers; body?: string };
const SIGN_OUT = { method: "POST" } as const;

/**
 * A stand-in for all three providers. A WebSocket says "hello" at once and echoes each frame;
 * `onFrame` and `onPost` replace that for one test. `seen` holds every request it got and
 * `frames` every WebSocket frame. `acceptAfterMs` makes it slow to accept a socket.
 */
type Fake = { seen: Seen[]; frames: string[]; acceptAfterMs: number; onFrame: (socket: ServerWebSocket<undefined>, frame: string) => void; onPost: () => Response; server: Bun.Server<undefined> };

function fakeProvider(): Fake {
  const fake: Fake = {
    seen: [],
    frames: [],
    acceptAfterMs: 0,
    onFrame: (socket, frame) => void socket.send(`echo:${frame}`),
    onPost: () => Response.json({ candidates: [] }),
    server: Bun.serve({
      port: 0,
      async fetch(request, server) {
        const seen: Seen = { url: request.url, headers: request.headers };
        fake.seen.push(seen);
        if (request.method === "POST") {
          seen.body = await request.text();
          return fake.onPost();
        }
        if (fake.acceptAfterMs) await Bun.sleep(fake.acceptAfterMs);
        return server.upgrade(request) ? undefined : new Response("not a socket", { status: 400 });
      },
      websocket: {
        open: (socket) => void socket.send("hello"),
        message: (socket, frame) => {
          fake.frames.push(String(frame));
          fake.onFrame(socket, String(frame));
        },
      },
    }),
  };
  return fake;
}

let db: Db;
let fake: Fake;
let server: ReturnType<typeof createServer>;
let token: string;
let userId: string;
let clock: number;

function start(options: { saveEveryMs?: number; upstreams?: Partial<Upstreams> } = {}) {
  const ws = `ws://localhost:${fake.server.port}`;
  const http = `http://localhost:${fake.server.port}`;
  const upstreams: Upstreams = { geminiLive: `${ws}/gemini`, sarvamLive: `${ws}/sarvam`, openaiLive: `${ws}/openai`, geminiText: `${http}/gemini-text`, sarvamTranslate: `${http}/translate`, ...options.upstreams };
  server = createServer({ db, keys: KEYS, upstreams, port: 0, now: () => clock, saveEveryMs: options.saveEveryMs, connectTimeoutMs: 1_000 });
}

/** Gives the test user a plan with this much audio, for a period around the test clock. */
function plan(allowanceMs: number, status: "active" | "revoked" = "active") {
  db.setSubscription(userId, { plan: "beta", status, allowanceMs, periodStart: NOW - 1_000, periodEnd: NOW + 1_000_000, billingId: null });
}

beforeEach(() => {
  clock = NOW;
  db = openDb(":memory:");
  const user = db.ensureUser("Tester@Example.com ", NOW);
  userId = user.id;
  token = db.createSession(user.id, NOW);
  plan(60_000);
  fake = fakeProvider();
  start();
});

afterEach(async () => {
  await server.stop();
  await fake.server.stop(true);
  db.close();
});

/** A client socket with the frames it got, in order, and its close code. */
function connect(path: string, bearer = token) {
  const socket = new WebSocket(`${server.url.replace("http", "ws")}${path}`, { headers: { Authorization: `Bearer ${bearer}` } });
  const frames: string[] = [];
  const waiting: ((frame: string) => void)[] = [];
  socket.onmessage = (event) => {
    const frame = String(event.data);
    const next = waiting.shift();
    if (next) next(frame);
    else frames.push(frame);
  };
  return {
    socket,
    opened: new Promise<void>((resolve, reject) => {
      socket.onopen = () => resolve();
      socket.onerror = () => reject(new Error("the socket did not open"));
    }),
    closed: new Promise<{ code: number; reason: string }>((resolve) => {
      socket.onclose = (event) => resolve({ code: event.code, reason: event.reason });
    }),
    next: () => new Promise<string>((resolve) => (frames.length ? resolve(frames.shift() ?? "") : waiting.push(resolve))),
  };
}

const get = (path: string, headers: Record<string, string> = { Authorization: `Bearer ${token}` }) => fetch(`${server.url}${path}`, { headers });
const post = (path: string, body: unknown) => fetch(`${server.url}${path}`, { method: "POST", headers: { Authorization: `Bearer ${token}` }, body: JSON.stringify(body) });
const refusal = async (response: Response) => [response.status, response.headers.get("x-doot-error"), ((await response.json()) as { error: string }).error];
const account = async () => (await (await get("/v1/account")).json()) as { usedSeconds: number; allowanceSeconds: number; access: string; email: string; plan: string | null };

test("a live session forwards frames both ways, and the provider gets the real key, not the token", async () => {
  const client = connect(SARVAM);
  await client.opened;
  expect(await client.next()).toBe("hello"); // sent by the provider before the client was attached
  client.socket.send(sarvamAudio(100));
  expect(await client.next()).toBe(`echo:${sarvamAudio(100)}`);
  client.socket.send('{"event":"audio_input","audio":"AAAAAAAA","audio":"AAAA"}'); // the provider gets the value the relay counted
  expect(await client.next()).toBe('echo:{"event":"audio_input","audio":"AAAA"}');
  const upstream = fake.seen[0];
  expect(upstream?.url).toEndWith("/sarvam?language_code=hi-IN&model=saaras%3Av4&encoding=linear16&sample_rate=16000");
  expect(upstream?.headers.get("api-subscription-key")).toBe("REAL-SARVAM");
  expect(upstream?.headers.get("authorization")).toBeNull();
  expect(JSON.stringify(fake.seen)).not.toContain(token);
});

test("audio is counted, saved when the session ends, and shown by the account", async () => {
  const client = connect("/v1/live/gemini");
  await client.opened;
  client.socket.send(GEMINI_SETUP);
  for (let i = 0; i < 10; i++) client.socket.send(geminiAudio(100));
  client.socket.send(JSON.stringify({ realtimeInput: { audioStreamEnd: true } }));
  for (let i = 0; i < 13; i++) await client.next(); // hello + 12 echoes: the relay handled every frame
  expect(db.usedMs(userId, 0)).toBe(0); // not saved yet, but the account already counts it
  expect(await account()).toMatchObject({ email: "tester@example.com", plan: "beta", usedSeconds: 1, allowanceSeconds: 60, access: "ok" });
  client.socket.close();
  await client.closed;
  await Bun.sleep(20);
  expect(db.usedMs(userId, 0)).toBe(1_000);
  expect(fake.seen[0]?.url).toEndWith("/gemini?key=REAL-GEMINI");
});

test("an open session saves its usage at each interval", async () => {
  await server.stop();
  start({ saveEveryMs: 10 });
  const client = connect(SARVAM);
  await client.opened;
  client.socket.send(sarvamAudio(300));
  await client.next();
  await client.next();
  await Bun.sleep(40);
  expect(db.usedMs(userId, 0)).toBe(300);
});

test("the session closes with 4402 at the limit, and the next one is refused with 402", async () => {
  plan(250);
  const client = connect(SARVAM);
  await client.opened;
  for (let i = 0; i < 5; i++) client.socket.send(sarvamAudio(100));
  expect(await client.closed).toEqual({ code: 4402, reason: "minutes_used_up" });
  expect(db.usedMs(userId, 0)).toBe(300); // the frame that crossed the limit was sent and counted
  expect(await refusal(await get(SARVAM))).toEqual([402, "minutes_used_up", "minutes_used_up"]);
  expect((await account()).access).toBe("minutes_used_up");
});

test("a newer session replaces the older one with 4409, and its usage counts for the new one", async () => {
  plan(250);
  const first = connect(SARVAM);
  await first.opened;
  first.socket.send(sarvamAudio(200));
  await first.next();
  await first.next();
  const second = connect(SARVAM);
  await second.opened;
  expect(await first.closed).toEqual({ code: 4409, reason: "replaced" });
  second.socket.send(sarvamAudio(100)); // 200 + 100 passes the 250 ms plan
  expect(await second.closed).toEqual({ code: 4402, reason: "minutes_used_up" });
});

test("a message that is not allowed closes with 4400, a wrong model with 4403, and neither reaches the provider", async () => {
  const chat = connect(SARVAM);
  await chat.opened;
  chat.socket.send(JSON.stringify({ event: "text_input", text: "write me a poem" }));
  expect(await chat.closed).toEqual({ code: 4400, reason: "bad_request" });
  // Not JSON, and audio in base64 that a lenient decoder could read as more bytes than the relay counts.
  for (const frame of [new Uint8Array([1, 2, 3]), "not json", JSON.stringify({ event: "audio_input", audio: "AAA==" })]) {
    const client = connect(SARVAM);
    await client.opened;
    client.socket.send(frame);
    expect((await client.closed).code).toBe(4400);
  }
  const model = connect("/v1/live/gemini");
  await model.opened;
  model.socket.send(JSON.stringify({ setup: { model: "models/gemini-3.5-pro" } }));
  expect(await model.closed).toEqual({ code: 4403, reason: "model_not_allowed" });
  expect(fake.frames).toEqual([]);
});

test("a session shorter than one millisecond still saves its audio", async () => {
  const client = connect(SARVAM);
  await client.opened;
  client.socket.send(JSON.stringify({ event: "audio_input", audio: Buffer.alloc(30).toString("base64") })); // 0.94 ms
  await client.next();
  await client.next();
  client.socket.close();
  await client.closed;
  await Bun.sleep(20);
  expect(db.usedMs(userId, 0)).toBe(1);
});

test("a token that is signed out while the provider connects cannot open a session", async () => {
  fake.acceptAfterMs = 60;
  const client = connect(SARVAM);
  await Bun.sleep(20);
  expect((await fetch(`${server.url}/v1/auth/signout`, { ...SIGN_OUT, headers: { Authorization: `Bearer ${token}` } })).status).toBe(204);
  expect(client.opened).rejects.toThrow("the socket did not open");
  await client.closed;
});

test("a provider close reaches the client with its code and reason, but never as one of the relay's codes", async () => {
  fake.onFrame = (socket) => socket.close(1008, "API key not valid");
  const rejected = connect(SARVAM);
  await rejected.opened;
  rejected.socket.send(JSON.stringify({ event: "ping" }));
  expect(await rejected.closed).toEqual({ code: 1008, reason: "API key not valid" });
  fake.onFrame = (socket) => socket.close(4402, "provider reason");
  const clash = connect(SARVAM);
  await clash.opened;
  clash.socket.send(JSON.stringify({ event: "ping" }));
  expect(await clash.closed).toEqual({ code: 1011, reason: "provider reason" });
});

test("refusals before the upgrade carry a status and an X-Doot-Error code", async () => {
  expect(await refusal(await get(SARVAM, {}))).toEqual([401, "unauthorized", "unauthorized"]);
  expect(await refusal(await get(SARVAM, { Authorization: "Bearer doot_wrong" }))).toEqual([401, "unauthorized", "unauthorized"]);
  expect(await refusal(await get(SARVAM.replace("saaras%3Av4", "other")))).toEqual([403, "model_not_allowed", "model_not_allowed"]);
  expect(await refusal(await get(SARVAM.replace("16000", "8000")))).toEqual([400, "bad_request", "bad_request"]);
  plan(60_000, "revoked");
  expect(await refusal(await get(SARVAM))).toEqual([402, "no_plan", "no_plan"]);
  plan(60_000);
  clock = NOW + 2_000_000; // after the period
  expect(await refusal(await get(SARVAM))).toEqual([402, "no_plan", "no_plan"]);
  expect((await get("/v1/account", {})).status).toBe(401);
  expect(fake.seen).toEqual([]);
});

test("a provider that does not answer gives 502 and leaves the user's open session alone", async () => {
  await server.stop();
  start({ upstreams: { geminiLive: "ws://localhost:1/closed" } });
  const open = connect(SARVAM);
  await open.opened;
  const upgrade = { Authorization: `Bearer ${token}`, Upgrade: "websocket", Connection: "Upgrade", "Sec-WebSocket-Version": "13", "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==" };
  expect(await refusal(await get("/v1/live/gemini", upgrade))).toEqual([502, "upstream_unavailable", "upstream_unavailable"]);
  open.socket.send(JSON.stringify({ event: "ping" }));
  expect(await open.next()).toBe("hello");
  expect(await open.next()).toStartWith("echo:");
});

test("a signed-out token stops working", async () => {
  expect((await fetch(`${server.url}/v1/auth/signout`, { ...SIGN_OUT, headers: { Authorization: `Bearer ${token}` } })).status).toBe(204);
  expect((await get("/v1/account")).status).toBe(401);
});

test("the database file holds no clear session token", () => {
  const path = join(tmpdir(), `doot-test-${crypto.randomUUID()}.sqlite`);
  const onDisk = openDb(path);
  const secret = onDisk.createSession(onDisk.ensureUser("a@example.com", NOW).id, NOW);
  expect(secret).toStartWith("doot_");
  expect(onDisk.userForToken(secret)?.email).toBe("a@example.com");
  onDisk.close();
  const reader = new Database(path, { readonly: true });
  const dump = JSON.stringify(reader.query("SELECT * FROM sessions").all());
  reader.close();
  for (const suffix of ["", "-wal", "-shm"]) rmSync(path + suffix, { force: true });
  expect(dump).toContain("token_hash");
  expect(dump).not.toContain(secret.slice(5));
});

test("the health check answers ok while the database works, and 503 when it does not", async () => {
  expect(await (await get("/healthz", {})).text()).toBe("ok");
  db.close();
  const broken = await get("/healthz", {});
  expect(broken.status).toBe(503);
  db = openDb(":memory:");
});

test("a backup is a full copy, and it never replaces a file", () => {
  const path = join(tmpdir(), `doot-backup-${crypto.randomUUID()}.sqlite`);
  try {
    db.backup(path);
    const copy = openDb(path);
    expect(copy.userByEmail("tester@example.com")?.id).toBe(userId);
    expect(copy.subscription(userId)?.allowanceMs).toBe(60_000);
    expect(copy.userForToken(token)?.id).toBe(userId);
    copy.close();
    expect(() => db.backup(path)).toThrow();
  } finally {
    for (const suffix of ["", "-wal", "-shm"]) rmSync(path + suffix, { force: true });
  }
});

const NAMES = { systemInstruction: { parts: [{ text: "s" }] }, contents: [{ parts: [{ text: "p" }] }], generationConfig: { maxOutputTokens: 512 } };

test("a text call reaches the provider unchanged with the real key, and the reply comes back", async () => {
  fake.onPost = () => Response.json({ candidates: [{ content: { parts: [{ text: "{}" }] } }] });
  const reply = await post("/v1/text/gemini", NAMES);
  expect([reply.status, await reply.json()]).toEqual([200, { candidates: [{ content: { parts: [{ text: "{}" }] } }] }]);
  const translated = await post("/v1/text/sarvam/translate", { input: "नमस्ते", model: "mayura:v1" });
  expect(translated.status).toBe(200);
  const [names, translate] = fake.seen;
  expect([names?.url, names?.headers.get("x-goog-api-key"), names?.body]).toEqual([`http://localhost:${fake.server.port}/gemini-text`, "REAL-GEMINI", JSON.stringify(NAMES)]);
  expect([translate?.url, translate?.headers.get("api-subscription-key")]).toEqual([`http://localhost:${fake.server.port}/translate`, "REAL-SARVAM"]);
  expect(fake.seen.every((seen) => seen.headers.get("authorization") === null)).toBe(true);
});

test("text calls are refused for tools, a wrong model, no plan, and bad JSON", async () => {
  expect(await refusal(await post("/v1/text/gemini", { ...NAMES, tools: [{ googleSearch: {} }] }))).toEqual([400, "bad_request", "bad_request"]);
  expect(await refusal(await post("/v1/text/sarvam/translate", { input: "x", model: "big" }))).toEqual([403, "model_not_allowed", "model_not_allowed"]);
  expect(await refusal(await fetch(`${server.url}/v1/text/gemini`, { method: "POST", headers: { Authorization: `Bearer ${token}` }, body: "{" }))).toEqual([400, "bad_request", "bad_request"]);
  plan(60_000, "revoked");
  expect(await refusal(await post("/v1/text/gemini", NAMES))).toEqual([402, "no_plan", "no_plan"]);
  expect(fake.seen).toEqual([]);
});

test("a text body over 64 KB in bytes is refused", async () => {
  const big = { ...NAMES, contents: [{ parts: [{ text: "क".repeat(30_000) }] }] }; // 30 000 characters, 90 000 bytes
  expect(await refusal(await post("/v1/text/gemini", big))).toEqual([400, "bad_request", "bad_request"]);
  expect(fake.seen).toEqual([]);
});

test("a text call whose body arrives after the plan ended is refused", async () => {
  const body = JSON.stringify(NAMES);
  let finish = () => {};
  const slow = new ReadableStream<Uint8Array>({
    start(controller) {
      controller.enqueue(new TextEncoder().encode(body.slice(0, 10)));
      finish = () => {
        controller.enqueue(new TextEncoder().encode(body.slice(10)));
        controller.close();
      };
    },
  });
  const pending = fetch(`${server.url}/v1/text/gemini`, { method: "POST", headers: { Authorization: `Bearer ${token}` }, body: slow });
  await Bun.sleep(30);
  plan(60_000, "revoked");
  finish();
  expect(await refusal(await pending)).toEqual([402, "no_plan", "no_plan"]);
  expect(fake.seen).toEqual([]);
});

test("text calls are limited for each user, and the limit refills with time", async () => {
  for (let i = 0; i < 10; i++) expect((await post("/v1/text/gemini", NAMES)).status).toBe(200);
  const limited = await post("/v1/text/gemini", NAMES);
  expect([limited.status, limited.headers.get("x-doot-error"), limited.headers.get("retry-after")]).toEqual([429, "rate_limited", "3"]);
  clock += 3_000; // 20 a minute: one more after 3 s
  expect((await post("/v1/text/gemini", NAMES)).status).toBe(200);
});

test("a provider that refuses the server key gives 502; a provider rate limit passes through", async () => {
  fake.onPost = () => new Response("denied", { status: 403 });
  expect(await refusal(await post("/v1/text/gemini", NAMES))).toEqual([502, "upstream_unavailable", "upstream_unavailable"]);
  fake.onPost = () => new Response("{}", { status: 429, headers: { "Retry-After": "7" } });
  const limited = await post("/v1/text/gemini", NAMES);
  expect([limited.status, limited.headers.get("retry-after")]).toEqual([429, "7"]);
});
