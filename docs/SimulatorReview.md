# Automated iPhone review

Run a guided tour of PokeDen on your Mac or on GitHub. Each review opens the native app with test sellers and synthetic cards. You can leave your phone disconnected.

## Run on your Mac

Open Xcode 16 or newer once and finish setup. In **Xcode → Settings → Components** (or **Platforms**), install an iOS simulator runtime for iOS 17 or newer. The launcher needs Python 3.9 or newer. It uses the macOS image tools if Pillow is unavailable. It does not install packages, use an Apple developer account, or upload screenshots.

### Start a background review

From the scanner checkout, run the full review on the three tester models using your installed iOS 27.0 runtime.

```bash
cd ~/Documents/scanner
./review.command full --testers --ios 27.0
```

The launcher prints the log path and opens a local dashboard. Once it returns, you can close Terminal and the browser. Keep the Mac awake and signed in. Logging out, restarting or shutting down can interrupt the review.

For a Finder application, run `./review.command --install-app` once. It tries your home folder’s **Applications** folder first. If macOS denies write access, it tries the scanner folder and prints the resulting path. To install directly beside `review.command`, including after an earlier permission error, use the following command.

```bash
./review.command --install-app --app-dir .
```

Open **PokeDen Review.app** at the printed location. Choose **Full review · Automatic** or **Full review · One at a time** to test all three phones on iOS 27.0. You can also run a quick review, open the dashboard, stop a review or force quit its jobs. An existing launcher can open the updated dashboard without reinstalling. New Finder menu options appear when you install a new copy. The app uses this checkout, including local edits. If you move the checkout, move the old app aside and install the launcher again. The installer preserves existing apps and does not need administrator access. If the Mac blocks app creation, the background command above works independently of the Finder launcher.

### Run one phone at a time

For an automatic review, switch **Parallel testing** off on the dashboard. The queue stays intact. The first phone keeps running and any extra phones pause after their current build or test. Once the active phone finishes, the next one continues from its checkpoint or starts for the first time. Turn the switch back on to let the Mac add phones as capacity allows.

The switch applies only to the current review. It is available for multi-phone reviews started with the updated runner. Closing the page, reloading it or reopening the dashboard leaves the setting unchanged.

To keep parallel testing off from start to finish, choose **Full review · One at a time** in Finder or run the following command. This sets a fixed limit of one, so the dashboard omits the switch. All three phones still get light and dark mode, accessibility audits and the same 900 planned captures.

```bash
./review.command full --testers --ios 27.0 --max-parallel 1
```

### Automatic scheduling

Automatic reviews start one phone immediately. While work can overlap, the runner checks CPU, estimated available memory and macOS memory pressure about every ten seconds. It adds one phone after two healthy readings. Each phone runs light and dark mode in order.

| Mac resources | Maximum simultaneous phones |
| --- | --- |
| At least 12 logical cores and 24 GiB of memory | 3 |
| At least 8 logical cores and 16 GiB of memory | 2 |
| Smaller Mac or unavailable readings | 1 |

An additional phone needs at least 35% idle CPU, 6 GiB of estimated available memory and normal memory pressure. Use `--max-parallel 2` to lower the ceiling or `--max-parallel 1` to stay serial. The ceiling never forces the Mac to start extra work.

If idle CPU falls to 5% or less, available memory falls to 1.5 GiB or less, or memory pressure rises, two consecutive readings trigger a return to one phone. The dashboard shows **Pausing** while an extra phone finishes its current build or test and saves the results. **Paused** means the next test is on hold. The runner shuts down that temporary simulator to free memory when possible. After three healthy readings it resumes one phone at its next test. If the only running phone finishes first, another continues even on a busy Mac.

Extra phones use separate build folders and run one XCTest method per invocation. The extra launches take time but preserve completed checkpoints. Only Xcode execution counts against their per-appearance test budget.

### Follow the tests

