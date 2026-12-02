# Project Grogu Backend: Interview Notes

How to explain the backend in an interview: what it does, how it's built, why
it was built that way, and what I'd change. Each section starts with the short
version and then gives the detail.

---

## 1. The 30-second pitch

> Grogu is a **playtesting marketplace**. Game studios post playtests for their
> games, and players (testers) apply, play the build, and submit structured
> feedback. Studios review that feedback and pay testers in reputation, game
> keys, or cash from a funded reward pool.
>
> The backend is a **.NET 5 Web API on PostgreSQL (Neon)**. Its main design
> choice is that **business logic lives in PostgreSQL stored functions**. The
> C# controllers are thin: they authenticate the caller, pass the request body
> to a `grogu_*` function as `jsonb`, and return the function's JSON
> unchanged. On top of that we built JWT auth with session revocation, file
> uploads (Cloudinary), Razorpay payments with webhooks, Gemini-based feedback
> summaries and tester matching with a rule-based fallback, and public game
> pages that accept anonymous posts with abuse protection.

---

## 2. The domain (what the product does)

| Actor | What they do |
| --- | --- |
| **Studio / developer** | Creates games, then playtests for them. Picks testers, delivers the build, reviews feedback, approves or rejects it, pays rewards, funds the cash pool, reads the AI summary. |
| **Tester / player** | Builds a profile (platforms, genres, languages, hours). Applies to playtests, downloads the build, ticks off tasks, submits feedback with screenshots or video, and earns reputation, keys and cash. |
| **Anonymous visitor** | Views a game's public page and can file a bug report or a review without an account. |
| **Admin** | Legacy admin endpoints (list or delete users and playtests). |

**The core loop:**
game → playtest → tester applies → studio accepts → tester downloads the build
→ completes tasks → submits feedback → studio approves → rewards are paid.

**Playtest lifecycle:**
`draft → recruiting → in-progress → review → completed / closed → archived`.
Migration 016 added *reopen*: a playtest can go back to `recruiting` while the
closing date is still in the future, or back to `in-progress` at any time.
`archived` is final.

---

## 3. Tech stack and why

