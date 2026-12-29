# Scanner and service map

Build 164 · [App workflows](PROJECT_CONTEXT.md) · [Open findings](KNOWN_ISSUES.md)

Standalone sellers can scan downloaded games, keep lists, manage local stock, record transactions and print without a website login. New game downloads and fresh quotes require connectivity. **Settings → Feature Access** lists the optional connections.

## Recognition

- **On-device Quick Scan** is the default. [TCGTrackingScannerProvider](CardShowScanner/TCGTrackingScannerProvider.swift) uses bundled JavaScript and [local game data](CardShowScanner/ScannerDatabaseCache.swift). The [runtime manifest](CardShowScanner/Resources/ScannerRuntime/manifest.json) records feature ownership and pinned hashes. The app’s [recognition modules](CardShowScanner/Resources/ScannerRuntime/features/) handle review, collector checks and variants. Keep image review separate from saving a confirmed physical copy.
- The [camera bridge](CardShowScanner/Resources/TCGTrackingBridge.js) requests an exact WebKit `facingMode` in Live and Photo modes. It rejects tracks identified as facing the wrong way. Native camera names in the phone’s language help match WebKit devices when available. Camera names and device IDs stay out of diagnostics.
- The camera hint samples a 112 × 84 center crop locally twice a second, once per second in reduced mode. Only the hint changes cross into Swift. Recovery checks frame progress independently of diagnostic logging. Opt-in **Add camera details** attaches at most 12 sanitized camera events from the active profile session over the last ten minutes. Device labels, IDs, tap coordinates and images are excluded.
- [Quick Scan Watch](tools/quick-scan-watch/README.md) is a Chrome and Edge extension. Compare new paths and changed content seen during normal authorized use. Version strings, game picker counts and pack downloads alone cannot establish a recognition change. Preserve local adaptations, review dependencies and update pins with [the scanner guide](docs/ScannerRecognition.md). Shipping new bundled code requires an app build.
- **Hosted New Scan Plus** has its own key and [photo flow](docs/HostedNSP.md). Hybrid and Cloud modes require explicit **Upload This Photo** confirmation. The service stores matched images. One request can include up to 20 cards, each subject to review. Test Connection sends no photo. Keep this service distinct from the public TCGTracking Scan API and the bundled Quick Scan client.

### Binder pages in build 156

The [on-device scanner](CardShowScanner/Resources/ScannerRuntime/newscanplus/assets/js/app/image-scan.js#L2705) groups detections by row and sorts each row from left to right. The [camera bridge](CardShowScanner/Resources/TCGTrackingBridge.js#L847) uses pocket thumbnails or crops the four supplied corners from the frozen photo. Two pockets containing the same product remain separate copies.

The [hosted client](CardShowScanner/NSPClient.swift#L79) sends one JPEG with `game`, `source`, `max_cards` and `k`. Its [decoder](CardShowScanner/NSPRecognition.swift) keeps separate detections in response order. [Page review](CardShowScanner/BinderReview.swift) shows numbered positions over the full image for valid convex pixel quads with matching aspect ratios. The numbered controls also work when geometry is absent. The website examples support compatibility tests only. Verify geometry against a redacted authenticated v1 response before relying on precise placement.

## Inventory, pricing and research

| Integration | Contract and access |
| --- | --- |
| [Website inventory](CardShowScanner/CardShowInventoryService.swift) | Use the current profile’s TCGTracking account. Check location IDs and preview Merge or Replace before committing. Merge can reduce previously imported stock. [Inventory CSV](docs/InventoryExport.md) and a pick list’s transfer CSV serve different purposes. A pick export covers found quantities only. The website’s Add operation leaves source copies in place. Automatic transfers remain unverified. |
| [Standard market pricing](CardShowScanner/OpenAPIMarketPricing.swift) | Public Open API, no sign-in. Match product, printing, language and condition. Preserve a known zero, distinguish missing quotes and keep original price timestamps. |
| [Beta Research and market activity](docs/ResearchAndPSA.md) | Direct mode uses eligible device-only Keychain credentials and an allowed outbound IP. Follow [request cadence](CardShowScanner/BetaAPICadence.swift) and [disk cache](CardShowScanner/BetaAPIDiskCache.swift) for index and set data. Check exact product, printing, language, grader and grade. Prefer market value, then a labeled guide estimate. Leave missing values unavailable. |
| [Optional Research server](server/research/README.md) | My Server uses a device token over HTTPS. The server holds upstream keys and uses its own allowed IP. Automatic PSA metadata needs an authorized certificate adapter. Manual catalog confirmation remains available. |

## Physical tags

Individual photos can read stickers during an enabled inventory scan. [Sticker comparison](CardShowScanner/ShowTransactions.swift#L490) keeps a supported tag within **$1 inclusive** of market, treats 2 for $1 as $0.50 per copy and marks larger differences for replacement. Unavailable market values require review. Binder pages skip sticker checks.

[NIIMBOT D110 and D110-M](CardShowScanner/NiimbotPrinter.swift) use Bluetooth. New batches default to scan order and the branded layout. [Print Order](docs/LabelPrintOrder.md) shows confirmed labels. Saved batches persist across interruptions. Compare the physical strip with the queue before retrying uncertain copies. Standalone list prices stay in the active profile’s local queue journal. A simulated acknowledgment cannot verify print quality.

## Feedback and distribution

The bug icon uses the profile’s [outbox](CardShowScanner/FeedbackOutbox.swift). The optional [Cloudflare Worker](server/feedback/README.md) creates issues in a dedicated private repository. A GitHub Project organizes issues after delivery. If a report stays queued, check the hostname, the Worker token’s selected repository, Issues and Contents permissions, then retry the original report. The developer’s GitHub CLI login and the Worker token have separate access.

The [signing guide](docs/TestFlightSigning.md) and [TestFlight guide](docs/TestFlight.md) cover archiving. Keep local signing and feedback configuration outside version control. The app needs only the feedback host. Keep service secrets, private reports, user data and raw browser captures out of the app bundle and repository.
