# Doot relay protocol, version 1

This is the contract between the Doot app (the Rust core) and the Doot server. The server holds the provider keys. The app holds only a Doot session token.

The relay forwards each provider's messages in both directions. So each speech service keeps its own protocol, and the core changes only the URL and the credential. Provider frames reach the client byte for byte. Client frames are parsed, checked, and sent on as the same JSON object (re-encoded, so a repeated key cannot hide a second value).

## Credential

Every request carries `Authorization: Bearer <session token>`. A token looks like `doot_…`. The server never accepts a token in a URL. Only the sign-in calls and `/healthz` take no token.

## Sign in with Google

The server does the Google part, so the app never holds a Google credential. The app proves that it started the sign-in with a secret called the verifier (the PKCE method, S256).

1. The app makes a `verifier`: 32 random bytes in base64url without padding. The `challenge` is the SHA-256 of the verifier, in base64url without padding (43 characters).
2. The app opens `GET /v1/auth/google/start?challenge=<challenge>` in a browser window. The server answers 302 to Google. A challenge of another shape gets 400 `bad_request`.
3. Google sends the browser to `GET /v1/auth/google/callback`. The server gets the user's verified email from Google. Then it answers 302 to `doot://auth?code=<one-time code>`, or to `doot://auth?error=access_denied` (the user said no) or `doot://auth?error=failed` (all other problems).
4. The app calls `POST /v1/auth/exchange` with `{"code":"…","verifier":"…"}`. The answer is `{"token":"doot_…","email":"…"}`. A code that is wrong, used, or older than 2 minutes, or a verifier that does not match, gets 400 `bad_request`. A code works one time, also when the verifier was wrong.

A sign-in must reach step 3 in 10 minutes. A server without the Google settings answers 503 to these calls.

An account belongs to one Google account. The first sign-in makes the account with the verified email. A later sign-in with another Google account and the same email gets `error=failed`, except for an account that has no Google account yet and an email that Google owns (Gmail, or a Workspace domain).

## Live endpoints (WebSocket)

| Relay URL | Stands in for |
|---|---|
| `/v1/live/gemini` | Gemini Live `BidiGenerateContent` |
| `/v1/live/sarvam?<query>` | Sarvam realtime speech-to-text, with the same query string |
| `/v1/live/openai?intent=transcription` | OpenAI Realtime transcription |
| `/v1/live/openai/translations?model=<model>` | OpenAI Realtime translation |

Rules:

- One live session for each account. A newer session replaces the older one (close code 4409).
- The relay accepts only the messages that the Doot core sends, with an allowed model. `src/relay.ts` holds the lists. This stops other uses of the provider keys.
- Client messages are JSON text frames. The relay refuses binary frames from the client.
- Audio is 16-bit mono PCM in canonical base64 (standard alphabet, correct padding, no spaces): 16 kHz for Gemini and Sarvam, 24 kHz for OpenAI. The relay refuses other rates and other encodings, because it counts audio from the size of the data.

## Text endpoints (HTTP POST, JSON)

| Relay URL | Stands in for |
|---|---|
| `/v1/text/gemini` | Gemini `generateContent` on `gemini-3.5-flash` (name learning) |
| `/v1/text/sarvam/translate` | Sarvam `/translate` |

The body goes to the provider unchanged. The provider's status and body come back unchanged, with one exception: if the provider refuses the server's key (401 or 403), the relay answers 502.

Limits:

- A body of at most 64 KB.
- The Gemini body holds text parts only. Audio, images, and file references are refused, because they would be transcription that uses no minutes. `tools` (Google Search) is refused.
- `generationConfig` takes only `temperature`, `maxOutputTokens` (required, at most 1024), `responseMimeType`, and `thinkingConfig`.
- Each account has a call limit for each endpoint (429 with `Retry-After`).

## Account endpoints

| Call | Result |
|---|---|
| `GET /v1/account` | `{ email, plan, status, periodEnd, allowanceSeconds, usedSeconds, access, plans }`. `access` is `ok`, `no_plan`, or `minutes_used_up`. `plans` is the list of plans this account can buy now: `[{ id, name, minutes, price }]`. |
| `POST /v1/auth/signout` | 204. The token stops working. |
| `GET /healthz` | `ok`, without a token. |

`status` is `active`, `canceled_until_period_end` (paid until `periodEnd`, then it ends), `past_due` (a payment failed; no access until the user repairs it), `revoked`, or `null` (no plan).

`plans` is empty for an account that already pays for a plan: that account changes its plan in the portal. `price` is a text to show, or `null` (the checkout page shows the price).

## Billing endpoints (HTTP POST)

Payments run on Polar's pages in the browser. The app only opens a URL.

| Call | Result |
|---|---|
| `POST /v1/billing/checkout` with `{"plan":"<id>"}` | `{"url":"https://…"}`: the checkout page for a plan from `plans`. 400 `bad_request` for a plan that is not for sale, or when the account already pays for a plan. |
| `POST /v1/billing/portal` | `{"url":"https://…"}`: the page where the user changes or cancels the plan and the payment method. 400 `bad_request` when the account never bought a plan. |
| `POST /v1/billing/webhook` | For Polar only. Signed by Polar; takes no session token. |

Both URLs work for a short time, so the app asks for a new one at each click. When payments are down or not set up, the answer is 502 `upstream_unavailable`.

A purchase reaches the account some seconds after the payment. The app loads `/v1/account` again when the user comes back to it.

## Refusals before the upgrade, and for HTTP calls

The answer has an HTTP status, the header `X-Doot-Error: <code>`, and the body `{"error":"<code>","message":"<sentence>"}`.

| Status | Code | Meaning |
|---|---|---|
| 401 | `unauthorized` | The token is missing, unknown, or signed out. |
| 402 | `no_plan` | The account has no active plan. |
| 402 | `minutes_used_up` | The minutes of this period are used up. |
| 403 | `model_not_allowed` | The relay does not allow this model. |
| 400 | `bad_request` | A setting or a body that the relay does not allow. |
| 429 | `rate_limited` | Text endpoints only. `Retry-After` gives the seconds to wait. |
| 502 | `upstream_unavailable` | The provider (or the payment service) did not accept the relay's call. Try again later. |

## Closes after the upgrade

The relay closes the socket with one of these codes. The close reason is the code name.

| Close code | Reason | Meaning |
|---|---|---|
| 4400 | `bad_request` | The client sent a message that the relay does not allow, or sent audio much faster than real time. |
| 4402 | `minutes_used_up` | The minutes ran out during the session. |
| 4403 | `model_not_allowed` | The first message named a model that the relay does not allow. |
| 4409 | `replaced` | Another live session started on this account. |

Every other close comes from the provider. The relay forwards its code and reason unchanged. Two exceptions become 1011: a code that a peer cannot send (such as 1005 or 1006), and a provider code that equals one of the four relay codes.

## Metering

- The relay counts the audio in each client message: bytes ÷ 2 ÷ sample rate.
- Usage is saved every 15 seconds and when the session ends, in whole milliseconds. The last save rounds up.
- The message that crosses the limit is forwarded and counted. Then the relay closes with 4402.
- The relay checks the plan when a session starts. A period that ends during a session does not end that session; the next session is refused. The same is true for a plan that changes or ends during a session.
