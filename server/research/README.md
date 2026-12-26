# PokeDen Collectibles research server

This Node.js 22 service keeps TCGTracking Beta credentials on your server. The iPhone sends a separate device token. It retrieves the documented set-level Research and Opportunities v2 APIs and returns only the requested catalog product. It also accepts an optional **authorized normalized certificate service** for PSA metadata. It does not guess an official PSA endpoint or scrape certificate pages.

The iPhone also offers **Direct TCGTracking** Research requests using user-entered device-only Keychain credentials. This Node component runs only on a server; it is optional for that direct Research mode and remains useful for a stable allowlisted outbound IP. Direct mode does not resolve PSA certificates. A saved server connection can continue to supply the authorized certificate bridge independently of the selected Research method.

The package is dependency-free. From this directory, run `npm test` for the mocked contract tests. Those fixtures are explicitly synthetic; passing tests do not establish live Research/Opportunities coverage, an actual sale, or successful PSA access.

## Configure and run

1. Install Node.js 22 or later on the server, or use the supplied Dockerfile.
2. Copy `.env.example` to a private `.env` outside version control. Generate a new device token, for example with `openssl rand -hex 32`. Set:
   - `RESEARCH_DEVICE_TOKEN`: a unique 32–512 character printable token. This goes in the app's **My Server** Research connection settings; it is **not** a TCGTracking API key.
   - `TCG_BETA_SHIPPER_ID`: your BetaSupporter shipper ID.
   - `TCG_BETA_API_KEY`: your Beta API key, shared by the separate Research and Opportunities adapters.
   - Optional `TCG_BETA_CACHE_DIRECTORY`: writable private cache directory; defaults to `.cache/tcg-beta` under the server's working directory. Use a persistent writable volume for containers.
3. Add this server's public outbound IP to the TCGTracking Beta IP allowlist. The phone's changing IP is not the upstream caller.
4. Run `node --env-file=.env src/server.mjs`. Plain `npm start` reads values already supplied in the process environment. The default listener is `127.0.0.1:8787`; empty device-token configuration refuses startup.
5. Put your existing HTTPS reverse proxy in front of the listener. For example, a Caddy site:

   ```caddy
   research.your-domain.example {
       reverse_proxy 127.0.0.1:8787
   }
   ```

6. In the app's Research Connection settings, choose **My Server** and enter that HTTPS origin and device token. Do not enter Beta or PSA provider credentials in the server device-token field. A connection check confirms your app-to-server connection and configuration flags; the first real research request verifies upstream authorization and coverage. The separate Direct TCGTracking method accepts Beta credentials in its own fields and does not use this server for Research.

The service accepts only GET, with no request body or query parameters. Headers, client rates, connections, pending upstream requests, bodies and caches are bounded. The owner and unauthenticated attempts are rate limited by the actual socket peer, which can be shared behind a reverse proxy. The server ignores `X-Forwarded-For`. Keep Authorization headers out of proxy and monitoring logs, and restrict access to `.env`. Certificate identifiers appear in request paths, so configure access-log retention for the personal certificate service.

For Docker, build from this directory, provide the environment at runtime and bind the published port to loopback behind HTTPS. The image copies only package metadata and source, never `.env`. `HOST=0.0.0.0` is set inside the container; do not expose its plain HTTP port directly to the Internet. Docker execution has not been validated in the cloud workspace.

To retain the Beta cache across container replacement, mount a private volume. The image prepares `/app/.cache/tcg-beta` for its `node` user (UID/GID 1000). This example initializes the volume's ownership explicitly; keep the volume when replacing the container:

```sh
docker build -t card-show-research:local .
docker volume create tcg-beta-cache
docker run --rm --user 0:0 --entrypoint sh \
  --mount type=volume,src=tcg-beta-cache,dst=/cache \
  card-show-research:local -c 'chown 1000:1000 /cache && chmod 700 /cache'
docker run -d --name card-show-research --env-file /private/research.env \
  --mount type=volume,src=tcg-beta-cache,dst=/app/.cache/tcg-beta \
  -p 127.0.0.1:8787:8787 card-show-research:local
```

## Optional sponsored research for testers

Enable this only after TCGTracking authorizes serving these Beta data endpoints to your testers. Each person gets a separate token for **Graded Research** and **Market Activity**, with an independent request limit shared across that token's networks and devices. The existing owner connection continues to support its configured PSA certificate service. Testers use their own TCGTracking website accounts and New Scan Plus keys for those separate features. The research proxy exposes only catalog research and market activity data to guests.