| Layer | Choice | Why |
| --- | --- | --- |
| API | **ASP.NET Core 5 Web API (C#)** | The team's existing stack. Controllers, DI and the JWT middleware are built in. |
| Database | **PostgreSQL on Neon** (serverless) | Managed and branchable, with a free tier. Postgres gives us `jsonb`, PL/pgSQL, `pgcrypto` and row locks. |
| Data access | **Npgsql**, raw SQL calls to functions | No ORM, because the logic and JSON shaping live in SQL. |
| Auth | **JWT bearer (HMAC-SHA256)** plus **bcrypt** (`pgcrypto`) | Stateless tokens that work with a Vercel frontend on a different origin. |
| File storage | **Cloudinary**, falling back to local disk | Render's disk is ephemeral, so uploads must live elsewhere in production. |
| AI | **Google Gemini** (`gemini-3.1-flash-lite`) | Free tier, and it can return JSON that matches a schema. |
| Payments | **Razorpay** | Indian market (INR, UPI). Orders, Checkout and webhooks. |
| Email | **Resend** | Password-reset emails. |
| Bot protection | **Cloudflare Turnstile** (optional) | Captcha for anonymous posts. |
| Hosting | **Render** (Docker), frontend on **Vercel** (Next.js) | |
| CI | **GitHub Actions** | Build, test, then build the Docker image and smoke-test `/api/health`. |
| Docs | **Swagger** at `/swagger`, served in every environment | The frontend team reads the live contract. |

---

## 4. Architecture

```
   Next.js frontend (Vercel)
            │  HTTPS, JSON, Authorization: Bearer <JWT>
            ▼
 ┌──────────────────────────── ASP.NET Core API (Render, Docker) ───────────────────────────┐
 │  Middleware: CORS (allow-list) → JWT auth (+ revocation check) → routing                  │
 │                                                                                          │
 │  /api/v1/* controllers (thin)          Infrastructure singletons                         │
 │   ├─ take userId from the JWT only      ├─ GroguDb            (Npgsql, error mapping)     │
 │   ├─ forward the body as jsonb          ├─ JwtTokenService    (issue / validate)          │
 │   └─ return the SQL JSON as is          ├─ SessionRevocation  (password-change cutoff)    │
 │                                         ├─ IFileStore         (Cloudinary | Local)        │
 │  /api/* legacy controllers              ├─ GeminiClient       (rate-limited, never throws)│
 │   (older form-based API, still live)    ├─ RazorpayClient     (orders, HMAC signatures)   │
 │                                         ├─ EmailSender        (Resend)                    │
 │                                         └─ AbuseGuard         (IP hash, Turnstile)        │
 └───────────────────────────────┬──────────────────────────────────────────────────────────┘
                                 │  SELECT grogu_xxx(@UserId, @Input::jsonb)
                                 ▼
        PostgreSQL (Neon): tables + grogu_* PL/pgSQL functions = the business logic
        (validation, ownership checks, state machines, JSON shaping, rewards, matching)

   External: Cloudinary · Gemini · Razorpay (and its webhook back to us) · Resend · Turnstile
```

### Request lifecycle (example: a studio approves a review)

1. The frontend sends `POST /api/v1/feedback/42/review` with
   `{ decision: "approved", cashAmount: 200, gameKey: true }` and a bearer token.
2. The JWT middleware validates the signature, issuer, audience and expiry. The
   `OnTokenValidated` hook then checks that the token was issued **after** the
   user's last password change.
3. The controller reads `userId` from the token's claims. The body is never
   trusted for identity.
4. The controller calls `SELECT grogu_feedback_review(@UserId, @Id, @Input)`.
5. The SQL function checks that this studio owns the playtest, that the review
   hasn't been decided yet, and that the pool covers the cash. In one
   transaction it then awards reputation, writes ledger entries, and takes a
   game key.
6. It returns `jsonb` shaped exactly like the frontend's TypeScript type.
   `GroguDb` writes that string straight into the response.
7. If the function raises `GR004`, `GroguDb` maps it to
   `403 { message, code: "forbidden" }`.

---

## 5. The main design decision: logic in Postgres

**What:** Every `/api/v1` operation is a `grogu_*` PL/pgSQL function that takes
`(caller_id, jsonb input)` and returns `jsonb`. The C# layer has **no DTOs**.
The controllers take a `JsonElement` body and pass its raw text through.

**Why:**
- **One source of truth for the contract.** The SQL builds JSON that matches
  the frontend's `lib/types.ts`. C# DTOs would restate those types a third
  time, and the copies could drift apart.
- **Atomic business rules.** Ownership checks, status transitions, reward
  payouts and locking all run in one transaction next to the data, so there
  are no round trips and no partial writes.
- **Continuity.** The original backend already used stored functions, so this
  extended an existing pattern.

**How errors work:** functions raise custom SQLSTATEs, and
[GroguDb.cs](../Grogu_backend/Infrastructure/GroguDb.cs) maps them:

| SQLSTATE | HTTP | `code` |
| --- | --- | --- |
| `GR001` | 404 | `not-found` |
| `GR002` | 401 | `invalid-credentials` |
| `GR003` | 409 | `conflict` |
| `GR004` | 403 | `forbidden` |
| `GR005` | 400 | `validation` |
| `23505` unique violation | 409 | `conflict` |
| `23503` foreign key violation | 400 | `validation` |
| anything else | 500 | `server-error` (never leaks SQL text) |

A function that returns SQL `NULL` becomes a 404. Every error body has the
same shape, `{ message, code }`, which matches the frontend's `ServiceError`.

**Trade-offs (have these ready):**
- It's harder to unit-test in C#. We test in SQL instead (see section 10).
- PL/pgSQL is less familiar to most developers, and refactoring tools are
  weaker.
- Logic is tied to Postgres, so changing databases would be expensive.
- Scaling: the database does the compute. At our scale that's fine, and Neon
  autoscales.

**Vocabulary mapping:** the legacy DB says `Player/Studio` and
`Pending/Selected`, while the frontend says `tester/developer` and
`pending/accepted`. We **mapped them in SQL** instead of migrating the data, so
the legacy `/api/*` endpoints kept working.

---

## 6. How the project evolved

| Step | What happened | Migrations |
| --- | --- | --- |
| **Legacy** | Form-field `/api/*` endpoints. Passwords stored and compared **in plaintext**, no tokens, connection string committed. | `000` (reconstructed from the live Neon DB so a fresh clone can build the schema) |
| **v1 contract** | New `/api/v1` built to the frontend's TypeScript types. bcrypt hashing of every existing password, JWT, a bootstrap endpoint. | `001`–`003` |
| **Fixes** | Demo accounts. PATCH semantics for profile saves (an omitted array used to wipe data). Playtest `requirements` always complete (a missing key crashed the Discover page). | `004`–`006` |
| **Phase 3** | Posters, build delivery and review media. **Closed a data leak**: `build_url` had been returned to anonymous viewers. | `007` |
| **Phase 4** | Review approval and rewards: game-key inventory, money ledger, reputation events. | `008` |
| **Phase 5** | Reputation levels, earning rules, UPI id, avatars. | `009` |
| **Phase 6** | AI feedback insights (6A) and matching plus invites (6B/6C). | `010`, `011` |
| **Storage** | Cloudinary uploads. | `012` |
| **Growth** | Public game pages, bug reports, reviews, stronger password rule. | `013` |
| **Money** | Razorpay-funded reward pools. | `014` |
| **Security** | Forgot or reset password, plus session revocation. | `015` |
| **UX fix** | Reopening a playtest after a mistaken status change. | `016` |

**Migration philosophy:** numbered SQL files, applied in order, **additive and
idempotent** (`IF NOT EXISTS`, `CREATE OR REPLACE`), safe to re-run. They are
applied manually **before** deploying the code that needs them, and are never
run automatically at container start: they can be slow or destructive, and
more than one instance may boot at once.

---

## 7. Data model (grouped)

- **Identity:** `users` (role, bcrypt password, `password_changed_at`),
  `players` (tester profile, `reputation` as a cached sum, `upi_id`),
  `studios`, `admin`, `password_reset_tokens`
- **Core loop:** `games` (slug, links, cover), `playtests` (status,
  requirements jsonb, build URL, access key, spots), `playtest_tasks`,
  `applications`, `test_progress`, `feedback` (ratings, text, media,
  `review_status`)
- **Rewards:** `game_keys` (inventory), `ledger_entries` (tester money,
  append-only), `reputation_events`, `reputation_rules`, `reputation_levels`
- **Payments:** `payment_orders` (one per Razorpay order),
  `reward_pool_entries` (per-playtest ledger: + funding, − payouts)
- **AI and matching:** `playtest_insights` (cached summary),
  `matching_weights`, `match_ai_cache`, `playtest_invites`
- **Public:** `game_bug_reports`, `game_reviews`
- **Other:** `notifications`; legacy `ai_analysis` and `match_score`

**Patterns worth naming in an interview:**
- **Ledgers, not balance columns.** Money and reputation are append-only event
  tables, and a balance is `SUM()`. `players.reputation` is only a cache kept
  in step by `grogu_reputation_award()`. This gives an audit trail, and a
  balance can always be rebuilt from its events.
- **Config as data.** Reputation amounts, level thresholds and matching
  weights are rows, so they can be tuned with an `UPDATE` instead of a
  deploy.
- **Derived on read.** A tester's level is computed from thresholds and never
  stored, so changing a threshold re-levels everyone at once.

---

## 8. Feature deep dives

### 8.1 Auth and sessions
- **Passwords:** bcrypt through `pgcrypto`: `crypt(pw, gen_salt('bf', 10))`.
  Migration 001 **hashed every legacy plaintext password in place**, and 002
  taught the legacy login function to verify the hashes.
- **JWT:** HMAC-SHA256, 12-hour expiry. It checks issuer, audience and
  lifetime, with 1 minute of clock skew. Claims are `sub`, `jti`,
  `NameIdentifier` and `Role`.
- **Fail fast on config:** outside Development, a missing `Jwt__Key` or one
  shorter than 32 bytes **crashes at startup**. In Development, a random key is
  generated on each run, so no default key ever ships.
- **Identity comes only from the token** (`ApiControllerBase.CurrentUserId`).
  A client can't act as someone else by putting their id in the body.
- **Forgot password ([AuthV1Controller.cs](../Grogu_backend/Controllers/V1/AuthV1Controller.cs)):**
  - The token is 32 random bytes in URL-safe base64. **Only its SHA-256 is
    stored**, so a database leak doesn't expose working links.
  - It is single-use, valid for 30 minutes, and replaces any earlier unused
    token. Requests are rate-limited per account and per IP hash.
  - **No account enumeration:** the response is always the same message, and
    the email is sent fire-and-forget so response time doesn't reveal whether
    the account exists.
  - The link's base URL comes from config (`App__FrontendUrl`), never from the
    request's `Host` header, so a forged header can't redirect the link.
- **Session revocation:** JWTs are stateless, so they can't be deleted. Instead
  `SessionRevocation` rejects any token whose `nbf` is earlier than
  `password_changed_at`, which signs out every other device after a reset.
  The change time is **cached per user for 60 seconds** to avoid a database
  round trip on every request. It **fails open** on a database blip, but
  rejects tokens for deleted users.

### 8.2 Authorization and data exposure
- Ownership is enforced **inside the SQL functions**: only the studio that owns
  a playtest can edit it, review its feedback, or see its insights.
- **Leak fix (007):** the build URL, access key and install notes used to go to
  every viewer of `/bootstrap`, anonymous visitors included. Now the base
  playtest JSON blanks them, and `grogu_playtest_view` fills them in only for
  the owning studio and accepted testers.
- `/bootstrap` returns everything the client caches, scoped to the token.
  Anonymous visitors get a public slice. `gameKeys` and `wallet`/UPI go only to
  their owner.
- CORS is an explicit allow-list from config (`Cors__AllowedOrigins__N`) plus
  localhost.

### 8.3 Uploads ([UploadsV1Controller.cs](../Grogu_backend/Controllers/V1/UploadsV1Controller.cs))
- **The file type comes from magic bytes**, never from the client's
  Content-Type or file name. Allowed types are PNG, JPEG, WebP, MP4 and WebM.
  **SVG is refused** because it can carry script.
- Each kind has its own policy:

  | Kind | Who | Limit |
  | --- | --- | --- |
  | poster | developers | 5 MB image |
  | review-media | testers | 10 MB image or 50 MB video |
  | avatar | any signed-in user | 2 MB image |
  | bug-media | any signed-in user | 10 MB image |

- Stored names are GUIDs. The extension comes from the allow-list, and the
  original name is kept only for display.
- **Strategy pattern:** `IFileStore` has two implementations,
  `CloudinaryFileStore` (production) and `LocalFileStore` (development). DI
  picks one at startup based on config, and the controllers never know which.
- The database only accepts media URLs that are our own uploads or our
  Cloudinary folder. This blocks tracking pixels and hotlinks (`012`).
- Local files are served with `nosniff` and immutable cache headers.

### 8.4 Review approval and rewards (Phase 4)
- A review goes `submitted → approved | rejected`. Only the owning studio
  decides, and **only once**.
- Approval pays everything in **one transaction**: +15 reputation (plus an
  optional bonus up to 50), a cash entry in the ledger, and one game key. If no
  key is left, **nothing is written**.
- **Concurrency on keys:** a key is taken with
  `SELECT ... FOR UPDATE SKIP LOCKED`, plus a **unique index on
  `game_keys.feedback_id`**. Two approvals running at once each get a
  different key without blocking each other, and a review can never hold two
  keys.
- **Concurrency on cash (014):** the playtest row is locked (`FOR UPDATE`)
  while the pool balance is checked, so two approvals can't spend the same
  rupees twice.

### 8.5 Reputation and levels (Phase 5)
- Every change is a `reputation_events` row with a reason. Earning rules
  include profile completion, being accepted, finishing a test, writing a
  detailed review, an approved review, and a confirmed bug.
  `grogu_reputation_award()` makes each award **once only**.
- Level-ups and bonuses create notifications. Existing testers received the
  bonuses they already qualified for, without notifications, during the
  migration.

### 8.6 Payments with Razorpay ([PaymentsV1Controller.cs](../Grogu_backend/Controllers/V1/PaymentsV1Controller.cs))
Studios fund a playtest's cash reward pool:
1. `POST /payments/orders {playtestId, amount}`. SQL checks ownership and the
   amount and writes a `payment_orders` row. The API then creates the Razorpay
   order using the **secret, which stays server-side**, and attaches the
   Razorpay order id.
2. The browser opens Razorpay Checkout.
3. `POST /payments/verify` checks the **HMAC signature** with the key secret,
   then `grogu_payment_capture` credits the pool.
4. `POST /payments/webhook` is the server-to-server backup in case the browser
   never returns. It checks the **webhook HMAC** over the raw body.

Key properties:
- **The credited amount comes from the database row**, never from the browser.
- **Idempotent:** an order is marked paid exactly once (the row is locked with
  `FOR UPDATE`), whichever of verify or webhook arrives first. The second one
  does nothing.
- **Webhook status codes:** 200 for anything handled or deliberately ignored,
  so Razorpay doesn't retry. 400 for a bad signature. 5xx **only** when the
  database failed, so Razorpay retries later.
- Rupees are stored in the database; paise (×100) are sent to Razorpay.
- Without keys configured, the payment endpoints return **503** and the rest of
  the API works normally. This **graceful degradation** pattern repeats across
  every integration.

### 8.7 AI: feedback insights and matching (Phase 6)
**Shared principle: AI is optional and only adds to the result. It never
decides anything.**

*Insights (a summary of a playtest's feedback for the studio):*
- `GET` **never calls Gemini**. It returns the cached AI summary, or a
  **rule-based summary computed in SQL** (most repeated highlights, pain points
  and bugs).
- `POST` regenerates the summary only if new feedback has arrived since the
  last one. Staleness is exact because the cache records which feedback it
  covered.
- Any failure (no key, rate limit, timeout, safety block, bad JSON) falls back
  to the cached or rule-based summary and adds a `notice`. The page never
  breaks.
- Sentiment counts always come from the database, never from the model.

*Matching (testers for a playtest; playtests for a tester):*
- **Step 1, eligibility (hard filters in SQL):** the playtest is recruiting,
  open and not full; the tester hasn't applied; and the tester has a required
  platform and language and meets the minimum experience and reputation.
- **Step 2, score from 0 to 100:** a weighted average of factors, with the
  weights stored in `matching_weights`:
  - Studio side: genre 30, reputation 20, reliability 20, quality 10,
    availability 10, experience 10.
  - Tester side: genre 35, invited 20, level fit 15, availability 15,
    capacity 10, reward 5.
  - Reliability and quality use a **Bayesian-style prior**, so a new tester
    starts at 0.5 instead of 0 or 1.
- **Step 3, optional AI re-rank:** Gemini receives the top of the list with
  ids replaced by `c1, c2…`. It may **only re-order that list** and add a
  reason for each entry. Unknown keys are dropped, and missing entries keep
  their rule order. The result is cached in `match_ai_cache` against a
  **fingerprint of the shortlist** and reused while the list is unchanged.
- Studios can invite a suggested tester (one notification each, at most 50 per
  playtest). Invited playtests rank higher in that tester's recommendations.

*Gemini client hardening ([GeminiClient.cs](../Grogu_backend/Infrastructure/GeminiClient.cs)):*
- **Never throws.** It returns a `GeminiResult` with a typed `GeminiFailure`
  enum, which `AiNotices` turns into a friendly message.
- Free-tier guards: at most 10 calls per minute (a sliding window), a 60-second
  cooldown per playtest, at most 2 concurrent calls (`SemaphoreSlim`), and a
  30-second timeout. These are **per process**.
- Structured output (`responseMimeType: application/json` plus
  `responseSchema`). The answer is then rebuilt in C# and validated **again**
  in SQL (`grogu_insight_clean`) before it is stored.
- **Privacy:** only anonymised review text is sent, never names, emails or
  ids, and only the newest 60 reviews. The API key goes in a header, not the
  URL. Prompts and answers are never logged.
- **Prompt injection:** the system instruction says the reviews are untrusted
  public text, to be treated as data and never followed as instructions. The
  schema and validation limit the damage if the model is fooled anyway.

### 8.8 Public game pages and abuse protection (013)
- `/games/{slug}` shows the game's details, public links, ratings, reviews and
  open playtests. The slug is generated once and **never changes**, so a
  "report a bug" badge embedded in a game keeps working.
- Anyone can post a bug report or review, signed in or not.
  - Signed-in users get one editable review per game. The review is marked
    **verified** if they gave feedback in one of the game's playtests.
  - When a studio confirms a signed-in tester's bug, the tester earns
    reputation once per report.
- Abuse protection, in layers ([AbuseGuard.cs](../Grogu_backend/Infrastructure/AbuseGuard.cs)):
  1. A **honeypot** field, `website`. Bots fill every field, so a non-empty
     value is rejected.
  2. **Rate limits in SQL** keyed on an **HMAC-SHA256 of the client IP** with a
     secret salt. The raw IP is never stored or logged, and the salt stops
     someone from hashing all IPv4 addresses to reverse it.
  3. Optional **Cloudflare Turnstile** for anonymous users. If Cloudflare is
     unreachable it **fails closed**, and the visitor can sign in instead.
  - The client IP is read from `CF-Connecting-IP`, then the first
    `X-Forwarded-For` entry, then the socket. Being honest about it: this is
    a **spam brake, not an identity check**, because headers can be forged.

---

## 9. Security summary (list form for "how did you secure it?")

1. bcrypt passwords, with the legacy plaintext passwords migrated in place.
2. JWT with a strong key that is checked at startup, short expiry, and
   issuer/audience checks.
3. Session revocation on password change.
4. Identity only from the token; ownership checked in SQL.
5. Reset tokens stored only as hashes; no account enumeration; reset links
   built from config, not request headers.
6. Uploads checked by magic bytes, SVG blocked, GUID names, size limits per
   role.
7. Private fields (build URL, keys, UPI id) returned only to the people
   entitled to them. This fixed a real leak.
8. Payment amounts taken from the server, HMAC signatures verified, webhook
   idempotent.
9. Anonymous endpoints: honeypot, salted IP-hash rate limit, optional captcha.
10. AI: anonymised input, a prompt-injection instruction, a forced schema, and
    validation done twice.
11. Errors never leak SQL. One consistent error shape.
12. No secrets in the repo: everything comes from environment variables. A
    connection string *was* once committed, so it was removed and the
    rotation was documented.
13. CORS allow-list; `nosniff` on served files.

---

## 10. Testing, CI and deployment

**SQL tests (`db/tests/*.sql`, 10 files):** each file runs inside
`BEGIN … ROLLBACK`, so it **leaves no data**. It calls the real `grogu_*`
functions and checks results with a `pg_temp.assert()` helper that raises on
failure. They cover signup and login, the full core loop, access and assets,
reviews, rewards and reputation, insights, matching, public pages, payments,
password reset, and reopen. We test in SQL because that's where the logic is.

**Seeds (`db/seeds/`):** 25 testers, 3 studios, 11 games and 14 playtests in
every lifecycle state, plus rewards. They are **created through the real
functions**, so the data is valid by construction. `db/apply.sh` **refuses to
seed a remote database** unless `ALLOW_REMOTE_SEED=1` is set.

**`db/apply.sh migrations | seed | tests`** runs against local docker-compose
Postgres or any database given in `DATABASE_URL`.

**CI ([ci.yml](../.github/workflows/ci.yml)):**
- Job 1: restore, build and test inside the `dotnet/sdk:5.0` container. .NET 5
  is end-of-life and clashes with newer runner images, so we pinned the
  container.
- Job 2: build the Docker image, run it, and `curl --retry` the
  `/api/health` endpoint (a smoke test that needs no database). It prints
  container logs on failure.
- `concurrency` with `cancel-in-progress` cancels older runs on the same
  branch.

**Docker:** a multi-stage build (SDK image to build, smaller `aspnet` runtime
image to run), with restore cached as its own layer.

**Deploy (from [operations.md](operations.md)):** PR → CI passes → apply
migrations to Neon → merge → Render auto-deploys only after CI passes → check
`/api/health` and a signed-in user journey. Rollback means redeploying the
previous Render image. **Never roll back an additive migration blindly;**
prefer a forward fix.

---

## 11. Patterns to name in an interview

| Pattern | Where |
| --- | --- |
| Thin controller / logic in the database | All `/api/v1` controllers + `grogu_*` functions |
| Single source of truth for the API contract | SQL builds JSON that matches the frontend types; no DTOs |
| Strategy pattern + DI | `IFileStore` → Cloudinary or Local |
| Graceful degradation / feature flags by config | Gemini, Razorpay, Resend, Turnstile, Cloudinary all optional |
| Fallback (AI adds to the result, rules are authoritative) | Insights and matching |
| Cache with exact invalidation | `playtest_insights` (covered feedback), `match_ai_cache` (fingerprint) |
| Event-sourced ledgers | `ledger_entries`, `reputation_events`, `reward_pool_entries` |
| Idempotency | Migrations, seeds, payment capture, reputation awards, invites |
| Pessimistic locking | `FOR UPDATE` on pool and order; `SKIP LOCKED` for key allocation |
| Rate limiting | Gemini (in memory), anonymous posts and reset requests (in SQL) |
| Fail fast vs fail open vs fail closed | JWT key (fast), revocation on DB blip (open), Turnstile outage (closed) |
| Config as data | `reputation_rules`, `reputation_levels`, `matching_weights` |

---

## 12. Trade-offs and what I'd improve (be honest, interviewers like this)

- **.NET 5 is end-of-life.** I'd upgrade to .NET 8 LTS. CI currently pins the
  5.0 container for this reason.
- **The legacy `/api/*` controllers have no `[Authorize]`** and build their own
  connections. They should be locked down or removed now that the frontend
  uses `/api/v1`.
- **In-memory rate limits and caches are per instance.** The Gemini limits and
  the revocation cache multiply when scaled out. With more instances I'd move
  them to Redis.
- **Revocation lags by up to 60 seconds** on other instances, because of the
  cache.
- **No migration tracking table.** We rely on idempotent files plus manual
  application. A tool such as Flyway, DbUp or sqitch, or a `schema_migrations`
  table, with one approved CI job, would be safer.
- **The health check doesn't touch the database.** I'd add a protected
  readiness probe.
- **Logic in SQL makes C# unit tests thin.** The SQL tests cover it, but they
  aren't in CI yet. I'd add a Postgres service container to CI and run
  `db/apply.sh tests`.
- **Fire-and-forget email** has no retry or queue. A background job queue
  would make it reliable.
- **No refresh tokens.** The 12-hour JWT means users sign in again. A
  refresh-token rotation or server-side session table would also make logout
  real.
- **Cash payouts to testers are only a ledger.** UPI ids are collected, but
  money isn't sent automatically yet (Razorpay Payouts would be the next
  step).

---

## 13. Likely interview questions with short answers

**Why put the logic in stored functions instead of C# services?**
It keeps the contract in one place and makes every rule atomic, next to the
data. The original backend already did this. The cost is that it's harder to
test and less portable, so we compensate with SQL tests that roll back.

**How do you stop two studios' approvals giving out the same game key?**
`FOR UPDATE SKIP LOCKED` picks an unlocked unused key, and a unique index on
`feedback_id` guarantees at most one key per review. For cash, we lock the
playtest row while checking the pool balance.

**How do you make the payment flow secure and idempotent?**
The amount is fixed server-side when the order is created. The client callback
and the webhook are both HMAC-verified. Capture locks the order row and marks
it paid once, so whichever arrives second does nothing. The webhook returns 5xx
only on database failure, so Razorpay retries only when retrying helps.

**JWTs are stateless. How do you log someone out after a password reset?**
We store `password_changed_at` and reject tokens issued before it, checked in
`OnTokenValidated` with a 60-second per-user cache.

**What if Gemini is down or returns garbage?**
`GET` never calls it. `POST` falls back to the last cached or the SQL
rule-based result, with a notice. The output is schema-forced, rebuilt in C#,
and validated again in SQL. The AI can only re-order or summarise; it never
decides eligibility.

**How do you protect user privacy with an external LLM?**
Only anonymised review text and ratings are sent. Ids are replaced with
`c1, c2…`, and no names, emails or bios leave the server. The key goes in a
header, and prompts and answers are not logged.

**How do you validate file uploads?**
By magic bytes against an allow-list, never by the client's Content-Type or
file name. SVG is blocked, names are GUIDs, and each upload kind has its own
size limit and allowed roles.

**How do you handle anonymous spam?**
A honeypot field, a per-IP rate limit in SQL using a salted HMAC of the IP
(so the IP is never stored), and optional Turnstile.

**How do you deploy schema changes safely?**
Migrations are additive and idempotent, applied manually before the code that
needs them, and never run at container start. To undo one, we write a forward
fix instead of rolling back.

**Hardest bug or lesson?**
Pick one:
- the PATCH bug, where an omitted array became `''` and wiped a tester's
  platforms (`005`);
- partial `requirements` jsonb crashing the Discover page (`006`, fixed with a
  shallow `||` merge over defaults);
- `build_url` leaking to anonymous users (`007`).

---

## 14. Numbers cheat sheet

- 17 migrations (`000`–`016`), 10 SQL test files, 3 seed files, about 27 tables
- 15 `/api/v1` controllers + 11 legacy controllers
- JWT: HS256, 12-hour expiry, key of at least 32 bytes
- Reset token: 32 bytes, SHA-256 stored, 30 minutes, single use
- Uploads: poster 5 MB · review image 10 MB / video 50 MB · avatar 2 MB
- Gemini: 10 calls/min · 60 s cooldown · 2 concurrent · 30 s timeout · newest 60 reviews
- Matching: ≤10 suggestions, ≤6 recommendations, ≤50 invites per playtest
- Approval: +15 reputation, bonus ≤50
- Money: whole INR in the database, paise to Razorpay
