# Doot server

The server for Doot accounts. It holds the Gemini, Sarvam, and OpenAI keys, so the app does not need them. The app connects to this server with a session token. The server forwards the audio and the captions unchanged, counts the audio, and stops a session when the plan's minutes are used up.

[PROTOCOL.md](PROTOCOL.md) is the contract between the app and this server.

**Status (2026-11-16):** phases 1 and 4 of the credits plan. The relay, the metering, the plan rules, sign in with Google, payments with Polar, and the admin commands are built and tested against fake providers, a fake Google, and a fake Polar. **Not built yet:** deployment. **Not checked:** a run against the real Gemini, Sarvam, or OpenAI services, a sign-in with the real Google, and a purchase in the Polar sandbox.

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

## Run it in a container

`Dockerfile` in this folder builds the server on `oven/bun:1.4.4-slim`. It runs as the image's non-root user, keeps the database on the `/data` volume, and listens on `0.0.0.0:8787`.

```sh
docker build -t doot-server .
docker run -d --name doot -p 8787:8787 -v doot-data:/data --env-file .env doot-server
```

The image does not contain `.env`; pass the settings as environment variables, as above. `docker stop` sends SIGTERM, so open live sessions save their usage before the process exits. The container health check calls `/healthz`, which answers 503 when the database does not answer. The container speaks plain HTTP: put it behind a host or proxy that adds HTTPS, and set `PUBLIC_URL` to that `https` address.

Run the admin commands in the container, for example `docker exec doot bun run admin show you@example.com`.

## Backups

The whole state is one SQLite file. Copy it while the server runs with:

```sh
bun run admin backup /path/to/doot-2026-11-28.sqlite         # or: docker exec doot bun run admin backup /data/backup.sqlite
```

This uses SQLite's `VACUUM INTO`, so the copy is consistent even during writes. A backup never replaces a file: choose a new path each time. Do not copy `doot.sqlite` with `cp` while the server runs, because recent writes are in `doot.sqlite-wal`. To restore, stop the server and put the backup in place of `doot.sqlite` (remove the old `-wal` and `-shm` files).

## Local app testing

For local app testing, run `../scripts/dev.sh` from this folder (or `./scripts/dev.sh`
from the repo root). It loads the repo-root `.env`, creates a private account and
database in `.dev/`, and opens the Debug app signed in. No Google or Polar setup is
needed. Use `--server-only` for just the local server. The dev entry point always
binds `127.0.0.1:8787` and ignores `HOST`, `PORT`, `DOOT_DB`, Google, and Polar settings.
Normal `bun run start` and the admin commands keep their existing configuration.
Real speech calls still cost money. See **Local app development** in the root README.

## Accounts

A user signs in with Google and buys a plan with Polar (see the next sections). The operator can also give an account a free plan with the admin commands, on the machine that holds the database, and make a token without a sign-in:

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

## Payments with Polar

[Polar](https://polar.sh) sells the plans and is the merchant of record: it takes the payment and handles the tax. This server does three things: it asks Polar for a checkout page, it asks Polar for a portal page, and it keeps each account current from Polar's webhooks. The count of minutes stays on this server. Polar is not told about usage.

Set it up in the Polar **sandbox** first (no real money):

1. In the [sandbox dashboard](https://sandbox.polar.sh), make an organization and one product for each plan to sell (Plus, Pro) with a monthly recurring price. Copy each product ID.
2. Make an organization access token with the scopes `checkouts:write`, `customer_sessions:write`, and `subscriptions:read`. Keep **Organization Settings → Subscriptions → Allow multiple subscriptions** off (the default), so Polar refuses a second live subscription for one customer.
3. Add a webhook endpoint with the URL `<PUBLIC_URL>/v1/billing/webhook`, the format "Raw", and all `subscription.*` events. Copy its secret. Polar must reach this URL, so a local server needs a tunnel.
4. Put the token, the secret, the product IDs, and `POLAR_SANDBOX=1` in `.env`.
5. Buy a plan with a [test card](https://docs.stripe.com/testing#cards) and check the account with `bun run admin show <email>`.

For real payments, do the same steps in the production dashboard and remove `POLAR_SANDBOX`.

How a subscription at Polar becomes the account's state:

| Polar status | Account status | Access |
|---|---|---|
| `active` or `trialing` | `active` | yes |
| `active` with "cancel at period end" | `canceled_until_period_end` | yes, until the period ends |
| `past_due` | `past_due` | no |
| `canceled`, `unpaid`, `incomplete_expired`, `paused` | `revoked` | no |
| `incomplete` (the first payment is not done) | no change | |

A webhook only tells the server which customer changed. The server then reads all subscriptions of that customer from Polar and follows the best one: one with access first, then a failed payment, then an ended one; among equals, the plan with more minutes. A subscription without access does not end a free plan from the admin that still runs.

The minutes of a plan are in `src/plans.ts`. The price is in Polar.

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
| `src/billing.ts` | Payments with Polar: the checkout, the portal, the webhook, and the state rules above. |
| `src/server.ts` | The HTTP and WebSocket server: accounts, the live relay, the text relay, the limits. |
| `src/main.ts` | Reads the environment and starts the server. |
| `src/admin.ts` | The admin commands. |

## Known limits

- **Backups are manual.** `bun run admin backup` makes a copy; nothing runs it on a schedule yet.
- **One process.** The live sessions, the call limits, and the sign-ins that wait are in memory. SQLite is one file. This is enough for hundreds of users. More than one server needs a shared store.
- **No database migrations.** The tables are created if they are missing. The first change to a table after launch needs a migration step. A `doot.sqlite` from before payments has no `billing_id` column: delete it (there are no real users yet).
- **A crash loses up to 15 seconds of usage** for each open session, because usage is saved at that interval.
- **A session token does not expire.** Sign-out ends it. There is no "sign out everywhere" yet.
- **The sign-in start has no call limit for each address.** At most 10,000 sign-ins can wait in each step at one time; more are refused until the old ones end. Phase 5 adds a limit at the host.
- **A `doot.sqlite` made before the Google account column** (`users.google_sub`) must be deleted. There are no real users yet.
- **Model names are fixed in `src/relay.ts`.** When a provider renames a model, change the list and the app together.
- **Google Search for name lists is refused.** Google bills each search, and no plan covers it yet.
- **`past_due` gives no access.** There are no days of grace after a failed payment. Polar tries the payment again by itself.
- **A period that ends during a live session does not end the session.** The next session is refused. The same is true for a plan that is refunded or upgraded during a session.
- **A change of plan in the middle of a period** keeps the minutes already used in that period, unless Polar starts a new period.
- **The webhook check is not proven against a real Polar delivery.** It follows the Standard Webhooks rules and accepts both key forms that Polar's documentation describes. The sandbox purchase in step 5 proves it.
- **A webhook is handled one at a time**, and each one reads the customer's subscriptions from Polar (the first 100). This is slow for a burst of many webhooks, and correct.
- **Two checkout pages can open at the same time** for one account before the first payment arrives. Polar refuses the second live subscription (see the setup step 2). A plan that Polar has not ended counts as live also after its period end, because the renewal webhook can come late.
