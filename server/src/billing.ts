// Payments with Polar (polar.sh). Polar sells the plans and sends a webhook for each change.
// A webhook only says which customer changed. The server then reads all subscriptions of that
// customer from Polar, so repeated webhooks and webhooks in the wrong order do no harm.
import { createHmac, timingSafeEqual } from "node:crypto";
import type { Db, User } from "./db.ts";
import { PLANS, isPlanId, type PlanId, type Subscription, type SubscriptionStatus } from "./plans.ts";

export type Polar = {
  /** An organization access token with the scopes checkouts:write, customer_sessions:write, and subscriptions:read. */
  accessToken: string;
  webhookSecret: string;
  /** The Polar product of each plan that a user can buy. */
  products: Partial<Record<PlanId, string>>;
  /** `https://api.polar.sh`, or `https://sandbox-api.polar.sh` for tests with no real money. */
  api: string;
};

/** A page at Polar to open in the browser, or the reason there is none. */
export type Billed = { url: string } | { error: "bad_request" | "upstream_unavailable"; message: string };

const API_VERSION = "2026-10";
const TIMEOUT_MS = 8_000;
/** A webhook with a timestamp further than this from the server clock is refused. */
const TOLERANCE_S = 300;
const UNAVAILABLE: Billed = { error: "upstream_unavailable", message: "Payments are not available. Try again." };

/**
 * The Doot status for a Polar subscription. `null` for `incomplete` (the first payment is
 * not done) and for a status that this version does not know: those change nothing.
 */
function statusOf(status: unknown, cancelAtPeriodEnd: boolean): SubscriptionStatus | null {
  switch (status) {
    case "active":
    case "trialing":
      return cancelAtPeriodEnd ? "canceled_until_period_end" : "active";
    case "past_due":
      return "past_due";
    case "canceled":
    case "unpaid":
    case "incomplete_expired":
    case "paused":
      return "revoked";
    default:
      return null;
  }
}

/**
 * True for a Polar subscription that Polar has not ended. The user changes it in Polar's portal.
 * Such an account cannot buy a second subscription, which would bill it two times. A period end
 * alone does not end it: the renewal webhook can come late.
 */
function managed(subscription: Subscription | null): boolean {
  return Boolean(subscription?.billingId) && subscription?.status !== "revoked";
}

/** Paid subscriptions first, then `past_due`, then ended ones. */
const RANK: Record<SubscriptionStatus, number> = { active: 0, canceled_until_period_end: 0, past_due: 1, revoked: 2 };

/** The order that picks the subscription an account follows: rank, then more minutes, then the later period end, then the id. */
function better(a: Subscription, b: Subscription): number {
  return RANK[a.status] - RANK[b.status] || b.allowanceMs - a.allowanceMs || b.periodEnd - a.periodEnd || (a.billingId ?? "").localeCompare(b.billingId ?? "");
}

