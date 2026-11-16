# Doot server

The server for Doot accounts. It holds the Gemini, Sarvam, and OpenAI keys, so the app does not need them. The app connects to this server with a session token. The server forwards the audio and the captions unchanged, counts the audio, and stops a session when the plan's minutes are used up.

[PROTOCOL.md](PROTOCOL.md) is the contract between the app and this server.

**Status (2026-11-16):** phase 1 of the credits plan. The relay, the metering, the plan rules, sign in with Google, and the admin commands are built and tested against fake providers and a fake Google. **Not built yet:** payments and deployment. **Not checked:** a run against the real Gemini, Sarvam, or OpenAI services, and a sign-in with the real Google. The app does not use this server yet.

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

A user signs in with Google (see the next section). There is no payment yet, so the operator gives each account its plan with the admin commands, on the machine that holds the database. The admin can also make a token without a sign-in:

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

## Sign in with Google

The steps of a sign-in are in [PROTOCOL.md](PROTOCOL.md). To turn it on, make an OAuth client one time:

1. Open the [Google Cloud console](https://console.cloud.google.com/apis/credentials), make a project, and set up the OAuth consent screen. The server asks only for the `openid` and `email` scopes.
2. Make an OAuth client ID of the type **Web application** (not "Desktop": the server holds the secret, the app does not).
3. Add the authorized redirect URI `<PUBLIC_URL>/v1/auth/google/callback`. For a local run this is `http://localhost:8787/v1/auth/google/callback`.
4. Put the client ID, the client secret, and `PUBLIC_URL` in `.env`.

A sign-in makes the account if it is new. A new account has no plan. The account then belongs to that Google account, also when its email changes at Google. An account that the admin made gets its Google account at the first sign-in, but only for a Gmail or Workspace address: for other addresses Google cannot prove that the mailbox still has the same owner.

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
| `src/signin.ts` | Sign in with Google: the three steps, the waiting sign-ins, and the check of Google's answer. |
| `src/server.ts` | The HTTP and WebSocket server: accounts, the live relay, the text relay, the limits. |
| `src/main.ts` | Reads the environment and starts the server. |
| `src/admin.ts` | The admin commands. |

## Known limits

- **One process.** The live sessions, the call limits, and the sign-ins that wait are in memory. SQLite is one file. This is enough for hundreds of users. More than one server needs a shared store.
- **No database migrations.** The tables are created if they are missing. The first change to a table after launch needs a migration step.
- **A crash loses up to 15 seconds of usage** for each open session, because usage is saved at that interval.
- **A session token does not expire.** Sign-out ends it. There is no "sign out everywhere" yet.
- **The sign-in start has no call limit for each address.** At most 10,000 sign-ins can wait in each step at one time; more are refused until the old ones end. Phase 5 adds a limit at the host.
- **A `doot.sqlite` made before the Google account column** (`users.google_sub`) must be deleted. There are no real users yet.
- **Model names are fixed in `src/relay.ts`.** When a provider renames a model, change the list and the app together.
- **Google Search for name lists is refused.** Google bills each search, and no plan covers it yet.
- **`past_due` gives no access.** Payments (phase 4) will decide if a failed payment gets some days of grace.
- **A period that ends during a live session does not end the session.** The next session is refused.
