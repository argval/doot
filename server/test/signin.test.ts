import { afterEach, beforeEach, expect, test } from "bun:test";
import { openDb, type Db } from "../src/db.ts";
import { createServer } from "../src/server.ts";

const NOW = 1_000_000_000;
const CLIENT = "client-id.apps.googleusercontent.com";
// The test vector of RFC 7636, appendix B.
const VERIFIER = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk";
const CHALLENGE = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM";

type Claims = Record<string, unknown>;
const GOOD: Claims = { aud: CLIENT, iss: "https://accounts.google.com", exp: NOW / 1000 + 3600, sub: "google-ana", email: "Ana@Example.com", email_verified: true };

/** An unsigned token with these claims. The server reads the claims and does not check the signature. */
const idToken = (claims: Claims) => `x.${Buffer.from(JSON.stringify(claims)).toString("base64url")}.x`;

let db: Db;
let clock: number;
let server: ReturnType<typeof createServer>;
/** A stand-in for Google's token endpoint. `reply` is its next answer; `bodies` holds what it got. */
let google: { reply: () => Response; bodies: URLSearchParams[]; server: Bun.Server<undefined> };

beforeEach(() => {
  clock = NOW;
  db = openDb(":memory:");
  const bodies: URLSearchParams[] = [];
  google = {
    reply: () => Response.json({ id_token: idToken(GOOD) }),
    bodies,
    server: Bun.serve({
      port: 0,
      async fetch(request) {
        bodies.push(new URLSearchParams(await request.text()));
        return google.reply();
      },
    }),
  };
  server = createServer({
    db,
    keys: {},
    port: 0,
    now: () => clock,
    google: { clientId: CLIENT, clientSecret: "GOOGLE-SECRET", publicUrl: "https://doot.example", authUrl: "https://google.example/auth", tokenUrl: `http://localhost:${google.server.port}/token` },
  });
});

afterEach(async () => {
  await server.stop();
  await google.server.stop(true);
  db.close();
});

/** Where a call redirects to, without following it. */
async function location(path: string): Promise<URL> {
  const response = await fetch(`${server.url}${path}`, { redirect: "manual" });
  expect(response.status).toBe(302);
  return new URL(response.headers.get("location") ?? "");
}

/** Runs `start`, and returns the `state` that Google would send back. */
async function start(): Promise<string> {
  return (await location(`/v1/auth/google/start?challenge=${CHALLENGE}`)).searchParams.get("state") ?? "";
}

const callback = async (state: string, rest = "code=GOOGLE-CODE") => (await location(`/v1/auth/google/callback?state=${state}&${rest}`)).href;
const exchange = (code: string | null, verifier = VERIFIER) => fetch(`${server.url}/v1/auth/exchange`, { method: "POST", body: JSON.stringify({ code, verifier }) });

/** Runs `start` and `callback`, and returns the one-time code for the app. */
async function oneTimeCode(): Promise<string> {
  const app = new URL(await callback(await start()));
  expect(app.href).toStartWith("doot://auth?code=");
  return app.searchParams.get("code") ?? "";
}

test("a sign-in gives a session token for the verified Google email", async () => {
  const consent = await location(`/v1/auth/google/start?challenge=${CHALLENGE}`);
  expect(consent.origin + consent.pathname).toBe("https://google.example/auth");
  expect(Object.fromEntries(consent.searchParams)).toMatchObject({ client_id: CLIENT, redirect_uri: "https://doot.example/v1/auth/google/callback", response_type: "code", scope: "openid email" });

  const app = new URL(await callback(consent.searchParams.get("state") ?? ""));
  expect(Object.fromEntries(google.bodies[0] ?? [])).toEqual({ code: "GOOGLE-CODE", client_id: CLIENT, client_secret: "GOOGLE-SECRET", redirect_uri: "https://doot.example/v1/auth/google/callback", grant_type: "authorization_code" });
  expect(app.href).not.toContain("GOOGLE");

  const session = (await (await exchange(app.searchParams.get("code"))).json()) as { token: string; email: string };
  expect(session.email).toBe("ana@example.com");
  const account = await fetch(`${server.url}/v1/account`, { headers: { Authorization: `Bearer ${session.token}` } });
  expect(await account.json()).toMatchObject({ email: "ana@example.com", plan: null, access: "no_plan" });
});

test("a one-time code works one time, and only with the verifier of the app that started", async () => {
  const stolen = await oneTimeCode();
  expect((await exchange(stolen, "a".repeat(43))).status).toBe(400);
  expect((await exchange(stolen)).status).toBe(400); // the wrong try used the code up

  const code = await oneTimeCode();
  expect((await exchange(code)).status).toBe(200);
  const again = await exchange(code);
  expect([again.status, again.headers.get("x-doot-error")]).toEqual([400, "bad_request"]);
});

