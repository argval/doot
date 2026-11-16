import { afterEach, beforeEach, expect, test } from "bun:test";
import { createHmac } from "node:crypto";
import { openDb, type Db } from "../src/db.ts";
import { createServer } from "../src/server.ts";

const NOW = Date.parse("2026-11-16T10:00:00Z");
const DAY = 86_400_000;
const PLUS = "11111111-1111-4111-8111-111111111111";
const PRO = "22222222-2222-4222-8222-222222222222";
const SUB = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const OTHER_SUB = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
// A Standard Webhooks secret: the key is the base64 text after the prefix, decoded.
const SECRET = `whsec_${Buffer.from("a webhook key of 32 bytes length").toString("base64")}`;

type Remote = Record<string, unknown>;
type Seen = { method: string; path: string; headers: Headers; body: unknown };

let db: Db;
let clock: number;
let server: ReturnType<typeof createServer>;
let token: string;
let userId: string;
/** A stand-in for the Polar API. `subscriptions` is what it knows; `fail` makes each call answer 500; `broken` makes a list answer 200 with bad JSON. */
let polar: { subscriptions: Map<string, Remote>; seen: Seen[]; fail: boolean; broken: boolean; server: Bun.Server<undefined> };

/** A Polar subscription of the test user, one day into a 30-day period. */
const subscription = (changes: Remote = {}): Remote => ({
  id: SUB,
  status: "active",
  product_id: PLUS,
  cancel_at_period_end: false,
  current_period_start: new Date(NOW - DAY).toISOString(),
  current_period_end: new Date(NOW + 29 * DAY).toISOString(),
  customer: { external_id: userId },
  ...changes,
});

beforeEach(() => {
  clock = NOW;
  db = openDb(":memory:");
  const user = db.ensureUser("ana@example.com", NOW);
  userId = user.id;
  token = db.createSession(user.id, NOW);
  const seen: Seen[] = [];
  const subscriptions = new Map<string, Remote>();
  polar = {
    subscriptions,
    seen,
    fail: false,
    broken: false,
    server: Bun.serve({
      port: 0,
      async fetch(request) {
        const url = new URL(request.url);
        const path = url.pathname;
        seen.push({ method: request.method, path, headers: request.headers, body: request.method === "POST" ? await request.json() : null });
        if (polar.fail) return new Response("down", { status: 500 });
        if (path === "/v1/checkouts/") return Response.json({ url: "https://polar.example/checkout/1" }, { status: 201 });
        if (path === "/v1/customer-sessions/") return subscriptions.size ? Response.json({ customer_portal_url: "https://polar.example/portal/1" }, { status: 201 }) : Response.json({ error: "ResourceNotFound" }, { status: 404 });
        if (path !== "/v1/subscriptions/") return Response.json({ error: "ResourceNotFound" }, { status: 404 });
        if (polar.broken) return new Response("{", { headers: { "content-type": "application/json" } });
        const customer = url.searchParams.get("external_customer_id");
        return Response.json({ items: [...subscriptions.values()].filter((item) => (item.customer as { external_id: string }).external_id === customer), pagination: {} });
      },
    }),
  };
  server = createServer({
    db,
    keys: {},
    port: 0,
    now: () => clock,
    polar: { accessToken: "polar_oat_TEST", webhookSecret: SECRET, products: { plus: PLUS, pro: PRO }, api: `http://localhost:${polar.server.port}` },
  });
});

afterEach(async () => {
  await server.stop();
  await polar.server.stop(true);
  db.close();
});

type Account = { plan: string | null; status: string | null; periodEnd: string | null; allowanceSeconds: number; usedSeconds: number; access: string; plans: { id: string; name: string; minutes: number; price: string | null }[] };
const account = async () => (await (await fetch(`${server.url}/v1/account`, { headers: { Authorization: `Bearer ${token}` } })).json()) as Account;
const post = (path: string, body?: unknown, bearer = token) => fetch(`${server.url}${path}`, { method: "POST", headers: { Authorization: `Bearer ${bearer}` }, body: body ? JSON.stringify(body) : undefined });
const refusal = async (response: Response) => [response.status, response.headers.get("x-doot-error")];

/** Sends a webhook the way Polar does. `key` is the HMAC key; `at` is the timestamp in the header. */
function deliver(event: unknown, key: Buffer = Buffer.from(SECRET.slice(6), "base64"), at = clock): Promise<Response> {
  const body = JSON.stringify(event);
  const timestamp = String(Math.floor(at / 1000));
  const signature = createHmac("sha256", key).update(`msg_1.${timestamp}.${body}`).digest("base64");
  return fetch(`${server.url}/v1/billing/webhook`, { method: "POST", headers: { "webhook-id": "msg_1", "webhook-timestamp": timestamp, "webhook-signature": `v1,${signature}` }, body });
}