The page normally opens at [localhost:8765](http://localhost:8765/). If the port is busy the launcher chooses another free loopback port. Use `./review.command --dashboard` to reopen the latest page, including after its server has closed. It never starts a second test. The server stops after the review ends and an hour passes without requests. The dashboard listens only on this Mac. Other users and processes on this Mac can read logs and request cancellation while it runs.

- The dashboard refreshes every two seconds. The scheduling panel shows active, paused and waiting phones, the latest resource estimates and the reason for waiting. Select any device and appearance for test results, failed assertions, exported screenshots and missing screens. Choose **Follow active run** to resume following the runner.
- **Saved** means XCTest recorded an attachment. **Verified captures** counts exported screenshots with metadata. The Issues tab separates saved attachments missing from the gallery from screens with no save record. After each appearance exports, open its images while the remaining tests run. The full gallery and download appear after packaging.
- **Pause tail** freezes the visible log. **Full log** and **Xcode log** open the underlying files. A quiet Xcode phase shows the time since the log last grew.
- For a synchronous run with live Terminal output and a final test exit code, add `--foreground`. Use Control-C to stop that mode. Background commands return a launch status. The final result is in the dashboard and `logs/run.json`. Planning and runtime checks always stay in the foreground.
- On supported Xcode versions, local reviews skip verbose simulator diagnostics to avoid a long wait on failed tests. Assertion messages, screenshots and audits remain enabled. For deeper investigation use `SCANNER_REVIEW_DIAGNOSTICS=1 ./review.command tags`.
- Local reviews allow 660 seconds of silence so Xcode can finish its 600-second diagnostics wait and close the result bundle. An explicit `SCANNER_UI_IDLE_TIMEOUT_SECONDS` overrides this default. The overall time limit still applies.

### Stop one phone or the whole review

Open **PokeDen Review → Open dashboard**. The controls appear for background jobs launched with this version. A review already running on an older version still supports **Stop current review** from its launcher. Saved results are read-only.

- Choose **Stop** beside a phone to cancel its remaining tests in both appearances. Other phones continue. A queued phone is removed before it starts. A paused phone is cancelled without resuming.
- Choose **Stop review** at the top to cancel every job, including the queue. An active command gets up to five seconds to exit before the runner force quits it.
- Use **Kill** beside a running or paused phone, or **Kill review** for all phones, to skip that wait. You can escalate a pending Stop. Unfinished results may be lost. The runner still tries to remove the temporary simulators, which can take longer.
- Check the phone or review named in the confirmation. Select **Cancel** to leave it running. Both actions end the selected work permanently. They preserve the logs and completed exports. When other phones finish, their results are included in the partial gallery. A cancelled review cannot become the next comparison baseline.

The matching whole-review commands are `./review.command --stop` and `./review.command --kill`. Wait for cleanup to finish before starting another review in this checkout.

### Choose a review

Double-click **review.command** for Quick Review or choose a focused command below.

The first build takes longer. Repeat runs use the same Xcode build cache and compile changed files before the tests start. Your uncommitted changes are included. Each run creates and removes its own temporary iPhone. It leaves your phone and existing simulators alone.

The launcher checks local app edits for [missing simulator test updates](TestWorkflow.md#keep-simulator-tests-with-app-changes). Warnings appear in Terminal or the background review log and leave the requested review running. Use `./review.command --plan` to see the warning and screen list without starting Xcode.

| Command | What runs |
| --- | --- |
| `./review.command` | Quick Review, all 150 screens on one standard iPhone in dark mode, without accessibility audits |
| `./review.command tags` | 27 price-tag checkpoints, including selection, layout, preview, simulated printing and retry protection |
| `./review.command photo` | Eight single-card checkpoints, including a miss, PSA lookup, retake and simulated NSP |
| `./review.command scan-review` | Saved binder checklist, alternate matches, pattern variants, recent edits and large text |
| `./review.command scanner --device compact` | Camera and binder workflows on a smaller iPhone |
| `./review.command lists --appearance both --audit` | Lists in light and dark mode with accessibility audits |
| `./review.command full` | All 900 captures with audits and automatic scheduling |
| `./review.command binder --plan` | Show the expected screenshots without building or opening the simulator |

The focused choices are `setup`, `scanner`, `binder`, `photo`, `scan-review`, `lists`, `tags`, `inventory`, `budget`, `transactions`, `research`, `picking`, `count`, `settings` and `feedback`. Choose `--device compact`, `standard`, `large` or `all`. Choose `--appearance light`, `dark` or `both`. Focused reviews default to one standard phone in dark mode. Add `--audit` for accessibility checks. Use `--no-open` to skip the browser.

### Single-card photo checks

In the gallery, choose **Scanner**. Checkpoints **11**, **12** and **13** use the Pikachu ex crop from pocket five of the mixed binder page. Look for the photograph inside the camera, the captured image with its proposed match, then the camera with one card added. The test checks the match identity and card count. A separate walkthrough opens PSA lookup on a miss, dismisses it, retakes the photo and confirms the recovered result. A third checks the same JPEG against a simulated New Scan Plus (NSP) client. It never uploads the image.

Quick, full and focused photo reviews also run the offline image check when its dependencies are installed. The local gallery records whether the check passed, failed or was skipped. The simulator always replays a saved result so its screenshots stay comparable across phones. A failed image check preserves the UI report and prevents that run from becoming a baseline.

### Binder photo checks

The [five binder photos](../Tests/Fixtures/BinderPhotos) and their expected results come with the checkout. They are resources for the native and UI test targets only. The app distributed to customers contains none of these test photos.

Run a binder walkthrough on all three phone sizes in both appearances with `./review.command binder --device all --appearance both`. Each phone shows the same selected page for comparison.

| Page | What to check |
| --- | --- |
| `gaps` (default) | The six cards occupy slots 1, 2, 3, 4, 6 and 9 on the angled page. |
| `duplicates` | Nine cards include several pairs and three copies of one card. Each copy has a separate position. |
| `sleeves` | The six cards are in two columns with visible sleeve borders. |
| `vintage` | Nine cards include cropped edges along the right side. |
| `mixed` | Nine cards include foil and non-English artwork. |

Choose another screenshot example with `./review.command binder --binder-page duplicates`. The two existing captures show the first pocket and the second after adding the first. The walkthrough checks the remaining positions while skipping to the end and verifies one saved card on returning to the camera.

With Node 22.7 or newer and Python Pillow installed, every local review containing the photo or binder workflows checks all five full-page images and 39 individual crops once before starting the simulators. Run only that check with `python3 scripts/check_binder_photos.py`. A mismatch fails the review but still allows the screenshots to run. Without those dependencies the log reports that the image check was skipped and the simulator replays the saved response.

The offline image check uses the app’s bundled OpenCV and still-image scanner. It receives unmarked pages and a frozen 34-entry reference set. It compares each result against the expected pocket, card name and order, including repeated artwork, empty pockets and a blank control. It also runs the single-card mode on each recorded crop with one result allowed, compares the returned name with the page manifest and checks a blank frame for false matches. The references came from the first copy of each name in these same photos. This measures repeatability on known artwork. It cannot establish full-catalog accuracy, edition or language identification, or live camera quality.

GitHub’s tooling job scans all five PNGs. The native `ScannerDiagnosticsTests` decode all five recorded responses and verify the card crops, names and pocket positions. Missing fixtures fail these checks. The simulator walkthrough replays the selected response with test product IDs to exercise review and navigation. The two-card synthetic UI test still runs separately.

### Match the three tester phones

Use `--testers` to review all three pairs and get one gallery. Start by checking the runtimes on your Mac. The check does not build the app or create simulators.

```bash
./review.command --testers --check
./review.command --testers
```

| Size for a single run | iPhone | Requested iOS |
| --- | --- | --- |
| `large` | iPhone 17 Pro Max | 27.2.1 |
| `standard` | iPhone 14 Pro | 27.2.1 |
| `compact` | iPhone 13 mini | 26.2 |

The default tester run captures 150 screens on each phone in dark mode. Run `./review.command scanner --testers` for the focused scanner and binder walkthroughs on each phone, or `./review.command full --testers` for both appearances and accessibility audits. To isolate one phone, use `./review.command scanner --testers --device compact`. Add `--plan` to see the targets and screens without Xcode.

If a pair is unavailable, check **Xcode → Settings → Components** for the requested iOS Simulator runtimes. Select **+** for older versions. Use an Xcode installation that supports the requested runtimes. The exact software version on a physical phone may be missing from the list. The launcher keeps the exact model and OS by default. If any are missing, the review still attempts the other phones and reports an incomplete run.

If a nearby patch is acceptable, run `./review.command --testers --allow-patch-fallback`. This can use 27.2 in place of 27.2.1, for example. It keeps the model and major/minor version fixed, prefers an exact match and records the actual runtime in the gallery. Add `--check` to preview the selection first.

#### Run the three models on one installed iOS version

If your Mac only has iOS 27.0, use an explicit version to review the layouts on all three phone models.

```bash
./review.command --testers --ios 27.0 --check
./review.command full --testers --ios 27.0
```

This requests 900 screenshots on iOS 27.0. It cannot verify behavior specific to iOS 26.2 or 27.2.1. Replace 27.0 with another installed version as needed. The override requires an exact match and cannot be combined with `--allow-patch-fallback`. Omit `--ios` to restore the original tester versions.

Each tester run checks simulator availability before compiling. If no pairs are available, the runner records the error and skips the build and gallery. If some are available, it runs those phones and keeps the partial results.

The walkthrough uses sample data. Verify physical camera startup, lens switching and print quality on real hardware.

### Find and share a local review

Each review has its own dated folder under `ReviewGallery/`. Background reviews write combined output to `logs/review.log` and detailed Xcode logs to `logs/large.log`, `logs/standard.log` and `logs/compact.log` as those phones start. The offline gallery is `gallery/index.html`. Keep **PokeDen-UI-Review.zip** for sharing. It contains the gallery and screenshots with metadata. Logs remain separate and may include personal paths.

Pixel comparisons use the last successful local gallery with the same review settings when Python can import Pillow. You can remove old review folders after saving any ZIPs you need. The build cache and pointer to the latest background run live in `.build/SimulatorReview/`.

## Get screenshots through GitHub Actions

1. Open [iOS workflow checks](https://github.com/wgreelish-png/scanner/actions/workflows/ios.yml) and choose **Run workflow**.
2. Choose the branch you want to inspect. Set **Jobs to run** to `ui_review`, leave **Regression scope** at `all` and run the workflow.
3. Open the run summary and download **PokeDen-UI-Review**. Extract the entire ZIP and open **index.html** on a computer. Keep the image folders beside it.

The GitHub dropdown follows the workflow on the default branch. Before this change reaches that branch, use GitHub CLI from the desired work branch.

```bash
gh workflow run ios.yml --ref "$(git branch --show-current)" -f job_scope=ui_review -f test_scope=all
```

The GitHub review is opt-in. A regular pull request, push or full regression run skips this gallery to avoid tripling simulator work. The gallery expires after 30 days. Intermediate captures expire after three days. Anyone who can download this repository's Actions artifacts can see the samples. Keep test fixtures free of account details, keys, personal photos and real inventory.

## Follow a GitHub review

Open a phone job and expand **Walk through seller workflows in light and dark mode**. Setup, compilation, each appearance and screenshot export have separate timings. The step timer includes all of them. Each build has a 30-minute limit. Each appearance has a 55-minute test limit.

The runner reports elapsed time, log growth and the latest recognized Xcode phase, test or screen every minute during compilation and testing. A quiet compiler can still be working. The progress messages do not extend any deadline. If a job fails, look for the first error annotation and download its separate `review-log-compact`, `review-log-standard` or `review-log-large` artifact within three days. An export error after a test failure can mean XCTest never finished its result bundle.

The GitHub review uses Apple silicon runners and skips the Xcode editor index and localization extraction for simulator builds. App archives and normal regression jobs keep their existing settings.

## Inspect the result

- Expand **Coverage by feature** to find areas with missing screenshots or flagged captures. Select a feature there or use the **All features** filter. Compare phone sizes side by side or filter by appearance. Open a screenshot and use the arrows to follow the same device through the selected screens. **Actual size** shows full resolution.
- **With findings** shows possible clipping, contrast problems, small tap targets and unavailable accessibility checks. Apple's audits can miss truncated labels and flag intentional UI. Inspect the screenshot and check the control before filing a bug.
- **Changed** compares the current screen with the latest available successful review from this repository, including previous work branches. The summary links to that run. Comparison requires the same screen, appearance, phone model, iOS version and dimensions. **Previous** and **Difference** show the reference and highlight changed pixels. Dates, animated indicators and system UI can change independently of the app. The first successful run establishes a baseline.
- A failed interaction or missing capture fails the review. Other tests and phone sizes can still finish. Look in the job log for the failed assertion and in **coverage.md** for missing pages. An empty gallery means the simulator jobs produced no usable pairs. A complete gallery can still have a failed assertion after the last screenshot.

## Coverage

The 150 checkpoints run on compact, standard and Pro Max phones in light and dark mode, for 900 expected screenshots. The gallery records the selected model, runtime and commit. Each Mac builds once, uses a new simulator for that size, and deletes only that simulator at the end. Each test launch has a fresh seller profile.

The gallery groups checkpoints by feature. The commands below select entire tests, so a focused command can include screens from another feature. The totals count unique checkpoints in the gallery.

| Gallery feature | Checkpoints | What to inspect | Focused commands |
| --- | ---: | --- | --- |
| Setup | 7 | Standalone and connected setup, seller name, known and unavailable download sizes | `setup` |
| Scanner | 15 | Home, camera, match, return, missed scan, retake, PSA and NSP, variants, recent cards, large text | `setup`, `photo`, `scan-review` |
| Binder | 3 | First and next pockets, saved checklist with a skipped copy | `binder`, `scan-review` |
| Lists and offers | 21 | Empty, long and multi-selected lists, delete preview, manual entry, pricing recovery, independent duplicate quantities, offers | `lists` |
| Price tags | 27 | Seller and template, custom, bulk and graded tags, hidden selections, changed prices, queue and uncertain print recovery | `tags` |
| Show and inventory | 16 | Readiness, sale, lots, move and delete previews, settings, intake, import and export | `inventory` |
| Transactions | 7 | Show dates, purchase, long checkout and trade with stock selection | `transactions` |
| Budget and profit | 7 | Starting balance, cash, profit, history, receipt and undo preview | `budget` |
| Counts | 7 | Count review, remaining copies, checklist and difference resolution | `count` |
| Picking | 10 | Build a plan, pick partial quantities, switch locations, resume offline, review skips and transfer | `picking` |
| Research | 11 | Card, graded value, guide estimates, PSA lookup, market history and missing sales volume | `research` |
| Settings | 15 | Profiles, pricing, feature access, API and scanner settings, printer, website locations, diagnostics and privacy | `settings` |
| Feedback | 4 | Quick feedback, full form, preview and history | `feedback` |

### Automatic failure logs

Run `./review.command settings` to check **99 Diagnostics** and **171 About & Privacy**. The walkthrough uses a simulated feedback service and a fresh seller profile. It verifies that sharing starts off, persists after opt-in and relaunch, resets when recording stops, and stays off when recording resumes. It also checks manual opt-out, the active-use explanation and the disabled switch in a build without a feedback service. No report leaves the simulator.

### Build 169 layout checks

Compare the compact, standard and Pro Max captures in both appearances. The walkthroughs check the control state and fixture data before the affected captures. Also inspect clipping, contrast and reading order in the gallery.

- **01–03 and 90–92**. Check the local and connected choices, offline guidance for the chosen game, actual starting destination, image quality explanation and access requirements. Quick Feedback should offer a local save separately from sending. Check the stacked attachment targets and return to the scanner without sending.
- **10–15**. Center one card in Photo Scan. Compare the shutter and recent cards before and after a match. The prompt reads “Keep all four corners visible”. Open marks indicate the clear preview between the controls. They can disappear when the drawer leaves too little space. The full still goes to recognition. Check on a real phone that the card can fill the available area without hiding its edges under the controls. Recheck binder pages separately.
- **20–25 and 80–81**. Compare list totals, unpriced copies, offer values and the distinction between market prices and estimates. Check search, retry and next actions on a narrow display.
- **30 and 35**. The illustrated fixture uses WILL, $25 and NM. Check the actual sticker image, paper size, disconnected printer action and separate printed and applied counts. Reversing a checkmark must leave the printed total unchanged. The independent list rounding fixture still starts at $6.25.
- **40–43, 50–52, 70 and 75**. Verify inventory scope and copy counts before destructive changes. Compare sale, purchase and trade amounts, checkout readiness and receipt actions. Check recovery of saved counts and picking plans.

### Coverage limits

The gallery records specific states in 68 walkthroughs. Separate regression tests cover additional behavior without saving screenshots. These include native recognition response validation, inventory reconciliation, camera lifecycle, pricing, printer protocol and error handling. A complete gallery means every planned screenshot exists. Check the run status and findings separately for failed assertions and accessibility issues.

Use a physical phone to verify lens switching, autofocus, glare, thermal behavior and camera permission changes. Check real Bluetooth pairing, label alignment and print quality with the printer. Live sign-in, real account changes, external sharing and submitting feedback are outside this offline review. Transaction, inventory and queue operations use disposable test data.

## Add a screen

Call `reviewCapture(app, "NNN-screen-name", "Screen title")` after asserting the expected state. Keep a unique two- or three-digit number and an unchanged slug for existing baselines. Assign the number to one group in `AREAS` in `scripts/ui_review_gallery.py`. Register new methods in the appropriate focused scope in `scripts/ui_review_capture.py`. The portable tests check that every method can run on its own, that the scopes cover the full set, and that the gallery handles every planned phone and appearance. Update this table and the expected counts after adding a checkpoint.
