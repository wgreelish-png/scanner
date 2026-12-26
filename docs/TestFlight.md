# Card Show Scanner 1.0 (142) • External TestFlight beta

## First distribution

1. Back up the iPhone and export important inventory and lists before changing signing teams or app IDs. The original profile opens the existing installation's files in place. A different app container cannot inherit them automatically.
2. Check that the TCGTracking agreement covers external testing of the bundled scanner modules. Separately confirm permission to serve paid data to other people before enabling sponsored access. For ordinary testing, leave it disabled.
3. Follow the [Mac signing guide](TestFlightSigning.md). Use the paid team’s matching iOS record in [App Store Connect](https://appstoreconnect.apple.com/) or create one under **Apps → + → New App**. The intended bundle ID is **com.cardshow.CardShowScanner**. Choose an available name, primary language and a unique internal SKU such as **CSS-IOS-001**.
4. Archive and validate the Release build. In Organizer choose **Distribute App → App Store Connect → Upload**. Avoid the internal-only distribution option for an external beta. Use a fresh build number for each replacement upload. Complete export compliance, any agreements and processing checks.
5. Test the build yourself in an internal TestFlight group. Supply the [beta description, reviewer instructions and tester checklist](TestFlightNotes.md), a monitored email address, review contact and authorized review access. Verify the archive privacy report and actual provider terms. Create an external group, select the build and submit it for TestFlight App Review. Invite friends by email after approval. Each build expires after 90 days.

## Which connection to use

| Feature | Access |
| --- | --- |
| Scan, save lists and print labels | Download a game database for scanning. Physical labels require a supported printer. |
| Standard market prices | Public Open API. No paid key required. |
| Inventory import and pick lists | The tester's own signed-in TCGTracking account and active website locations. |
| Market activity and Graded Research | The tester's eligible Beta credentials and allowed IP, or a permitted device token for [My Server](../server/research/README.md). |
| Automatic PSA lookup | Authorized certificate adapter and owner access to the configured server. |
| Hosted photos | Separate eligible [NSP key](HostedNSP.md) and explicit approval for each upload. |

Open **Settings → Feature Access** to check setup. Saved credentials alone cannot establish coverage or membership. Use **API connection** to test the two Beta services independently. Standard prices remain separate.

If authorized, generate a unique token per tester on your research server. Configure the digest, limit and explicit opt-in described in the server guide, then deploy behind HTTPS. Give each tester only the HTTPS origin and their own private device token for **API connection → My Server**. Remove their roster entry and restart to revoke. Limits share the operator’s upstream quota. Never send owner tokens, website passwords or upstream keys to testers.

## Another account on the same iPhone

Finish printing and save edits. In **Settings → Inventory Profiles**, enter a local name and choose **Create and Switch**. Sign into the corresponding website account. Check the website before choosing **Use This Account**. Returning without connecting pauses website reads after a sign-in attempt. Select the previous profile to resume its work.

The original profile preserves existing paths. Each profile has its own SwiftData store, show book, pick and count records, website locations, label approvals and queue, website session and Keychain services. Signing out locally removes this profile’s website session and saved login. Use the separate Forget controls for API credentials. Signing out keeps the local inventory.

Profiles do not lock out other users of an unlocked device. Scanner databases, device preferences, printer hardware and diagnostics are shared. The app checks confirmed native login names and compares the website shipper ID when available. Some pages omit that ID. First association then depends on confirming the correct account. A location name or submitted form alone cannot verify ownership. Use separate phones for unrelated users.

## Privacy and acceptance

Review the archive privacy report against the actual deployment. The manifest declares linked photos for functionality and analytics without tracking. Live scans and price-tag checks run locally. New Scan Plus reports storing matched uploads. Retention periods and handling of unmatched images are unspecified. Review website sign-in and identifiers, artwork and price queries, optional server logs and PSA certificate lookups, support links and the privacy policy. The optional feedback attachment includes device-wide diagnostics and may include aggregated counts across profiles.

The **testflight** GitHub Actions scope runs tooling, selected native and UI tests and an unsigned device Release build. CI performs no signing or submission. Build 141’s UI job timed out without identifying a failing test. Build 142 reports the stalled phase before cleanup. See [runner details](TestWorkflow.md).

Check a real upgrade and a fresh installation, two profiles with overlapping location IDs, sign-out, returning to the original lists and queue, public prices after denied premium access, cancellation of an NSP preview, physical camera refocus and Bluetooth printing. Use approved sample data and review any report before sharing it.