/** The webhook Polar sends for a subscription: the event names it and its customer. */
const eventFor = (remote: Remote, type = "subscription.updated") => ({ type, data: { id: remote.id, customer: remote.customer } });

/** Sets what Polar knows about a subscription, then delivers the webhook for it. */
async function polarSays(remote: Remote, type = "subscription.updated"): Promise<number> {
  polar.subscriptions.set(String(remote.id), remote);
  return (await deliver(eventFor(remote, type))).status;
}

test("the checkout asks Polar for a page for this user and plan", async () => {
  expect((await account()).plans).toEqual([
    { id: "plus", name: "Plus", minutes: 300, price: null },
    { id: "pro", name: "Pro", minutes: 1200, price: null },
  ]);
  const response = await post("/v1/billing/checkout", { plan: "pro" });
  expect(await response.json()).toEqual({ url: "https://polar.example/checkout/1" });
  const call = polar.seen[0];
  expect([call?.method, call?.path, call?.headers.get("authorization"), call?.headers.get("polar-version")]).toEqual(["POST", "/v1/checkouts/", "Bearer polar_oat_TEST", "2026-10"]);
  expect(call?.body).toEqual({ products: [PRO], external_customer_id: userId, customer_email: "ana@example.com" });
});

test("the checkout refuses a plan that is not for sale, a missing token, and a Polar that is down", async () => {
  for (const plan of ["beta", "gold", 7, undefined]) expect(await refusal(await post("/v1/billing/checkout", { plan }))).toEqual([400, "bad_request"]);
  expect(await refusal(await post("/v1/billing/checkout", { plan: "plus" }, "doot_wrong"))).toEqual([401, "unauthorized"]);
  expect(polar.seen).toEqual([]);
  polar.fail = true;
  expect(await refusal(await post("/v1/billing/checkout", { plan: "plus" }))).toEqual([502, "upstream_unavailable"]);
});

test("a webhook makes the plan active, and the account then manages it in the portal", async () => {
  expect(await refusal(await post("/v1/billing/portal"))).toEqual([400, "bad_request"]); // Polar does not know this user yet
  expect(await polarSays(subscription(), "subscription.active")).toBe(202);
  expect(await account()).toMatchObject({ plan: "plus", status: "active", periodEnd: new Date(NOW + 29 * DAY).toISOString(), allowanceSeconds: 300 * 60, access: "ok", plans: [] });

  expect(await refusal(await post("/v1/billing/checkout", { plan: "pro" }))).toEqual([400, "bad_request"]); // no second subscription
  expect(await (await post("/v1/billing/portal")).json()).toEqual({ url: "https://polar.example/portal/1" });
  expect(polar.seen.at(-1)?.body).toEqual({ external_customer_id: userId });
});

test("the account follows the subscription: change of plan, cancel, failed payment, end", async () => {
  await polarSays(subscription({ product_id: PRO }));
  expect(await account()).toMatchObject({ plan: "pro", allowanceSeconds: 1200 * 60, access: "ok" });
  await polarSays(subscription({ cancel_at_period_end: true }), "subscription.canceled");
  expect(await account()).toMatchObject({ plan: "plus", status: "canceled_until_period_end", access: "ok", plans: [] });
  await polarSays(subscription({ status: "past_due" }), "subscription.past_due");
  expect(await account()).toMatchObject({ status: "past_due", access: "no_plan", plans: [] }); // the user repairs the payment in the portal
  await polarSays(subscription({ status: "canceled" }), "subscription.revoked");
  const ended = await account();
  expect(ended).toMatchObject({ status: "revoked", access: "no_plan" });
  expect(ended.plans.map((plan) => plan.id)).toEqual(["plus", "pro"]); // the user can buy again
});

test("a new period starts the count of minutes again", async () => {
  await polarSays(subscription());
  db.addUsage(userId, "live-1", "gemini", 90_000, NOW - 1_000);
  expect((await account()).usedSeconds).toBe(90);
  clock = NOW + 29 * DAY;
  await polarSays(subscription({ current_period_start: new Date(clock).toISOString(), current_period_end: new Date(clock + 30 * DAY).toISOString() }), "subscription.cycled");
  expect(await account()).toMatchObject({ usedSeconds: 0, access: "ok", periodEnd: new Date(clock + 30 * DAY).toISOString() });
});

test("the server reads the subscriptions from Polar, so an old or repeated webhook changes nothing", async () => {
  await polarSays(subscription());
  await polarSays(subscription({ status: "canceled" }));
  // Polar sends an older "active" event late. What Polar knows now is still "canceled".
  const late = { type: "subscription.active", data: { id: SUB, status: "active", customer: { external_id: userId } } };
  expect((await deliver(late)).status).toBe(202);
  expect((await deliver(late)).status).toBe(202);
  expect(await account()).toMatchObject({ status: "revoked", access: "no_plan" });
});

