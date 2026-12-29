# Automated iPhone review

Run a guided tour of PokeDen on GitHub's macOS runners. Each review opens the native app with test sellers and synthetic cards. You can leave your phone disconnected.

## Get the screenshots

1. Open [iOS workflow checks](https://github.com/wgreelish-png/scanner/actions/workflows/ios.yml) and choose **Run workflow**.
2. Choose the branch you want to inspect. Set **Jobs to run** to `ui_review`, leave **Regression scope** at `all` and run the workflow.
3. Open the run summary and download **PokeDen-UI-Review**. Extract the entire ZIP and open **index.html** on a computer. Keep the image folders beside it.

The GitHub dropdown follows the workflow on the default branch. Before this change reaches that branch, use GitHub CLI from the desired work branch.

```bash
gh workflow run ios.yml --ref "$(git branch --show-current)" -f job_scope=ui_review -f test_scope=all
```

The review is opt-in. A regular pull request, push or full regression run skips this gallery to avoid tripling simulator work. The gallery expires after 30 days. Intermediate captures expire after three days. Anyone who can download this repository's Actions artifacts can see the samples. Keep test fixtures free of account details, keys, personal photos and real inventory.

## Follow a running review

Open a phone job and expand **Walk through seller workflows in light and dark mode**. Setup, compilation, each appearance and screenshot export have separate timings. The step timer includes all of them. Each build has a 30-minute limit. Each appearance has a 25-minute test limit.

The runner reports elapsed time, log growth and the latest recognized Xcode phase, test or screen every minute during compilation and testing. A quiet compiler can still be working. The progress messages do not extend any deadline. If a job fails, look for the first error annotation and download its separate `review-log-compact`, `review-log-standard` or `review-log-large` artifact within three days. An export error after a test failure can mean XCTest never finished its result bundle.

The review uses Apple silicon runners and skips the Xcode editor index and localization extraction for simulator builds. App archives and normal regression jobs keep their existing settings.

## Inspect the result

- Compare phone sizes side by side or filter by appearance. Open a screenshot and use the arrows to follow the same device through the selected screens. **Actual size** shows full resolution.
- **With findings** shows possible clipping, contrast problems, small tap targets and unavailable accessibility checks. Apple's audits can miss truncated labels and flag intentional UI. Inspect the screenshot and check the control before filing a bug.
- **Changed** compares the current screen with the latest available successful review from this repository, including previous work branches. The summary links to that run. Comparison requires the same screen, appearance, phone model, iOS version and dimensions. **Previous** and **Difference** show the reference and highlight changed pixels. Dates, animated indicators and system UI can change independently of the app. The first successful run establishes a baseline.
- A failed interaction or missing capture fails the review. Other tests and phone sizes can still finish. Look in the job log for the failed assertion and in **coverage.md** for missing pages. An empty gallery means the simulator jobs produced no usable pairs. A complete gallery can still have a failed assertion after the last screenshot.

## Coverage

The 40 checkpoints run on compact, standard and Pro Max phones in light and dark mode, for 240 expected screenshots. The gallery records the selected model, runtime and commit. Each Mac builds once, uses a new simulator for that size, and deletes only that simulator at the end. Each test launch has a fresh seller profile.

| Screens | What to inspect |
| --- | --- |
| Setup and Scan | Standalone onboarding, local locations, Photo Scan, match review, full-screen camera return and binder pockets |
| Lists and offers | Market totals, card research, editing, cash offers and an 80-card list |
| Price Tags | Disconnected printer, layout, selection, individual editor, batch preview and simulated Print Order |
| Show | Inventory, multi-select sale, purchase confirmation, receipt and long checkout |
| Counts and picking | Post-show add and replace choices, differences, pick filters, quantities and locations |
| Research and Settings | Market versus guide estimate, feature access and opening and cancelling feedback |

Tests use simulated camera results and printer acknowledgments. Verify focus, real card recognition, Bluetooth, alignment, label quality and performance on a physical iPhone and printer. The review sends no feedback and requires no personal API keys.

## Run locally on a Mac

Use Xcode 16 or newer with a compatible iOS 17 or later runtime, Python 3.12 and a clean working directory. The commands create new output directories. Move existing results aside before rerunning.

```bash
python3 -m venv .build/review
source .build/review/bin/activate
python3 -m pip install -r scripts/requirements-ci.txt
export GITHUB_SHA="$(git rev-parse HEAD)"
for size in compact standard large; do
  bash scripts/run_ios_tests.sh "review-$size"
done
mkdir -p .build/review-input
mv ReviewCaptures-compact ReviewCaptures-standard ReviewCaptures-large .build/review-input/
python3 scripts/ui_review_gallery.py --check-screens --input .build/review-input --output ReviewGallery
python3 scripts/ui_review_capture.py coverage ReviewGallery
```

For a single phone, run just its command and build a gallery using its capture directory as `--input`. Omit `--check-screens` and the full coverage command. To compare locally, add `--baseline` followed by the path to a previously extracted gallery.

To add a checkpoint, call `reviewCapture(app, "NN-screen-name", "Screen title")` with a unique literal identifier in either walkthrough suite. Verify the intended UI state before the capture. Update the expected coverage totals in the portable tests and this guide.
