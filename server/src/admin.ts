// Account commands for the operator. They change the database directly, so run them on the
// machine that holds it. A plan from these commands is free: Polar does not know about it.
import { parseArgs } from "node:util";
import { openDb } from "./db.ts";
import { PLANS, access, isPlanId } from "./plans.ts";

const USAGE = `Usage:
  bun run admin user <email>                              Create the account (or show that it exists).
  bun run admin plan <email> <plan> [--days N] [--minutes N]
                                                          Give a plan from now for N days (default 30).
                                                          Plans: ${Object.keys(PLANS).join(", ")}. --minutes replaces the plan's minutes.
  bun run admin revoke <email>                            End the plan now.
  bun run admin token <email>                             Print a new session token. It is shown once.
  bun run admin show <email>                              Show the plan and the usage of this period.
  bun run admin backup <path>                             Copy the whole database to a new file. Safe while the server runs.`;

function fail(message: string): never {
  console.error(message);
  process.exit(1);
}

/** A whole number above zero from an option, or the default when the option is absent. */
function positive(name: string, value: string | undefined, fallback: number): number {
  if (value === undefined) return fallback;
  const number = Number(value);
  return Number.isInteger(number) && number > 0 ? number : fail(`--${name} must be a whole number above zero.`);
}

const { positionals, values } = parseArgs({ args: Bun.argv.slice(2), allowPositionals: true, options: { days: { type: "string" }, minutes: { type: "string" } } });
const [command, email, plan] = positionals;

if (command === "backup") {
  const target = positionals[1] ?? fail(USAGE);
  if (await Bun.file(target).exists()) fail(`${target} exists. Choose a new path: a backup never replaces a file.`);
  const source = openDb(Bun.env.DOOT_DB || "doot.sqlite");
  source.backup(target);
  source.close();
  console.log(`Backup written to ${target}.`);
  process.exit(0);
}

if (!command || !email || !email.includes("@")) fail(USAGE);

const db = openDb(Bun.env.DOOT_DB || "doot.sqlite");
const now = Date.now();
const existing = () => db.userByEmail(email) ?? fail(`No account for ${email}. Create it with: bun run admin user ${email}`);

switch (command) {
  case "user": {
    const user = db.ensureUser(email, now);
    console.log(`Account ${user.email} (${user.id}).`);
    break;
  }
  case "plan": {
    if (!plan || !isPlanId(plan)) fail(`The plan must be one of: ${Object.keys(PLANS).join(", ")}.`);
    const days = positive("days", values.days, 30);
    const minutes = positive("minutes", values.minutes, PLANS[plan].minutes);
    const user = db.ensureUser(email, now);
    db.setSubscription(user.id, { plan, status: "active", allowanceMs: minutes * 60_000, periodStart: now, periodEnd: now + days * 86_400_000, billingId: null });
    console.log(`${user.email}: plan ${plan}, ${minutes} minutes, ${days} days from now. Usage before now does not count.`);
    break;
  }
  case "revoke": {
    const user = existing();
    const subscription = db.subscription(user.id) ?? fail(`${user.email} has no plan.`);
    db.setSubscription(user.id, { ...subscription, status: "revoked" });
    console.log(`${user.email}: plan revoked.`);
    break;
  }
  case "token": {
    const user = existing();
    console.log(db.createSession(user.id, now));
    break;
  }
  case "show": {
    const user = existing();
    const subscription = db.subscription(user.id);
    const usedMs = subscription ? db.usedMs(user.id, subscription.periodStart) : 0;
    console.log(JSON.stringify({ email: user.email, subscription, usedMinutes: Math.round(usedMs / 6000) / 10, access: access(subscription, usedMs, now).kind }, null, 2));
    break;
  }
  default:
    fail(USAGE);
}
db.close();
