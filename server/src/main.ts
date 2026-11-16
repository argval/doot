import { openDb } from "./db.ts";
import { createServer } from "./server.ts";
import type { Google } from "./signin.ts";

// Bun loads `.env` from the working directory by itself.
const keys = { gemini: Bun.env.GEMINI_API_KEY || undefined, sarvam: Bun.env.SARVAM_API_KEY || undefined, openai: Bun.env.OPENAI_API_KEY || undefined };
const port = Number(Bun.env.PORT ?? 8787);
if (!Number.isInteger(port) || port < 1 || port > 65_535) throw new Error(`PORT must be a port number, not "${Bun.env.PORT}"`);

const db = openDb(Bun.env.DOOT_DB || "doot.sqlite");
const google = googleFromEnv();
const server = createServer({ db, keys, google, port, hostname: Bun.env.HOST || "127.0.0.1" });

const ready = Object.entries(keys).filter(([, key]) => key).map(([route]) => route);
console.log(`Doot server at ${server.url}. Speech services with a key: ${ready.join(", ") || "none"}. Sign in with Google: ${google ? "on" : "off"}.`);

/** The Google sign-in settings: all three values, or none. `PUBLIC_URL` must be `https`, or `http` on localhost. */
function googleFromEnv(): Google | undefined {
  const { GOOGLE_CLIENT_ID: clientId, GOOGLE_CLIENT_SECRET: clientSecret, PUBLIC_URL: publicUrl } = Bun.env;
  if (!clientId && !clientSecret && !publicUrl) return undefined;
  if (!clientId || !clientSecret || !publicUrl) throw new Error("Set GOOGLE_CLIENT_ID, GOOGLE_CLIENT_SECRET, and PUBLIC_URL together, or none of them.");
  const url = new URL(publicUrl);
  const local = url.protocol === "http:" && ["localhost", "127.0.0.1"].includes(url.hostname);
  if ((url.protocol !== "https:" && !local) || url.pathname !== "/" || url.search || url.hash) throw new Error(`PUBLIC_URL must be an https origin with no path, not "${publicUrl}"`);
  return { clientId, clientSecret, publicUrl: url.origin };
}

/** Saves the usage of open sessions before the process exits. */
async function shutdown() {
  await server.stop();
  db.close();
  process.exit(0);
}
process.on("SIGTERM", shutdown);
process.on("SIGINT", shutdown);