/** The checkout, the portal, the plans for sale, and the webhook that keeps subscriptions current. */
export function createBilling(polar: Polar, db: Db, now: () => number) {
  // Polar signs with the decoded secret (endpoints made after 2026-09-08) or with its text (older ones).
  const keys = [Buffer.from(polar.webhookSecret.replace(/^whsec_/, ""), "base64"), Buffer.from(polar.webhookSecret, "utf8")];
  // ponytail: one webhook at a time, in this process. A later read then never loses to an earlier one. Use a lock in the store when there is more than one server.
  let queue: Promise<unknown> = Promise.resolve();

  /** One call to the Polar API. `null` when Polar cannot be reached. */
  async function call(method: "GET" | "POST", path: string, body?: unknown): Promise<{ status: number; body: Record<string, unknown> } | null> {
    try {
      const headers: Record<string, string> = { authorization: `Bearer ${polar.accessToken}`, "polar-version": API_VERSION };
      if (body) headers["content-type"] = "application/json";
      const reply = await fetch(`${polar.api}${path}`, { method, headers, body: body ? JSON.stringify(body) : undefined, signal: AbortSignal.timeout(TIMEOUT_MS) });
      if (!reply.ok) return { status: reply.status, body: {} };
      // A body that stalls or is not a JSON object is a failed call, not an empty answer.
      const json: unknown = await reply.json();
      if (typeof json !== "object" || json === null) throw new TypeError("the answer is not a JSON object");
      return { status: reply.status, body: json as Record<string, unknown> };
    } catch (error) {
      console.warn(`polar: ${method} failed: ${error instanceof Error ? error.name : "unknown error"}`);
      return null;
    }
  }

  /** The `https` page in a Polar answer. Other answers mean that payments do not work now. */
  function page(reply: Awaited<ReturnType<typeof call>>, field: string): Billed {
    const url = reply && reply.status < 300 ? reply.body[field] : null;
    if (typeof url === "string" && url.startsWith("https://")) return { url };
    if (reply) console.error(`polar: no page in the answer (HTTP ${reply.status})`);
    return UNAVAILABLE;
  }

  /** True when the webhook has a fresh timestamp and a signature made with the secret (the Standard Webhooks rules). */
  function signed(headers: Headers, body: string): boolean {
    const id = headers.get("webhook-id");
    const timestamp = headers.get("webhook-timestamp");
    const given = headers.get("webhook-signature");
    if (!id || !given || !timestamp || !/^\d+$/.test(timestamp)) return false;
    if (Math.abs(now() / 1000 - Number(timestamp)) > TOLERANCE_S) return false;
    const signatures = given.split(" ").filter((part) => part.startsWith("v1,")).map((part) => Buffer.from(part.slice(3), "base64"));
    return keys.some((key) => {
      const expected = createHmac("sha256", key).update(`${id}.${timestamp}.${body}`).digest();
      return signatures.some((signature) => signature.length === expected.length && timingSafeEqual(signature, expected));
    });
  }

  /** The Doot form of one Polar subscription. `null` for another product, a bad period, or a status that changes nothing. */
  function fromPolar(remote: unknown): Subscription | null {
    if (typeof remote !== "object" || remote === null) return null;
    const { id, status, product_id: product, cancel_at_period_end: cancels, current_period_start: start, current_period_end: end } = remote as Record<string, unknown>;
    const plan = (Object.keys(polar.products) as PlanId[]).find((key) => polar.products[key] === product);
    const mapped = statusOf(status, cancels === true);
    const periodStart = Date.parse(String(start));
    const periodEnd = Date.parse(String(end));
    if (typeof id !== "string" || !plan || !mapped || !(periodEnd > periodStart)) return null;
    return { plan, status: mapped, allowanceMs: PLANS[plan].minutes * 60_000, periodStart, periodEnd, billingId: id };
  }

  /**
   * Reads all subscriptions of one account from Polar and keeps the best one (see `better`).
   * A free plan from the admin that still runs is not ended by a subscription that gives no access.
   * `false` when the read failed and Polar must send the webhook again.
   */
  async function sync(userId: string): Promise<boolean> {
    const user = db.userById(userId);
    if (!user) {
      console.warn("polar: a webhook for a customer that is not a Doot account");
      return true;
    }
    // ponytail: the first 100 subscriptions only. Polar allows one live subscription for each customer by default.
    const reply = await call("GET", `/v1/subscriptions/?${new URLSearchParams({ external_customer_id: user.id, limit: "100" })}`);
    if (reply?.status !== 200 || !Array.isArray(reply.body.items)) return false;
    const best = reply.body.items.map(fromPolar).filter((item) => item !== null).sort(better)[0];
    if (!best) return true;
    const current = db.subscription(user.id);
    const free = current?.billingId === null && current.status === "active" && now() < current.periodEnd;
    if (free && RANK[best.status] > 0) return true;
    db.setSubscription(user.id, best);
    console.log(`polar: user ${user.id} plan ${best.plan} is ${best.status}`);
    return true;
  }

  return {
    /** The plans this user can buy now. Empty for an account that already pays for one. */
    plans(user: User) {
      if (managed(db.subscription(user.id))) return [];
      // `price` is `null` until the prices are decided. The checkout page shows the price.
      return (Object.keys(polar.products) as PlanId[]).map((id) => ({ id, name: PLANS[id].name, minutes: PLANS[id].minutes, price: null }));
    },

    /** A Polar checkout page for this plan. Polar keeps the user id, and sends it back in each webhook. */
    async checkout(user: User, plan: unknown): Promise<Billed> {
      const product = typeof plan === "string" && isPlanId(plan) ? polar.products[plan] : undefined;
      if (!product) return { error: "bad_request", message: "This plan is not for sale." };
      if (managed(db.subscription(user.id))) return { error: "bad_request", message: "This account already has a plan. Use Manage plan to change it." };
      return page(await call("POST", "/v1/checkouts/", { products: [product], external_customer_id: user.id, customer_email: user.email }), "url");
    },

    /** Polar's page where the user changes or cancels the plan and the payment method. */
    async portal(user: User): Promise<Billed> {
      const reply = await call("POST", "/v1/customer-sessions/", { external_customer_id: user.id });
      if (reply?.status === 404 || reply?.status === 422) return { error: "bad_request", message: "This account has no plan to manage." };
      return page(reply, "customer_portal_url");
    },

    /** Handles one webhook. Returns the HTTP status: 202 (done, or not about a subscription), 403 (bad signature), 500 (send it again). */
    async webhook(headers: Headers, body: string): Promise<number> {
      if (!signed(headers, body)) return 403;
      let event: { type?: unknown; data?: { customer?: { external_id?: unknown } | null } | null } | null;
      try {
        event = JSON.parse(body);
      } catch {
        return 202;
      }
      // The signature proves that Polar sent the customer's external id: the Doot user id from the checkout.
      const userId = typeof event?.type === "string" && event.type.startsWith("subscription.") ? event.data?.customer?.external_id : null;
      if (typeof userId !== "string" || !userId) return 202;
      const done = queue.then(() => sync(userId));
      queue = done.catch(() => undefined);
      return (await done.catch(() => false)) ? 202 : 500;
    },
  };
}