1. Generate one 256-bit token per tester. Use a new destination file in a private directory outside the checkout. This command writes the bearer token into a file that only its owner can read or write, and prints its roster entry with only the name, SHA-256 digest and limit.

   ```sh
   node --input-type=module - tester-a /private/tester-a.token 10 <<'NODE'
   import { createHash, randomBytes } from 'node:crypto';
   import { writeFileSync } from 'node:fs';
   const [name, path, limit] = process.argv.slice(2);
   if (!/^[a-z][a-z0-9_-]{0,31}$/.test(name ?? '') || name === 'owner'
     || !path || !/^(?:[1-9]|[1-5][0-9]|60)$/.test(limit ?? '')) {
     throw new Error('Supply a unique lowercase tester name, private output path and limit of 1–60.');
   }
   const token = randomBytes(32).toString('hex');
   writeFileSync(path, `${token}\n`, { mode: 0o600, flag: 'wx' });
   const digest = createHash('sha256').update(token).digest('hex');
   console.log(`${name}:${digest}:${limit}`);
   NODE
   ```

2. In the server's private environment add `RESEARCH_SPONSORED_ACCESS=authorized`. Set `RESEARCH_SPONSORED_TOKENS` to the printed entries joined with commas and no spaces, using each entry exactly as printed. The server accepts up to 32 unique names and digests, with limits from 1 to 60 requests per minute. A digest already used as the owner's token digest is rejected. An incomplete, conflicting or malformed roster prevents startup. Keep the owner's `RESEARCH_DEVICE_TOKEN` and existing upstream configuration in place.
3. Send each person only their own token and the HTTPS server origin via a private channel. They can use **Settings → API connection → My Server**, enter those two values, test the connection and save. Keep real tokens out of builds, screenshots and support messages. Only a one-way token digest belongs in the server roster.
4. To revoke one token, remove that person's entry and restart every server instance using the roster. To replace it, generate a new token and use its new digest in the entry. To revoke the last guest, remove both `RESEARCH_SPONSORED_` settings. A restarted process rejects the removed token. Requests already accepted by an old process can finish before it shuts down.

The per-token limit includes authenticated health and rejected scope requests. A limited guest receives `429` with `Retry-After`. All callers still share the server's upstream Beta request budget, cache and provider limits, so use conservative guest limits. Each running server maintains its own counters. Route the beta through one instance for a single set of counters, or apply equivalent per-token enforcement at a shared gateway.

## App API

All `/api/v1/*` requests require an owner or sponsored bearer token. Public `GET /health` is a minimal liveness/configuration check. For the owner, authenticated `GET /api/v1/health` has the same fields:

```json
{
  "status": "ok",
  "service": "card-show-research",
  "version": 1,
  "researchConfigured": true,
  "opportunitiesConfigured": true,
  "psaConfigured": false
}
```

These flags report configuration, not verified provider access. Research and Opportunities use the same configured Beta credentials; their coverage and authorization are checked independently on their first real requests. `opportunitiesConfigured` does not assert a Research subscription or successful Beta access.

Sponsored tokens can reach `/api/v1/health`, `/api/v1/research/{category}/{group}/{product}` and `/api/v1/opportunities/{category}/{group}/{product}`. Their health response always reports `psaConfigured: false`. A sponsored token attempting the PSA certificate route or another protected scope receives `403 scope_denied` before reaching any provider. An absent, unknown or revoked token receives `401 unauthorized` subject to the existing per-peer throttle.

### Research

`GET /api/v1/research/{category}/{group}/{product}` uses positive numeric catalog IDs. The accepted Research categories from the December 14 index are 1 (Magic), 2 (Yu-Gi-Oh!), 3 (Pokémon), 27 (Dragon Ball Super Masters), 66 (MetaZoo), 68 (One Piece), 71 (Disney Lorcana), 80 (Dragon Ball Super Fusion World), 85 (Pokémon Japan) and 89 (Riftbound). The phone supplies a confirmed category, set ID and product ID. Exact variant and grade coverage depends on the returned shard.

The response is:

```text
{
  "meta": { documented upstream research metadata },
  "product": { exact requested products[product_id] }
}
```

The product retains its documented `variants["{language}:{finish}"].grades[]`. The app selects language, full printing, grader and full grade string exactly. There is no RAW/Near Mint substitution for a slab, numeric collapse of `10 Pristine`/`10 Black Label`, or condition-discount calculation. Only documented fields are forwarded. Missing values, returned zeroes, provider dates and sparse daily series are preserved. Grade-level `val_low`, `val_high` and `last_sale_price` are preserved alongside guide and market values when supplied. A missing last-sale price or date stays missing.