test("a webhook with a wrong signature or an old timestamp is refused and changes nothing", async () => {
  polar.subscriptions.set(SUB, subscription());
  const event = eventFor(subscription(), "subscription.active");
  expect((await deliver(event, Buffer.from("another key"))).status).toBe(403);
  expect((await deliver(event, undefined, clock - 301_000)).status).toBe(403);
  expect((await deliver(event, undefined, clock + 301_000)).status).toBe(403);
  expect((await fetch(`${server.url}/v1/billing/webhook`, { method: "POST", body: JSON.stringify(event) })).status).toBe(403);
  expect(polar.seen).toEqual([]);
  expect((await account()).plan).toBeNull();

  expect((await deliver(event, Buffer.from(SECRET, "utf8"))).status).toBe(202); // the key form of older Polar endpoints
  expect((await account()).plan).toBe("plus");
});

test("a webhook is answered with 500 when Polar cannot be read or sends a broken answer, so Polar sends it again", async () => {
  polar.subscriptions.set(SUB, subscription());
  const event = eventFor(subscription(), "subscription.active");
  polar.fail = true;
  expect((await deliver(event)).status).toBe(500);
  polar.fail = false;
  polar.broken = true;
  expect((await deliver(event)).status).toBe(500);
  expect((await account()).plan).toBeNull();
  polar.broken = false;
  expect((await deliver(event)).status).toBe(202);
  expect((await account()).plan).toBe("plus");
});

test("with two subscriptions, the account follows the better one in any order", async () => {
  await polarSays(subscription({ id: OTHER_SUB, product_id: PRO }));
  await polarSays(subscription()); // Plus arrives last, but Pro gives more minutes
  expect(await account()).toMatchObject({ plan: "pro", status: "active" });
  await polarSays(subscription({ status: "canceled" }), "subscription.revoked");
  expect(await account()).toMatchObject({ plan: "pro", status: "active", access: "ok" });
  await polarSays(subscription({ id: OTHER_SUB, product_id: PRO, status: "past_due" }));
  expect(await account()).toMatchObject({ plan: "pro", status: "past_due" }); // a failed payment is better than an ended plan: it can be repaired
});

test("a subscription that gives no access does not end a free plan from the admin", async () => {
  db.setSubscription(userId, { plan: "beta", status: "active", allowanceMs: 60_000, periodStart: NOW - DAY, periodEnd: NOW + DAY, billingId: null });
  await polarSays(subscription({ status: "incomplete" })); // the first payment is not done
  await polarSays(subscription({ status: "incomplete_expired" })); // the user left the checkout
  expect(await account()).toMatchObject({ plan: "beta", access: "ok" });
  await polarSays(subscription());
  expect(await account()).toMatchObject({ plan: "plus", status: "active" });
});

test("a paid subscription stays managed after its period end until Polar says it ended", async () => {
  await polarSays(subscription());
  clock = NOW + 30 * DAY; // the period ended, and the renewal webhook is late
  expect((await account()).plans).toEqual([]);
  expect(await refusal(await post("/v1/billing/checkout", { plan: "pro" }))).toEqual([400, "bad_request"]);
});

test("webhooks that are not about a Doot subscription are accepted and ignored", async () => {
  expect((await deliver({ type: "order.paid", data: { customer: { external_id: userId } } })).status).toBe(202);
  expect((await deliver({ type: "subscription.active", data: { id: SUB } })).status).toBe(202);
  expect((await deliver({ type: "subscription.active", data: { id: SUB, customer: { external_id: "not-a-user" } } })).status).toBe(202);
  expect(polar.seen).toEqual([]);
  expect(await polarSays(subscription({ id: OTHER_SUB, product_id: "33333333-3333-4333-8333-333333333333" }))).toBe(202); // a product that is not a plan
  expect(await polarSays(subscription({ current_period_end: null }))).toBe(202);
  expect((await account()).plan).toBeNull();
});

test("a server without Polar settings sells no plan", async () => {
  const plain = createServer({ db, keys: {}, port: 0, now: () => clock });
  const headers = { Authorization: `Bearer ${token}` };
  expect(((await (await fetch(`${plain.url}/v1/account`, { headers })).json()) as Account).plans).toEqual([]);
  expect(await refusal(await fetch(`${plain.url}/v1/billing/checkout`, { method: "POST", headers, body: '{"plan":"plus"}' }))).toEqual([502, "upstream_unavailable"]);
  expect((await fetch(`${plain.url}/v1/billing/webhook`, { method: "POST", body: "{}" })).status).toBe(404);
  await plain.stop();
});
