/** Minutes of cloud audio per billing period. Placeholder numbers until the real cost per minute is measured. */
export const PLANS = {
  beta: { name: "Beta", minutes: 300 },
  plus: { name: "Plus", minutes: 300 },
  pro: { name: "Pro", minutes: 1200 },
} as const;

export type PlanId = keyof typeof PLANS;

export function isPlanId(value: string): value is PlanId {
  return Object.hasOwn(PLANS, value);
}

/**
 * The state of a subscription. Allowed changes:
 * active → canceled_until_period_end → revoked; active ⇄ past_due → revoked;
 * canceled_until_period_end → active; revoked → active (a new purchase).
 */
export const STATUSES = ["active", "canceled_until_period_end", "past_due", "revoked"] as const;
export type SubscriptionStatus = (typeof STATUSES)[number];

/** Times are milliseconds since 1970. The period is `periodStart` up to, not including, `periodEnd`. */
export type Subscription = {
  plan: PlanId;
  status: SubscriptionStatus;
  allowanceMs: number;
  periodStart: number;
  periodEnd: number;
  /** The Polar subscription that pays for this plan. `null` for a plan that the admin gave. */
  billingId: string | null;
};

/** What an account may do now. The two refusals are also the relay's error codes. */
export type Access = { kind: "ok"; remainingMs: number } | { kind: "no_plan" } | { kind: "minutes_used_up" };

/**
 * Decides access from the subscription and the audio already used in its period.
 * A paid-up or canceled-but-paid period gives access. `past_due` and `revoked` do not.
 */
export function access(subscription: Subscription | null, usedMs: number, now: number): Access {
  if (!subscription) return { kind: "no_plan" };
  const paid = subscription.status === "active" || subscription.status === "canceled_until_period_end";
  if (!paid || now < subscription.periodStart || now >= subscription.periodEnd) return { kind: "no_plan" };
  const remainingMs = subscription.allowanceMs - usedMs;
  return remainingMs > 0 ? { kind: "ok", remainingMs } : { kind: "minutes_used_up" };
}
