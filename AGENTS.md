# Starting a scanner session

Start with [PROJECT_CONTEXT.md](PROJECT_CONTEXT.md) for the app map, seller
workflows and data model. Check the current branch and HEAD against the
[changelog](CHANGELOG.md). The [known issues](KNOWN_ISSUES.md) distinguish
test failures from review findings. The [roadmap](ROADMAP.md) contains proposals.
See [integrations](INTEGRATIONS.md) for service boundaries and setup links.

# Branch workflow

- Use one work branch per calendar day in `America/New_York`, named
  `codex/YYYY-MM-DD`.
- Reuse that day's existing local or remote branch for every request. Continue
  in its existing checkout where possible; do not create a feature branch for
  each task unless the user explicitly asks.
- When starting a new day's branch, carry forward the accumulated app changes,
  including unmerged work from the previous day. Keep existing history intact.
- Treat `codex/2027-01-01-ui-rework` as a separate feature branch. Use the
  daily branch as the base for subsequent days. Keep the UI rework separate
  until the owner asks to merge it. Apply shared fixes to the daily branch.

# GitHub project status

- Track assigned features and bugs on the [scanner board](https://github.com/users/wgreelish-png/projects/1).
  Match cards by repository and issue number. Read the current Status options
  and any instructions on the board before moving cards.
- Leave new reports in New until triage. Move selected cards from Planned to
  In Progress when implementation starts. Keep them open during development.
- Move to Ready to Test when a build containing the change is available to
  testers. A source commit or a queued check alone is insufficient.
- Move to Fixed when the acceptance checks pass or the owner confirms resolution.
  The board closes issues moved to Fixed and sends closed items to Fixed.
  Respect manual moves and closures. Keep unrelated cards intact.
- Verify each status change on the board. If access is unavailable, report the
  pending moves. Do not substitute issue labels or close issues to move cards.

# Simulator coverage for every app change

- Review the full app diff, including the owner's edits, before finishing a task.
  Add or extend the matching simulator regression tests in the same change.
  Do this without waiting for a separate request. Preserve unrelated local edits.
- Exercise changed logic in `Tests/` and changed user interactions in `UITests/`.
  Assert the result and relevant failure or recovery path. For a bug, reproduce
  the original failure. Use deterministic fixtures and simulated hardware.
- For visible changes, update the relevant [review walkthrough](docs/SimulatorReview.md)
  with assertions before captures. Keep focused selectors, capture totals,
  fixtures and Xcode test target membership in sync. Preserve existing coverage.
- Run `python3 scripts/check_simulator_coverage.py` before committing. It flags
  missing test edits. Verify each behavior against the actual assertions even
  when the check passes. Include the scenarios covered, what ran and what
  remains unverified in the handoff. Cover changes to tooling with portable tests.

# Validation workflow

- Finish implementation before running checks.
- Push the completed changes and start the relevant GitHub checks, then report
  that they are running. Do not wait for CI to finish unless the user asks.

- Prefer the smallest relevant `job_scope` and `test_scope` in
  `.github/workflows/ios.yml`; use `tooling` for runner/parser/workflow-only changes.
  Full UI and Release checks remain explicit opt-ins (`job_scope=all` for all jobs).
- Automatic PR and main-push validation runs portable checks and native tests.
  Branch pushes also check simulator test edits on Linux. Before a PR exists,
  dispatch the relevant focused iOS scope after pushing.
- Report the exact commit and run link promptly. A queued/running check is not a
  passing result. Do not use synchronous `gh run watch` or poll until completion
  unless the user asks to wait.