test("the callback refuses a token that does not prove a verified email for this client", async () => {
  const refused: Claims[] = [{ ...GOOD, aud: "another-client" }, { ...GOOD, iss: "https://evil.example" }, { ...GOOD, exp: NOW / 1000 - 1 }, { ...GOOD, email_verified: false }, { ...GOOD, email_verified: "true" }, { ...GOOD, email: undefined }, { ...GOOD, sub: "" }];
  for (const claims of refused) {
    google.reply = () => Response.json({ id_token: idToken(claims) });
    expect(await callback(await start())).toBe("doot://auth?error=failed");
  }
  google.reply = () => Response.json({ id_token: "not a token" });
  expect(await callback(await start())).toBe("doot://auth?error=failed");
  google.reply = () => Response.json({ error: "invalid_grant" }, { status: 400 });
  expect(await callback(await start())).toBe("doot://auth?error=failed");
  expect(db.userByEmail("ana@example.com")).toBeNull();
});

test("an account belongs to its Google account; an email from another Google account links only when Google owns the email", async () => {
  const signIn = async (claims: Claims) => {
    google.reply = () => Response.json({ id_token: idToken(claims) });
    return callback(await start());
  };
  expect(await signIn(GOOD)).toStartWith("doot://auth?code=");
  // A later owner of ana@example.com (not a Gmail or Workspace address) cannot get Ana's account.
  expect(await signIn({ ...GOOD, sub: "google-new-owner" })).toBe("doot://auth?error=failed");
  // Ana keeps her account when her email changes.
  const code = new URL(await signIn({ ...GOOD, email: "ana@new.example" })).searchParams.get("code");
  expect(((await (await exchange(code)).json()) as { email: string }).email).toBe("ana@example.com");

  // An account that the admin made links to the first Google account only for a Gmail or Workspace address.
  db.ensureUser("bo@example.org", NOW);
  db.ensureUser("cy@gmail.com", NOW);
  db.ensureUser("di@school.example", NOW);
  expect(await signIn({ ...GOOD, sub: "google-bo", email: "bo@example.org" })).toBe("doot://auth?error=failed");
  expect(await signIn({ ...GOOD, sub: "google-cy", email: "cy@gmail.com" })).toStartWith("doot://auth?code=");
  expect(await signIn({ ...GOOD, sub: "google-di", email: "di@school.example", hd: "school.example" })).toStartWith("doot://auth?code=");
  expect(await signIn({ ...GOOD, sub: "google-cy-2", email: "cy@gmail.com" })).toBe("doot://auth?error=failed");
});

test("the callback needs a state from start, one time, and reports a user who said no", async () => {
  expect(await callback("unknown-state")).toBe("doot://auth?error=failed");
  expect(await callback(await start(), "error=access_denied")).toBe("doot://auth?error=access_denied");
  expect(await callback(await start(), "error=server_error")).toBe("doot://auth?error=failed");

  const state = await start();
  expect(await callback(state)).toStartWith("doot://auth?code=");
  expect(await callback(state)).toBe("doot://auth?error=failed");
  expect(google.bodies).toHaveLength(1); // Google is asked only for a known state with a code
});

test("the calls to Google that wait count toward the limit of waiting sign-ins", async () => {
  await server.stop();
  server = createServer({ db, keys: {}, port: 0, now: () => clock, google: { clientId: CLIENT, clientSecret: "S", publicUrl: "https://doot.example", authUrl: "https://google.example/auth", tokenUrl: `http://localhost:${google.server.port}/token`, maxWaiting: 2 } });
  google.reply = () => new Response(new ReadableStream({ start: () => {} })); // Google never finishes its answer
  const states = [await start(), await start()];
  for (const state of states) void fetch(`${server.url}/v1/auth/google/callback?state=${state}&code=c`, { redirect: "manual" }).catch(() => {});
  while (google.bodies.length < 2) await Bun.sleep(5);
  expect(await callback(await start())).toBe("doot://auth?error=failed"); // two calls wait, so Google is not asked
  expect(google.bodies).toHaveLength(2);
});

test("a sign-in that waits too long stops working", async () => {
  const state = await start();
  clock += 10 * 60_000;
  expect(await callback(state)).toBe("doot://auth?error=failed");

  const code = await oneTimeCode();
  clock += 2 * 60_000;
  expect((await exchange(code)).status).toBe(400);
});

test("start refuses a challenge that is not a SHA-256 in base64url", async () => {
  for (const challenge of ["", "short", `${CHALLENGE}=`, CHALLENGE.replace("-", "+")]) {
    const response = await fetch(`${server.url}/v1/auth/google/start?challenge=${encodeURIComponent(challenge)}`, { redirect: "manual" });
    expect([response.status, response.headers.get("x-doot-error")]).toEqual([400, "bad_request"]);
  }
});

test("a server without Google settings answers 503 to the sign-in calls", async () => {
  const plain = createServer({ db, keys: {}, port: 0 });
  const responses = [await fetch(`${plain.url}/v1/auth/google/start?challenge=${CHALLENGE}`, { redirect: "manual" }), await fetch(`${plain.url}/v1/auth/exchange`, { method: "POST", body: "{}" })];
  expect(responses.map((response) => response.status)).toEqual([503, 503]);
  await plain.stop();
});
