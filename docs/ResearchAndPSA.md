# Research, sales activity and PSA slabs

Build 136 uses TCGTracking’s experimental Graded Research API in the **Research** tab and the shared card page. Open a card from search, a scan or a saved list, choose **Graded**, and select the printing, language and grade. **Research a PSA Slab** opens Graded after catalog confirmation and retains the complete grade including qualifiers.

The December 14 index includes Magic (1), YuGiOh (2), Pokémon (3), Dragon Ball Super Masters (27), MetaZoo (66), One Piece (68), Disney Lorcana (71), Dragon Ball Super Fusion World (80), Pokémon Japan (85) and Riftbound (89). Coverage varies by set and grade. Search and scanning still need the game’s downloaded catalog. [Public prices and OppsV2](MarketData.md) have their own coverage and refresh rules.

## Choose how Research connects

Settings → **API connection** offers **Direct TCGTracking** and **My Server**. This is separate from the existing market-price source picker. Both Research methods require the provider's BetaSupporter Research access and IP allowlist; neither silently switches to the other after a failure. New installations default to Direct TCGTracking; an existing server-only configuration keeps My Server until you choose otherwise.

**Direct TCGTracking** lets you enter your shipper ID and API key in the app and save them in device-only Keychain storage. Requests go to the fixed HTTPS Beta Research API with `X-Shipper-Id` and `X-Api-Key`; the key is not embedded in source code, URLs, defaults or diagnostics. The provider must allowlist the phone's current **public outbound IP**. [Automatic IP access](AutomaticBetaIP.md) uses the signed-in website account and updates the address previously recorded by this iPhone. Other addresses stay on the list. If another service needs the same public IP as the phone, turn off **Keep This iPhone Connected** before changing networks and manage those addresses manually.

Choose **Test Graded Research** to check the credentials and validate the set index at `/v1/research/meta`. Then choose **Save Connection**. A successful index test says nothing about a particular card’s coverage. Test that separately by selecting the card and grade.

**My Server** uses the supplied [Node.js 22 service](../server/research/README.md) to keep upstream keys on your server. Deploy it behind your HTTPS reverse proxy and enter its HTTPS **origin** and separate generated device token. The app stores that pair in device-only Keychain storage. Changing the loaded server address clears the old token; forgetting the connection removes it. The server's fixed public IP is the allowlisted upstream caller, which makes this method preferable when the phone changes networks. Its connection check reports configured adapters, not verified upstream credentials, subscription access, IP authorization or product coverage.

Use only the credential fields for the selected method: direct mode takes Beta credentials, while My Server takes a separate device token. PSA provider credentials still belong in your authorized server adapter. Do not share any keys or tokens in chat. Live direct requests and server deployment have not been verified with the user's account; the server's actual runtime/address and an authorized certification provider remain deployment details to supply.

## Research for a catalog card

The app looks up the exact TCGplayer product in the local catalog first. A missing set mapping can be resolved by a public Open API lookup that checks the product ID and game before using its group ID. Beta credentials stay separate from this public lookup. The card name, collector number and set name alone cannot establish a match.

Choose a language and a full grader/grade combination for the selected printing. **Other priced grades** offers an explicit alternative when a different language has prices only for other grades. Switching variants uses the same product response. Missing or ambiguous matches never silently substitute a different grader, grade or printing.

The headline uses `market_value` first, then `guide_value` labeled **Guide estimate**. Missing values stay unavailable. A returned zero is valid. In the supplied Base Set 2 Blastoise example (product 42464, EN:Holofoil, PSA 8), the market value was null and the guide was $227.98. The $196.14–$264.98 range, population of 2,654 and zero reported sales are independent facts from that response. Live values may change.

The screen reports returned data rather than deriving a demand score:

- Historical sales, the documented 30-day sales count/average/low/high, and last sale/date.
- Grading-company population and the provider's confidence level, when available.
- Separately labeled guide estimate and market value, with provider timestamps and the API's **in testing** status.
- Separate interactive charts of returned daily sales counts and sold-price averages, with calendar 30/90/365-day and All filters. The [evidence summary](EvidenceVisualizations.md) shows reported-day coverage and known sales counts. These are daily aggregates; gaps are not filled with invented zero sales, and the line does not bridge missing days.

Missing prices and counts differ from returned zeroes. A guide estimate is not an actual sale. Population is not the total surviving supply, historical sales are not active demand, and confidence is not an authenticity guarantee. Research does not have condition-specific RAW pricing semantics. Saved prices, quantities, transaction labels and offer snapshots are not changed by browsing it.

The active Graded screen rechecks after 15 minutes and resumes an overdue check when reopened. Switching modes or leaving the app cancels pending checks. Direct and the updated server cache the Research index for 15 minutes. They fetch only needed sets and compare the index data hash with the cached set’s `meta.etag`. The HTTP ETags for the index and set are separate conditional-request validators. Manual refresh checks the index sooner. A missing set, access denial or failed refresh never becomes a fresh price. A few non-ID index keys can be skipped safely because the requested category, group, product and variant must still match.

