// Sign in with Google for a desktop app. The server runs Google's code flow, so the app never
// holds a Google credential. A verifier that only the app knows (the PKCE idea) protects the
// last step: another app that catches the `doot://` redirect cannot use the code.
import type { Db, User } from "./db.ts";

export type Google = {
  clientId: string;
  clientSecret: string;
  /** The public base URL of this server. Google sends the browser back to it. */
  publicUrl: string;
  authUrl?: string;
  tokenUrl?: string;
  /** The most sign-ins that can wait at one time, in each step. Default 10,000. */
  maxWaiting?: number;
};

/** Where the browser ends. The app's sign-in window catches this URL. */
const APP = "doot://auth";
const FAILED = `${APP}?error=failed`;
const ISSUERS = ["https://accounts.google.com", "accounts.google.com"];
const START_TTL_MS = 10 * 60_000;
const CODE_TTL_MS = 2 * 60_000;
const GOOGLE_TIMEOUT_MS = 10_000;

const random = () => Buffer.from(crypto.getRandomValues(new Uint8Array(32))).toString("base64url");
const sha256 = (text: string) => new Bun.CryptoHasher("sha256").update(text).digest("base64url");

/**
 * Values that can be taken one time, before they are `ttlMs` old.
 * `put` returns the random key, or `null` when too many values wait.
 */
function once<T>(ttlMs: number, max: number, now: () => number) {
  // ponytail: in memory, and each `put` scans all entries. One process and at most `max` entries; use a store when there is more than one server.
  const held = new Map<string, { value: T; at: number }>();
  return {
    put(value: T): string | null {
      for (const [key, entry] of held) if (now() - entry.at >= ttlMs) held.delete(key);
      if (held.size >= max) return null;
      const key = random();
      held.set(key, { value, at: now() });
      return key;
    },
    take(key: string): T | null {
      const entry = held.get(key);
      held.delete(key);
      return entry && now() - entry.at < ttlMs ? entry.value : null;
    },
  };
}

/**
 * The Google account (`sub`) and verified email in a Google ID token, or `null`. The token comes
 * straight from Google over TLS, so its signature is not checked. The claims are checked. Google
 * owns the email (`authoritative`) only for Gmail and Workspace (`hd`) accounts; for other
 * addresses, "verified" can be from a time when another person had the mailbox.
 */
function googleIdentity(idToken: unknown, clientId: string, now: number): { sub: string; email: string; authoritative: boolean } | null {
  if (typeof idToken !== "string") return null;
  let claims: unknown;
  try {
    claims = JSON.parse(Buffer.from(idToken.split(".")[1] ?? "", "base64url").toString("utf8"));
  } catch {
    return null;
  }
  if (typeof claims !== "object" || claims === null) return null;
  const { aud, iss, exp, sub, email, email_verified, hd } = claims as Record<string, unknown>;
  const valid = aud === clientId && typeof iss === "string" && ISSUERS.includes(iss) && typeof exp === "number" && exp * 1000 > now && email_verified === true;
  if (!valid || typeof sub !== "string" || !sub || typeof email !== "string" || !email.includes("@")) return null;
  return { sub, email, authoritative: email.toLowerCase().endsWith("@gmail.com") || (typeof hd === "string" && hd.length > 0) };
}

/**
 * The three steps of a sign-in: `start` (the app opens a browser), `callback` (Google sends
 * the browser back), and `exchange` (the app swaps the one-time code for a session token).
 */
export function createSignIn(google: Google, db: Db, now: () => number) {
  const redirectUri = `${google.publicUrl}/v1/auth/google/callback`;
  /** The challenge of each sign-in that waits for Google, by `state`. */
  const max = google.maxWaiting ?? 10_000;
  const started = once<string>(START_TTL_MS, max, now);
  /** The user and the challenge of each sign-in that waits for the app, by one-time code. */
  const codes = once<{ challenge: string; user: User }>(CODE_TTL_MS, max, now);
  /** Calls to Google that have not answered yet. Their `state` is already taken, so `started` does not count them. */
  let asking = 0;

  return {
    /** The Google page to open, or `null` when the challenge is not a SHA-256 in base64url or too many sign-ins wait. */
    start(challenge: string | null): string | null {
      if (!challenge || !/^[A-Za-z0-9_-]{43}$/.test(challenge)) return null;
      const state = started.put(challenge);
      if (!state) return null;
      const query = new URLSearchParams({ client_id: google.clientId, redirect_uri: redirectUri, response_type: "code", scope: "openid email", state, prompt: "select_account" });
      return `${google.authUrl ?? "https://accounts.google.com/o/oauth2/v2/auth"}?${query}`;
    },

    /** Swaps Google's code for the user's verified email. Returns the `doot://` URL that ends the browser part. */
    async callback(params: URLSearchParams): Promise<string> {
      const challenge = started.take(params.get("state") ?? "");
      if (!challenge) return FAILED;
      if (params.get("error") === "access_denied") return `${APP}?error=access_denied`;
      const code = params.get("code");
      if (!code || asking >= max) return FAILED;
      let idToken: unknown;
      asking += 1;
      try {
        const body = new URLSearchParams({ code, client_id: google.clientId, client_secret: google.clientSecret, redirect_uri: redirectUri, grant_type: "authorization_code" });
        const reply = await fetch(google.tokenUrl ?? "https://oauth2.googleapis.com/token", { method: "POST", body, signal: AbortSignal.timeout(GOOGLE_TIMEOUT_MS) });
        if (!reply.ok) throw new Error(`HTTP ${reply.status}`);
        idToken = ((await reply.json()) as { id_token?: unknown } | null)?.id_token;
      } catch (error) {
        console.warn(`sign-in: Google did not accept the code: ${error instanceof Error ? error.message : "unknown error"}`);
        return FAILED;
      } finally {
        asking -= 1;
      }
      const identity = googleIdentity(idToken, google.clientId, now());
      if (!identity) {
        console.warn("sign-in: the ID token has no verified email for this client");
        return FAILED;
      }
      const user = db.userForGoogle(identity.sub, identity.email, identity.authoritative, now());
      if (!user) {
        console.warn("sign-in: the email belongs to an account of another Google account");
        return FAILED;
      }
      const key = codes.put({ challenge, user });
      return key ? `${APP}?code=${key}` : FAILED;
    },

    /** Makes a session for the one-time code, when the verifier matches the challenge from `start`. A code works one time. */
    exchange(code: unknown, verifier: unknown): { token: string; email: string } | null {
      if (typeof code !== "string" || typeof verifier !== "string") return null;
      const login = codes.take(code);
      if (!login || sha256(verifier) !== login.challenge) return null;
      return { token: db.createSession(login.user.id, now()), email: login.user.email };
    },
  };
}
