# Optional private feedback inbox

The iPhone sends a report to this Cloudflare Worker. The Worker creates an issue in one dedicated **private** GitHub repository. You read it on GitHub, and the sender can check whether that issue is open or closed. Testers do not need a GitHub login. Leave the app host empty to keep reports on the phone.

## Guided setup on your Mac

Install [GitHub CLI](https://cli.github.com/) and [Node.js 22 or later](https://nodejs.org/). In a terminal at the root of the scanner checkout, run the command below.

~~~sh
bash server/feedback/setup.sh
~~~

The helper asks which account to use by showing your signed-in GitHub name for confirmation. It creates a private, initialized PokeDen-Feedback repository if missing, disables Actions on a new inbox, verifies privacy and asks Wrangler to deploy the Worker. Use a dedicated Worker name and account. Redeploying replaces the Worker with that name. Enter your fine-grained token only at Wrangler’s GITHUB_TOKEN prompt. The helper writes just the Worker hostname to the ignored Xcode configuration. Run the smoke test in step 5 below on your phone before distribution.

The helper also offers to create or link a **private** GitHub Project with your GitHub CLI login. The Worker never needs that extra project access. In the linked project, choose **Board**, then open **Workflows → Auto-add to project**. Choose the private PokeDen-Feedback repository, set the filter to `is:issue` and enable the workflow. Add any earlier reports manually. Try the statuses **New**, **Planned**, **In Progress**, **Ready to Test** and **Fixed**. Close the actual issue when resolved so its reporter sees **Closed** in My Feedback.

## Manual setup

1. On GitHub create a **private** repository such as `PokeDen-Feedback`, initialize it with a README on `main`, enable Issues and disable Actions. Keep its collaborators limited to people who should see every submitted report. Never use the public scanner repository. Optionally create a private GitHub Project, add a board view grouped by Status and configure its auto-add workflow for issues in this repository.
2. Under **GitHub Settings → Developer settings → Personal access tokens → Fine-grained tokens**, create an expiring token limited to that one repository. Grant **Issues → Read and write** and **Contents → Read and write** for private screenshot files. GitHub includes metadata read access. No project, workflow or administration access is needed. Without Contents write access, reports containing screenshots will remain queued.
3. Install Node.js 22 or later. Use a Cloudflare account with Workers, SQLite Durable Objects and rate limit bindings available. From the checkout root run the commands below. The mocked tests need no credentials. The initial deployment fails closed until both secrets are set.

   ```sh
   cd server/feedback
   node --test worker.test.mjs
   npx wrangler@4 login
   npx wrangler@4 deploy
   npx wrangler@4 secret put GITHUB_REPOSITORY
   npx wrangler@4 secret put GITHUB_TOKEN
   ```

   At the first secret prompt paste the exact case-sensitive `owner/PokeDen-Feedback`. At the second paste the token. Keep secrets out of shell arguments, source files and app builds. Use a repository and default branch with letters, digits, hyphens or underscores. Adjust the unique rate limit namespace IDs in `wrangler.toml` if your account already uses them.

4. Copy the hostname printed by Wrangler, typically `pokeden-feedback.your-subdomain.workers.dev`. Add this line in `Config/Feedback.local.xcconfig`, replacing the example with your **bare HTTPS hostname**. Omit the scheme, port and path. Rebuild and distribute the app with this configuration.

   ```xcconfig
   POKEDEN_FEEDBACK_HOST = feedback.example.test
   ```

5. Submit a synthetic report using the bug button. Check the private repository for a single issue and check its number on the phone. Try a harmless screenshot and inspect the link as a collaborator. Close the issue and refresh its status in the app. Keep the first line of the issue body intact for matching. Check privacy disclosures and retention before inviting friends.

## Operations and privacy

- **Public intake, private reports.** Anyone who learns the hostname can submit a new report. A random bearer UUID belongs to one report and authorizes its status lookup. It does not authenticate a tester. The bundled limits allow 6 submissions and 60 total requests per minute per source IP per Cloudflare location. Shared show Wi-Fi may cause temporary queueing. These limits are approximate. For a restricted event, consider a Cloudflare custom domain with an IP allowlist or WAF rules and disable the workers.dev route to prevent bypass. For roaming testers, add revocable per-tester authorization before relying on membership restrictions. Monitor usage and rotate or revoke the token if needed.
- **Storage.** GitHub stores summaries and optional diagnostics on issues. Screenshots are committed as `feedback-screenshots/<uuid>.jpg` on the private default branch. Deleting a report on the phone or closing an issue leaves that Git history intact. A failed issue request can leave a private screenshot behind. Keep the repository private, restrict notifications, review attachments for sensitive data and define a deletion policy that accounts for history. The Worker checks repository identity and privacy before each operation and never follows GitHub redirects. Keep request bodies and Authorization headers out of logs.
- **Retries.** One Durable Object per report retains hashes of the bearer and original submission, the numeric repository ID and issue creation status/number. Keep this namespace and its records for as long as reports can be retried. Concurrent requests serialize. If an issue creation response is lost, retries search GitHub for its unique first-line marker and never send a second ambiguous create. Indexing can take time. If a create never reached GitHub, the report can stay pending. After checking the repository, an operator can create a recovery issue with the exact first line `PokeDenFeedback` followed immediately by the lowercase report UUID without hyphens. Retrying then links that receipt. Recover the text separately with the sender's consent. Avoid editing this marker or moving issues to another repository.

## Wire format

Use HTTPS and `Authorization: Bearer <random UUIDv4>` with a different secret for every report. Send JSON to `POST /v1/feedback` with a distinct UUIDv4 `id`, `kind` of Bug, Idea or Other, `screen` up to 128 characters, `summary` up to 6,000 characters and optionally `screenshot` (base64 JPEG, 500 KiB decoded) and `diagnostics` (16,000 UTF-8 bytes). The request cap is 1 MiB. Retry with the same ID, bearer and content. Read `GET /v1/feedback/<id>` with the same bearer. Successful replies are HTTP 200 or 201 with only `number` and `state` (open or closed). HTTP 404 hides unknown receipts and mismatched secrets, 409 rejects changed content for a claimed ID, and 429 or 503 indicate a retry later.
