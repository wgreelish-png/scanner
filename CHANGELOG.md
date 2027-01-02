# PokeDen Collectibles build history

Selected milestones in the scanner repository, newest first. Build numbers describe source history. Check App Store Connect separately for distribution status. See [open issues](KNOWN_ISSUES.md) for validation evidence and [the roadmap](ROADMAP.md) for proposals.

| Build | Changes | Commit |
| --- | --- | --- |
| 170 | Added optional failure reports with up to 30 minutes of active use per profile. Clean history expires locally. | `codex/2027-01-01-ui-rework` |
| 169 | Reworked setup, camera guidance, list pricing, tags, checkout, picking, research and feedback. Photo Scan uses open corner guides and keeps the shutter in place between cards. | `codex/2027-01-01-ui-rework` |
| 168 | Preserved empty binder pockets when local detection extends just past the edge of the photo. Included five binder pages with offline recognition checks and simulator replays in the test suite. | `codex/2027-01-01` |
| 167 | Added a saved seller name and illustrated PokéDen price tags. New labels share the active profile’s style and template across inventory, lists and custom tags. [#84](https://github.com/wgreelish-png/scanner/issues/84) and [#85](https://github.com/wgreelish-png/scanner/issues/85) | `codex/2027-01-01` |
| 166 | Added a verified rear camera retry and more specific camera guidance. Added the Seller and condition starter, inline template choices and clearer print order, quantity and hidden selection controls. | `codex/2027-01-01` |
| 165 | Added the [Price Tag Designer](docs/PriceTagDesigner.md), per-profile and location defaults, imported logos, field placement and custom multi-buy labels. Saved batches keep their original artwork. | `codex/2026-12-30` |
| 164 | Personal lists, Card Details, offers and list exports use current market quotes. Checkout and new standalone label drafts retain the prices shown at review. | `24e1c21` |
| 163 | Added preview sharpness hints, tap to refocus, bounded camera recovery, optional camera details in feedback and a Ready for Show checklist. | `70e4370` |
| 162 | Defaulted to the rear camera, added Rear and Front controls to Scan and Research, and rejected streams identified as facing the wrong way. | `f336fa0` |
| 161 | Simplified the camera controls, opened finished lists in one tap, displayed pending copies on the inventory button and kept post-show review separate. | `56b2048` |
| 160 | Unified list and inventory starts with saved scan preferences, direct resume for paused additions and counts, and separate game selection in Research. | `d3d3173` |
| 159 | Added saved binder grids, manual pocket insertion, seller checkmarks, paused-count validation, recovery export and per-copy decisions on count differences. | `4e405c8` |
| 158 | Unified mixed-location checkout, kept agreed cash during cart edits, added market and cash summaries, and brought receipt review and Undo back to the starting screen. | `e9d5772` |
| 157 | Unified price-tag selection, search, preview and direct printing across lists and inventory. Preserved saved batches, confirmed copy prices and physical print order across interruptions. | `c425875` |
| 156 | Added interactive binder review, edition checks, page-order labels, PSA lookup after missed photos and 15 recognition module updates. | `75382ba` |
| 155 | Corrected Worker request handling, added delivery explanations and retry controls, and added a Cloudflare runtime check. | `6d9cb49` |
| 154 | Added in-place Quick Feedback, a per-profile outbox, status history and optional private GitHub issue delivery. | `9e22708` |
| 153 | Added verified White Flare Poké Ball and Master Ball product choices and search aliases. | `d2704e7` |
| 152 | Moved Finish to the lower left and separated condition and location controls. | `11c0ea7` |
| 151 | Enabled Binder page photos alongside individual sticker checks. | `2502f2c` |
| 150 | Added the final choice between adding extra cards and replacing a location after review. | `cdb64bb` |
| 149 | Consolidated post-show stock review around a fresh, resumable count and comparison CSV. | `66d5683` |
| 148 | Reused remaining copies’ saved conditions during post-show counts. | `e374471` |
| 147 | Added Unassigned and local categories, simplified scan-order labels and added graded tag pricing paths. | `ec7c95a` |
| 146 | Added manual stock checking and review of missing copies. | `731a142` |
| 144–145 | Added a numbered sticker checklist on the two development lines, later combined in `4e6f5ee`. | `4cce6d9`, `8d3043a` |
| 143 | Introduced standalone inventory setup and optional TCGTracking connection. | `e8b731b` |
| 142 | Prepared TestFlight setup, isolated seller profiles and adopted the PokeDen Collectibles display name. | `3c64c22`, `dc29a9e` |
| 141 | Added opt-in hosted New Scan Plus account checks and photo review. | `389968c` |
| 140 | Integrated reviewed Quick Scan updates and on-device binder page review. | `5db465b` |
| 139 | Added inventory import review and close-match comparisons. | `788d02c` |
| 138 | Routed Finish to the exact saved list. | `e079c21` |
| 137 | Split recognition into modular features. | `3e98640` |
| 136 | Integrated December Graded Research data. | `0b73e7f` |
| 133–135 | Added pick list planning, guided picking, found-copy export and inventory selection refinements. | `00e64ea`, `3265596`, `0948c70` |
| 129–132 | Added selectable TCGTracking locations, folder search, All Inventory and multi-card actions. | `fcafb87`, `b7e4ed2`, `119e3ee`, `ccb4ba6` |

For older work, use [the README](README.md) and `git log --oneline -- CardShowScanner`. See [project context](PROJECT_CONTEXT.md) for the current routes and [integrations](INTEGRATIONS.md) for service contracts.
