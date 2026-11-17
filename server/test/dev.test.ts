import { afterEach, beforeEach, expect, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { developmentKeys, startDevelopment } from "../src/dev.ts";

let directory: string;
let dev: Awaited<ReturnType<typeof startDevelopment>> | undefined;
const keys = { gemini: "offline-test-key" };

beforeEach(() => { directory = mkdtempSync(join(tmpdir(), "doot-dev-test-")); });
afterEach(async () => {
  await dev?.stop();
  dev = undefined;
  rmSync(directory, { recursive: true, force: true });
});

test("keys require a speech service and ignore account, database, and host configuration", () => {
  expect(() => developmentKeys({ GEMINI_API_KEY: "  ", POLAR_ACCESS_TOKEN: "unused" })).toThrow("No speech keys");
  expect(developmentKeys({ GEMINI_API_KEY: " test ", HOST: "0.0.0.0", DOOT_DB: "real.sqlite" }))
    .toEqual({ gemini: "test", sarvam: undefined, openai: undefined });
});

test("dev account works through normal authentication with a private database and token", async () => {
  dev = await startDevelopment({ directory, keys, port: 0 });
  const token = readFileSync(dev.tokenFile, "utf8");
  expect(dev.url).toStartWith("http://127.0.0.1:");
  expect(statSync(directory).mode & 0o777).toBe(0o700);
  expect(statSync(dev.tokenFile).mode & 0o777).toBe(0o600);
  expect(statSync(join(directory, "doot.sqlite")).mode & 0o777).toBe(0o600);
  expect((await fetch(`${dev.url}/v1/account`)).status).toBe(401);
  const account = await fetch(`${dev.url}/v1/account`, { headers: { Authorization: `Bearer ${token}` } });
  expect(await account.json()).toMatchObject({ email: "dev@example.test", plan: "beta", allowanceSeconds: 18_000, usedSeconds: 0, access: "ok" });
  expect((await fetch(`${dev.url}/v1/auth/google/start?challenge=${"a".repeat(43)}`)).status).toBe(503);
  expect((await fetch(`${dev.url}/v1/billing/portal`, { method: "POST", headers: { Authorization: `Bearer ${token}` } })).status).toBe(502);
});

test("normal sign out revokes the local test token", async () => {
  dev = await startDevelopment({ directory, keys, port: 0 });
  const headers = { Authorization: `Bearer ${readFileSync(dev.tokenFile, "utf8")}` };
  expect((await fetch(`${dev.url}/v1/auth/signout`, { method: "POST", headers })).status).toBe(204);
  expect((await fetch(`${dev.url}/v1/account`, { headers })).status).toBe(401);
});

test("restart gives a fresh token and rejects the old one", async () => {
  dev = await startDevelopment({ directory, keys, port: 0 });
  const old = readFileSync(dev.tokenFile, "utf8");
  await dev.stop();
  expect(existsSync(dev.tokenFile)).toBe(false);
  dev = await startDevelopment({ directory, keys, port: 0 });
  expect(readFileSync(dev.tokenFile, "utf8")).not.toBe(old);
  expect((await fetch(`${dev.url}/v1/account`, { headers: { Authorization: `Bearer ${old}` } })).status).toBe(401);
});

test("port collision leaves the existing token untouched and does not attach to another server", async () => {
  const occupied = Bun.serve({ port: 0, hostname: "127.0.0.1", fetch: () => new Response("unrelated") });
  const tokenFile = join(directory, "token");
  writeFileSync(tokenFile, "existing-local-token", { mode: 0o600 });
  try {
    await expect(startDevelopment({ directory, keys, port: occupied.port })).rejects.toThrow("Cannot start");
    expect(readFileSync(tokenFile, "utf8")).toBe("existing-local-token");
    expect(await (await fetch(occupied.url)).text()).toBe("unrelated");
  } finally {
    await occupied.stop(true);
  }
});
