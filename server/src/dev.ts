import { chmodSync, existsSync, mkdirSync, readFileSync, unlinkSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { openDb } from "./db.ts";
import { PLANS } from "./plans.ts";
import { createServer, type Keys } from "./server.ts";

const ROOT = fileURLToPath(new URL("../../", import.meta.url));

/** Reads only speech keys. Google, Polar, HOST, and DOOT_DB never configure the dev server. */
export function developmentKeys(env: Record<string, string | undefined>): Keys {
  const keys = {
    gemini: env.GEMINI_API_KEY?.trim() || undefined,
    sarvam: env.SARVAM_API_KEY?.trim() || undefined,
    openai: env.OPENAI_API_KEY?.trim() || undefined,
  };
  if (!Object.values(keys).some(Boolean)) {
    throw new Error("No speech keys found. Copy .env.example to .env in the repo root and set GEMINI_API_KEY (or SARVAM_API_KEY / OPENAI_API_KEY).");
  }
  return keys;
}

/** Starts the normal relay on loopback with a private dev account. No provider is called at startup. */
export async function startDevelopment(options: { directory: string; keys: Keys; port?: number }) {
  const port = options.port ?? 8787;
  const directory = resolve(options.directory);
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  chmodSync(directory, 0o700);
  const tokenFile = join(directory, "token");
  const db = openDb(join(directory, "doot.sqlite"));
  let server: ReturnType<typeof createServer>;
  try {
    server = createServer({ db, keys: options.keys, hostname: "127.0.0.1", port });
  } catch {
    db.close();
    throw new Error(`Cannot start the local Doot server on port ${port}. Check whether another process uses it; stop that process or quit the other dev session.`);
  }

  try {
    const now = Date.now();
    const user = db.ensureUser("dev@example.test", now);
    db.setSubscription(user.id, {
      plan: "beta", status: "active", allowanceMs: PLANS.beta.minutes * 60_000,
      periodStart: now, periodEnd: now + 30 * 86_400_000, billingId: null,
    });
    if (existsSync(tokenFile)) db.revokeSession(readFileSync(tokenFile, "utf8"));
    const token = db.createSession(user.id, now);
    writeFileSync(tokenFile, token, { mode: 0o600 });
    chmodSync(tokenFile, 0o600);
    chmodSync(join(directory, "doot.sqlite"), 0o600);

    const account = await fetch(`${server.url}/v1/account`, {
      headers: { Authorization: `Bearer ${token}` }, signal: AbortSignal.timeout(5_000),
    });
    if (!account.ok) throw new Error("The local dev account check failed. Restart scripts/dev.sh.");

    let stopping: Promise<void> | undefined;
    return {
      url: server.url,
      tokenFile,
      /** Flushes usage, revokes this run's token, and releases the database exactly once. */
      stop(): Promise<void> {
        return stopping ??= (async () => {
          await server.stop();
          db.revokeSession(token);
          if (existsSync(tokenFile) && readFileSync(tokenFile, "utf8") === token) unlinkSync(tokenFile);
          db.close();
        })();
      },
    };
  } catch (error) {
    await server.stop();
    db.close();
    throw error;
  }
}

/** Runs the local server and, by default, keeps it alive for the lifetime of the Debug app. */
async function main() {
  const mode = Bun.argv[2];
  if (![undefined, "--check", "--server-only"].includes(mode)) throw new Error("Use scripts/dev.sh [--skip-core | --skip-build | --server-only].");
  const keys = developmentKeys(Bun.env);
  const ready = Object.entries(keys).filter(([, key]) => key).map(([route]) => route);
  console.log(`Speech keys available: ${ready.join(", ")}. Missing services cannot run captions.`);
  if (mode === "--check") return;

  const directory = join(ROOT, ".dev");
  const app = join(ROOT, "macos/build/DerivedData/Build/Products/Debug/Doot.app/Contents/MacOS/Doot");
  if (mode !== "--server-only" && !existsSync(app)) throw new Error("Debug app is missing. Run scripts/dev.sh without --skip-build.");
  const dev = await startDevelopment({ directory, keys });
  console.log(`Local server: ${dev.url}. Account: dev@example.test, ${PLANS.beta.minutes} test minutes (reset each start).`);
  console.log("Google and payments are off. Capture, import, and name learning use real paid APIs.");
  console.log("Press Ctrl+C to stop. Server messages appear here; app logs are in .dev/app.log.");

  let appProcess: ReturnType<typeof Bun.spawn> | undefined;
  /** Stops only the app and server started by this command. */
  async function shutdown() {
    appProcess?.kill();
    await dev.stop();
  }
  process.once("SIGINT", () => { void shutdown(); });
  process.once("SIGTERM", () => { void shutdown(); });
  if (mode === "--server-only") return;

  try {
    // Provider and billing secrets are deliberately absent from the app's environment.
    const log = Bun.file(join(directory, "app.log"));
    appProcess = Bun.spawn([app], {
      env: {
        HOME: Bun.env.HOME, PATH: Bun.env.PATH, USER: Bun.env.USER,
        LOGNAME: Bun.env.LOGNAME, TMPDIR: Bun.env.TMPDIR, LANG: Bun.env.LANG,
        DOOT_DEV_TOKEN_FILE: dev.tokenFile,
      },
      stdout: log, stderr: log,
    });
    const code = await appProcess.exited;
    if (code !== 0 && code !== 130 && code !== 143) process.exitCode = code;
  } finally {
    await shutdown();
  }
}

if (import.meta.main) {
  // Only this entry point writes logs; importing it in offline tests has no side effects.
  process.umask(0o077);
  try {
    await main();
  } catch (error) {
    console.error(error instanceof Error ? error.message : "Local development setup failed.");
    process.exitCode = 1;
  }
}