The upstream endpoint is fixed to `https://beta.tcgtracking.com/v1/{category}/sets/{group}/research`, authenticated with server-only `X-Shipper-Id` and `X-Api-Key`. The app's bearer token is never sent upstream. Redirects are rejected. Research checks the Beta index on demand every **15 minutes**. Opportunities retains its daily interval. The two adapters together retain up to four bodies, including indexes, and allow four concurrent different-endpoint loads. Each fetch has an 8 MiB response limit and a 15-second total timeout.

Research checks `/v1/research/meta`. Unsupported category keys are ignored. The requested category and group must exist in that index. An indexed set's data hash is compared with the stored shard's `meta.etag`. A match reuses the exact set body. A changed hash requests a new body immediately and checks its generation before caching. A set without a reported hash is revalidated every 15 minutes with its own HTTP ETag if available. A missing index entry or a shard HTTP 404 evicts the set and its validator. Requests for absent products return a separate product-level 404.

A phone request with `Cache-Control: no-cache` checks the index immediately. Only the HTTP ETag returned by that endpoint, including its quotes and weak prefix, supplies `If-None-Match`. A 304 reuses the associated validated body and original provider timestamps. When the Research index advertises a changed hash, the server uses an unconditional shard GET and rejects a 304 or conflicting generation.

Research network and 5xx failures use per-endpoint, jittered cooldowns with successive upper bounds of 1, 2, 4 and 8 seconds, reset on success. The server returns the retry delay to the phone. A provider `Retry-After` on 429 or 5xx takes precedence and applies across the two adapters. Retries require another client request. A failed refresh returns an error. The saved copy retains its previous check time for a future validation. Provider 401/403 returns the distinct `research_access_denied` error. No polling or batch downloads run.

The configured shipper has a shared **120 upstream attempts per fixed 60-second window** across both adapters. Index requests, shard requests and HTTP 304 responses all consume that budget, separately from incoming client rate limits. The server additionally honors `X-RateLimit-Limit`, `X-RateLimit-Remaining`, `X-RateLimit-Reset` (seconds until reset) and shared Retry-After deadlines. Exhaustion returns 503 `upstream_rate_limited` with Retry-After without sending another request. This budget belongs to this server process; other callers using the same shipper account must coordinate their own traffic, with returned account headers providing an additional constraint. This service issues only GET upstream; HEAD is not an app endpoint.

The HTTP server persists its bounded sanitized cache in one atomic `cache.json` snapshot with mode 0600, containing only provider bodies, HTTP validators and check timestamps. Keys, device tokens and raw provider errors are excluded. On restart, valid entries use their adapter’s check interval. The upgrade reloads older Research snapshots on demand to obtain the newly supported evidence fields and retains validated Opportunities entries. Missing/corrupt/future-dated snapshots cold-start safely. Cache I/O is best effort: ensure the configured directory is writable and persist the directory across server/container restarts to retain these savings. The embedded `createResearchHandler` accepts `cacheDirectory`; null disables disk persistence. Index and shard records share the same four-entry LRU bound in memory and on disk, so evicted sets require reloading when requested again.

Research is documented by the provider as **in testing**. `guide_value` is a blended estimate; `market_value` is a separate provider field. `pop` is a grading-company population count. `sales` is historical sales count. `daily_history.stats.month` is the documented 30-day count/average, and daily series are aggregates rather than individual transactions. These metrics can inform demand; the server does not invent a demand score, sell-through rate, buyer count or certainty of authenticity. Saved inventory prices and offer snapshots are outside this read-only API.

### Opportunities / market insights

`GET /api/v1/opportunities/{category}/{group}/{product}` accepts exact catalog IDs in categories 1 (Magic), 2 (Yu-Gi-Oh!) and 3 (Pokémon). It uses the fixed upstream URL `https://beta.tcgtracking.com/v1/{category}/sets/{group}` with the same server-only Beta headers and returns:

```text
{
  "meta": { documented OppsV2 set metadata },
  "product": { exact requested products[product_id], including skus[sku_id] }
}
```

This route can work independently of Research coverage. A Research denial, failure cooldown, cached body or ETag cannot stand in for its Opportunities equivalent. The adapters use separate prefixed shard/index identities while sharing the service's upstream budget, incoming rate, cache-size and pending-request limits. Opportunities checks `/v1/meta` daily, compares the indexed data hash, and falls back to daily shard HTTP revalidation when the hash or entry is missing. Its HTTP validators belong to its own endpoints. The request cannot supply an upstream URL or force a newer provider dataset.

