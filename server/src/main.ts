import { openDb } from "./db.ts";
import { createServer } from "./server.ts";

// Bun loads `.env` from the working directory by itself.
const keys = { gemini: Bun.env.GEMINI_API_KEY || undefined, sarvam: Bun.env.SARVAM_API_KEY || undefined, openai: Bun.env.OPENAI_API_KEY || undefined };
const port = Number(Bun.env.PORT ?? 8787);
if (!Number.isInteger(port) || port < 1 || port > 65_535) throw new Error(`PORT must be a port number, not "${Bun.env.PORT}"`);

const db = openDb(Bun.env.DOOT_DB || "doot.sqlite");
const server = createServer({ db, keys, port, hostname: Bun.env.HOST || "127.0.0.1" });

const ready = Object.entries(keys).filter(([, key]) => key).map(([route]) => route);
console.log(`Doot server at ${server.url}. Speech services with a key: ${ready.join(", ") || "none"}.`);

/** Saves the usage of open sessions before the process exits. */
async function shutdown() {
  await server.stop();
  db.close();
  process.exit(0);
}
process.on("SIGTERM", shutdown);
process.on("SIGINT", shutdown);
