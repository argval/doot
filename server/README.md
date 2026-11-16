# Doot server

The server for Doot accounts. It holds the Gemini, Sarvam, and OpenAI keys, so the app does not need them. The app connects to this server with a session token. The server forwards the audio and the captions unchanged, counts the audio, and stops a session when the plan's minutes are used up.

[PROTOCOL.md](PROTOCOL.md) is the contract between the app and this server.

**Status (2026-11-16):** phase 1 of the credits plan. The relay, the metering, the plan rules, and the admin commands are built and tested against fake providers. **Not built yet:** sign-in, payments, and deployment. **Not checked:** a run against the real Gemini, Sarvam, or OpenAI services. The app does not use this server yet.

## Run it

You need [Bun](https://bun.sh) 1.4 or later.

```sh
cd server
bun install
cp .env.example .env       # fill in the provider keys; .env is git-ignored
bun run start              # http://127.0.0.1:8787
```

A speech service without a key answers 502 `upstream_unavailable`. The server makes `doot.sqlite` in the working directory; set `DOOT_DB` for another path. Calls to the real providers cost money.

The server speaks plain HTTP. In production, put it behind a host that adds HTTPS, and set `HOST=0.0.0.0`.

## Accounts

There is no sign-in and no payment yet. The operator makes test accounts with the admin commands, on the machine that holds the database:

```sh
bun run admin plan you@example.com beta --days 30 --minutes 300   # make the account and give it a plan
bun run admin token you@example.com                               # print a session token (shown once)
bun run admin show you@example.com                                # plan, usage, access
bun run admin revoke you@example.com                              # end the plan now
```

`bun run admin` with no arguments lists the commands. The plans and their minutes are in `src/plans.ts`. The numbers are placeholders until the real cost per minute is measured.

Check an account with the token:

```sh
curl -H "Authorization: Bearer $TOKEN" http://127.0.0.1:8787/v1/account
```

## Checks

```sh
../scripts/test-server.sh    # type check, then the tests
```

The tests start a fake provider on a local port. They make no call to a real service and cost nothing.

## Files

| File | Job |
|---|---|
| `src/plans.ts` | The plans, the subscription states, and the rule that decides access. |
| `src/db.ts` | The SQLite tables: users, sessions (token hashes), subscriptions, usage. |
| `src/relay.ts` | What a client may send to each provider, and how much audio a message holds. No network code. |
| `src/server.ts` | The HTTP and WebSocket server: accounts, the live relay, the text relay, the limits. |
| `src/main.ts` | Reads the environment and starts the server. |
| `src/admin.ts` | The admin commands. |

## Known limits

- **One process.** The live sessions and the call limits are in memory. SQLite is one file. This is enough for hundreds of users. More than one server needs a shared store.
- **No database migrations.** The tables are created if they are missing. The first change to a table after launch needs a migration step.
- **A crash loses up to 15 seconds of usage** for each open session, because usage is saved at that interval.
- **Model names are fixed in `src/relay.ts`.** When a provider renames a model, change the list and the app together.
- **Google Search for name lists is refused.** Google bills each search, and no plan covers it yet.
- **`past_due` gives no access.** Payments (phase 4) will decide if a failed payment gets some days of grace.
- **A period that ends during a live session does not end the session.** The next session is refused.