Each SKU retains its exact `condition_id`, full condition, language and finish, along with documented timestamps, pricing, opportunity comparisons, marketplace listings and trends. SKU dictionaries are limited to 512 rows per product, each marketplace listing array to 20 rows, weekly quantity arrays to 52 elements, and trend windows to the documented `30d`, `90d` and `365d` keys. Oversized arrays are rejected; data is not silently truncated. Missing fields, explicit nulls, zeroes and false values remain distinct. The documented nullable `sku_id` is preserved, with the numeric dictionary key identifying that row. Non-null SKU IDs must equal their dictionary key; a returned product ID must equal its dictionary key.

`pricing.avg_30d` may be a sold average **or a market-average fallback**, so it must not be presented as a guaranteed sold average. Explicitly named `trends.windows[window].tcg_sold_avg` and `tcg_sold_avg_with_sh` are separate from `tcg_market_avg`; `tcg_qty`, `mp_qty` and `combined_qty` retain their provider windows and timestamps. Listings and quantities are provider observations, and an absent product/SKU does not establish zero sales or stock.

Only documented field names are forwarded. Optional navigation links are restricted to HTTPS TCGplayer/Manapool destinations; catalog/image links additionally require the documented provider host and matching catalog/product path. Unknown or unsafe links are omitted. The provider's `chart_buckets_90d` object has no documented child-field contract, so non-null chart objects are omitted; the documented explicit trend windows and weekly arrays are available. Arbitrary nested fields, tokens and upstream error bodies are never forwarded.

### PSA certificate bridge

`GET /api/v1/psa/cert/{certificateNumber}` accepts a 6–12 digit **string**, preserving leading zeros. Without a configured authorized adapter it returns HTTP 501 `psa_not_configured`; the app can fall back to explicit manual catalog/grade selection.

To enable an existing authorized certification service, configure:

```dotenv
PSA_CERT_SERVICE_URL_TEMPLATE=https://your-trusted-cert-service.example/certs/{certificateNumber}
PSA_CERT_SERVICE_TOKEN=
```

The optional bridge token is sent as Authorization Bearer to that service only. The URL must be HTTPS, contain exactly one placeholder in its path, and have no URL credentials, query or fragment. Do not point it back to this same `/api/v1/psa/cert` route. Redirects and changed response URLs are rejected; responses are limited to 256 KiB and requests to 12 seconds. No TCGTracking headers are sent to the certificate service.

The operator's authorized adapter must return this **normalized contract**, not an unmodified proprietary provider response:

```text
{
  "certificateNumber": "exact requested string",
  "grader": "PSA",
  "grade": "complete returned card grade string",
  "name": "card name",
  "source": "name of the authorized metadata provider",
  "year": "optional string",
  "set": "optional string",
  "number": "optional string",
  "language": "optional string",
  "printing": "optional string",
  "imageURL": "optional HTTPS image URL",
  "qualifiers": ["optional complete qualifier strings"],
  "autographGrade": "optional separate autograph grade string"
}
```

The cert must match the exact requested string; the grader must be PSA. A legacy qualifier string is preserved as a single array element, not split or numerically interpreted. Unknown extra fields, catalog IDs and prices are not forwarded. The adapter must implement your provider's documented authorization and response mapping. This package has not verified a particular official PSA API contract or license.

The phone confirms the returned metadata and then lets the user select the correct catalog card, printing/language and research grade. A barcode alone does not establish a card's product ID, grade, value or physical authenticity. PSA metadata does not automatically add inventory or replace an ungraded market quote.

## Error and deployment checks

Error responses contain only `{ "error": { "code": "...", "message": "..." } }`, with safe messages. Device authentication failure is 401 `unauthorized`. Set coverage missing is 404 `not_covered`; a missing product is 404 `product_not_covered`. Upstream credential/IP/license rejection is 502 `research_access_denied`, distinct from app authentication. Other provider/network/schema/size failures return a safe 5xx error. Own rate limits return 429 with Retry-After. A configured certificate service's missing certificate is 404 `certificate_not_found`; denied provider access is 502 `psa_access_denied`. Provider error bodies, keys and IP diagnostics are never returned to the phone.

For Opportunities, missing credentials return 503 `opportunities_not_configured`, upstream credential/IP/access rejection returns 502 `opportunities_access_denied`, and upstream 429/503 returns 503 `opportunities_temporarily_unavailable` with bounded Retry-After. Other transport/provider failures use `opportunities_unavailable`; malformed identity/schema uses `upstream_invalid_response`. Set/product coverage errors use the common 404 codes above. None of these failures is replaced with a successful Research response.

Before enabling the app on a real server, verify your HTTPS certificate, the authenticated health check, one known covered product/variant/grade, a missing product, an unavailable/missing value, and a real authorized PSA certificate if you configure the bridge. Confirm actual returned IDs, population/sales windows and timestamps. This repository supplies the package and mocked tests; it does not deploy or claim live account/API validation.
