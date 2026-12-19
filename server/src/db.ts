import { Database } from "bun:sqlite";
import { STATUSES, isPlanId, type Subscription, type SubscriptionStatus } from "./plans.ts";

// ponytail: no migrations. Every statement is "IF NOT EXISTS". Add a migration step the first
// time a table changes after real users exist.
const SCHEMA = `
CREATE TABLE IF NOT EXISTS users (
  id TEXT PRIMARY KEY,
  email TEXT NOT NULL UNIQUE,
  created_at INTEGER NOT NULL,
  google_sub TEXT UNIQUE
);
CREATE TABLE IF NOT EXISTS sessions (
  token_hash TEXT PRIMARY KEY,
  user_id TEXT NOT NULL REFERENCES users (id),
  created_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS subscriptions (
  user_id TEXT PRIMARY KEY REFERENCES users (id),
  plan TEXT NOT NULL,
  status TEXT NOT NULL CHECK (status IN (${STATUSES.map((status) => `'${status}'`).join(", ")})),
  allowance_ms INTEGER NOT NULL CHECK (allowance_ms >= 0),
  period_start INTEGER NOT NULL,
  period_end INTEGER NOT NULL CHECK (period_end > period_start),
  billing_id TEXT
);
CREATE TABLE IF NOT EXISTS usage (
  id INTEGER PRIMARY KEY,
  user_id TEXT NOT NULL REFERENCES users (id),
  live_id TEXT NOT NULL,
  route TEXT NOT NULL,
  ms INTEGER NOT NULL CHECK (ms > 0),
  created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS usage_user_time ON usage (user_id, created_at);
`;

export type User = { id: string; email: string };

type SubscriptionRow = { plan: string; status: SubscriptionStatus; allowance_ms: number; period_start: number; period_end: number; billing_id: string | null };

/** A session token is stored only as its SHA-256, so a copy of the database cannot sign in. */
function hashToken(token: string): string {
  return new Bun.CryptoHasher("sha256").update(token).digest("hex");
}

/** Emails are compared in lower case without outer spaces. */
export function normalizeEmail(email: string): string {
  return email.trim().toLowerCase();
}

/**
 * Opens (and creates) the database. `path` can be ":memory:" for tests.
 * `usage` is append-only: a row is added for audio sent and is never changed.
 */
export function openDb(path: string) {
  const db = new Database(path, { create: true, strict: true });
  db.run("PRAGMA journal_mode = WAL");
  db.run("PRAGMA foreign_keys = ON");
  db.run(SCHEMA);

  const userByEmail = db.query<User, [string]>("SELECT id, email FROM users WHERE email = ?");

  return {
    /** Returns the user with this email. Creates the user at the first call. */
    ensureUser(email: string, now: number): User {
      const normal = normalizeEmail(email);
      db.query("INSERT INTO users (id, email, created_at) VALUES (?, ?, ?) ON CONFLICT (email) DO NOTHING").run(crypto.randomUUID(), normal, now);
      const user = userByEmail.get(normal);
      if (!user) throw new Error("the user row is missing after its insert");
      return user;
    },

    userByEmail(email: string): User | null {
      return userByEmail.get(normalizeEmail(email));
    },

    userById(id: string): User | null {
      return db.query<User, [string]>("SELECT id, email FROM users WHERE id = ?").get(id);
    },

    /**
     * The account for a Google sign-in. A known Google account (`sub`) gets its account. Else an
     * account with this email is linked to it, but only when Google owns the email (`authoritative`)
     * and the account has no other Google account. `null` when the sign-in must be refused.
     */
    userForGoogle(sub: string, email: string, authoritative: boolean, now: number): User | null {
      const known = db.query<User, [string]>("SELECT id, email FROM users WHERE google_sub = ?").get(sub);
      if (known) return known;
      const normal = normalizeEmail(email);
      const row = db.query<User & { google_sub: string | null }, [string]>("SELECT id, email, google_sub FROM users WHERE email = ?").get(normal);
      if (!row) {
        const id = crypto.randomUUID();
        db.query("INSERT INTO users (id, email, created_at, google_sub) VALUES (?, ?, ?, ?)").run(id, normal, now, sub);
        return { id, email: normal };
      }
      if (row.google_sub !== null || !authoritative) return null;
      db.query("UPDATE users SET google_sub = ? WHERE id = ?").run(sub, row.id);
      return { id: row.id, email: row.email };
    },

    /** Makes a new session token for the user. The clear token exists only in the return value. */
    createSession(userId: string, now: number): string {
      const token = `doot_${Buffer.from(crypto.getRandomValues(new Uint8Array(32))).toString("base64url")}`;
      db.query("INSERT INTO sessions (token_hash, user_id, created_at) VALUES (?, ?, ?)").run(hashToken(token), userId, now);
      return token;
    },

    userForToken(token: string): User | null {
      return db
        .query<User, [string]>("SELECT users.id, users.email FROM sessions JOIN users ON users.id = sessions.user_id WHERE sessions.token_hash = ?")
        .get(hashToken(token));
    },

    revokeSession(token: string): void {
      db.query("DELETE FROM sessions WHERE token_hash = ?").run(hashToken(token));
    },

    /** Replaces the user's subscription. Each user has at most one. */
    setSubscription(userId: string, subscription: Subscription): void {
      db.query(
        `INSERT INTO subscriptions (user_id, plan, status, allowance_ms, period_start, period_end, billing_id) VALUES (?, ?, ?, ?, ?, ?, ?)
         ON CONFLICT (user_id) DO UPDATE SET plan = excluded.plan, status = excluded.status, allowance_ms = excluded.allowance_ms,
           period_start = excluded.period_start, period_end = excluded.period_end, billing_id = excluded.billing_id`,
      ).run(userId, subscription.plan, subscription.status, subscription.allowanceMs, subscription.periodStart, subscription.periodEnd, subscription.billingId);
    },

    /** The user's subscription, or `null`. A row with a plan this build does not know counts as none. */
    subscription(userId: string): Subscription | null {
      const row = db.query<SubscriptionRow, [string]>("SELECT plan, status, allowance_ms, period_start, period_end, billing_id FROM subscriptions WHERE user_id = ?").get(userId);
      if (!row || !isPlanId(row.plan)) return null;
      return { plan: row.plan, status: row.status, allowanceMs: row.allowance_ms, periodStart: row.period_start, periodEnd: row.period_end, billingId: row.billing_id };
    },

    /** Records audio sent in one live session. Whole milliseconds, more than zero. */
    addUsage(userId: string, liveId: string, route: string, ms: number, now: number): void {
      db.query("INSERT INTO usage (user_id, live_id, route, ms, created_at) VALUES (?, ?, ?, ?, ?)").run(userId, liveId, route, ms, now);
    },

    /** Milliseconds of audio the user sent at or after `since`. */
    usedMs(userId: string, since: number): number {
      const row = db.query<{ total: number }, [string, number]>("SELECT COALESCE(SUM(ms), 0) AS total FROM usage WHERE user_id = ? AND created_at >= ?").get(userId, since);
      return row?.total ?? 0;
    },

    /** Throws when the database cannot answer. The health check uses it. */
    ping(): void {
      db.query("SELECT 1").get();
    },

    /**
     * Writes a consistent copy of the whole database to a new file, while the server runs.
     * SQLite refuses a path that already exists, so a backup never replaces a file.
     */
    backup(path: string): void {
      db.query("VACUUM INTO ?").run(path);
    },

    close(): void {
      db.close();
    },
  };
}

export type Db = ReturnType<typeof openDb>;