Direct Research and OppsV2 share a request budget on the phone. Each server has its own local budget. Other clients using the same Shipper ID consume the same provider allowance, so respect rate-limit responses on every client.

For independent API checks, import the [Postman diagnostic collection and local environment](../postman/README.md). It resolves the set ID automatically, checks the exact product/printing/grade and produces a shareable summary without request credentials. It defaults to Charmander SV Promo 044, product 512035, EN:Holofoil PSA 9.

## Research a PSA slab

1. In **Research**, choose **Research a PSA Slab**. Scan a supported PSA QR/Code 128 label or type the certification number. The camera holds the first valid candidate until **Use This Certification**; it does not automatically look up every frame. Typed entry remains available when camera permission is denied or no camera is available.
2. If a My Server connection and authorized certification adapter are saved, they can return the card's metadata independently of the selected Research access method. The app preserves the complete card grade and qualifiers; a separate autograph grade stays separate. Changing the typed certificate clears the old record and grade. Without that server adapter, use manual catalog search.
3. Confirm the card by searching the selected game's downloaded catalog. Five live artwork previews narrow as you type the name, set or collector number. Confirm the exact catalog card, printing and language before opening its Research screen.
4. Select a returned PSA grade if the certificate lookup was unavailable. There is no assumed PSA 10 result and no automatic RAW substitution.

The Research API does **not** resolve certificate numbers. The server's optional PSA route is a bridge to an **authorized normalized certification service**, not a verified implementation of a particular official PSA endpoint. Its deployment instructions define the response that such an adapter must supply. Direct Research does not resolve certificates. A retained My Server connection can still provide certification metadata while Research uses Direct TCGTracking. If no authorized adapter is configured, the app explains this and offers manual catalog/grade selection; Research for that confirmed match uses your selected access method.

Code 128/typed entry accepts a 6–12 digit candidate, retaining leading zeroes. QR support currently accepts an HTTPS `psacard.com` or `www.psacard.com` URL with the exact path `/cert/{digits}` and optional trailing slash; other QR shapes require typed entry until verified. Reading a barcode or finding a certificate record does not authenticate a physical slab. Real label formats, optical readability and authorized metadata coverage still need iPhone acceptance.

The PSA camera is a separate Home flow. It pauses on backgrounding and requires an explicit resume. It does not run concurrently with the live card scanner. No mock capture is used as a fallback.

## Validation status

The branch includes native fixtures for Research identity, exact variant/grade selection, missing/zero values, sparse history, stale replies, certificate validation, Keychain connection storage and safe HTTP transport. Direct-mode fixtures additionally exercise fixed-host authentication and set/product response handling. UI checks cover connection validation and reaching typed certificate/catalog fallback without opening the camera. The backend has synthetic mocked contract tests for authentication, bounds, caching, errors and the optional certification bridge. Fixture success does not prove live account access, a real sale or a physical PSA label scan.

The new Swift files belong to the app target, native tests to the native test target and UI tests to the UI test target. CI keeps native tests, the complete UI suite and the unsigned Personal Release compile separate; a dedicated Research UI job also runs the new screens independently. The earlier pricing-base UI run failed the swipe-delete case and timed out, while its native tests and Release compile passed; this feature does not claim to resolve or bypass that existing UI failure.

Local checks passed all 40 app, 26 native-test and 5 UI-test source memberships; 47 pinned runtime assets and dependency closure; grammar parsing of all 71 Swift files; 119 recognition JavaScript tests; 30 backend contract tests; and 27 Python helper tests. Linux checks do not compile or run Swift.

At `161149a`, [macOS CI](https://github.com/wgreelish-png/scanner/actions/runs/40793519720) passed all **311 native tests**, both data-migration fixtures, all **three isolated Research UI tests**, and the unsigned generic-iPhone Personal Release build. The complete UI suite failed its legacy swipe-deletion check at `ListDeletionUITests.swift:27`: the Cancel control remained after a tap and a five-second dismissal wait. That job also reached its 20-minute bound without aggregate test counts. The cancellation/tap cause remains unconfirmed; this is not a full UI pass or evidence of a persistence failure. A subsequent small confirmation-screen correction preserves certificate printing/language when the cached catalog has incomplete printing choices; consult CI for validation against the latest branch head. Live direct or server Research/PSA access and physical-iPhone behavior remain unverified.

For acceptance, keep the existing app data installed and check: one covered catalog product with known language/printing/grade through each configured method; a missing combination and returned zero; account/IP rejection and retry; direct credential save/forget and Wi-Fi/cellular changes; server-token change/forget; switching methods while a request is pending; a real PSA QR and Code 128 label; typed leading-zero certificate; retained server certification lookup while Research uses direct mode, unavailable certification service and manual fallback; changing a certificate during a slow request; grade qualifiers/autographs; background/resume and camera denial; return to existing lists with original prices/offers unchanged. Record the build, device/iOS, selected product/variant/grade and server/provider timestamps without exporting keys or tokens.
