# PokeDen Collectibles 1.0 (164) • External TestFlight beta

Use **PokeDen Collectibles** for the app name in App Store Connect. If you created a record under an earlier name, edit **App Information → Name** on that record and save. Keep the existing bundle ID and SKU. Xcode still shows **CardShowScanner** as the project, target and scheme.

## 1. Prepare your Mac

Back up the iPhone and export important inventory and lists. Keep the existing app installed. Changing signing teams or app identifiers can prevent access to the previous installation’s data.

1. In Xcode, open **Settings → Apple Accounts** and sign in. Confirm that the paid Apple Developer Program team appears. The Account Holder should accept any pending agreements.
2. Check out the branch you want to test. Use the [Mac signing guide](TestFlightSigning.md) to set the paid Team ID in the local signing file. If the file already exists, check which team it names.
3. Open **CardShowScanner.xcodeproj**. Click the blue project, then **Targets → CardShowScanner → Signing & Capabilities**. Check that automatic signing is enabled, the paid team is selected for Release and the bundle ID is `com.cardshow.CardShowScanner`.
4. Let Xcode register the app ID. If you need to register it manually, open [Identifiers](https://developer.apple.com/account/resources/identifiers/list), choose **+ → App IDs → App**, and enter that exact ID under **Explicit**. If it is unavailable, check the team and any existing registration before changing the ID.

## 2. Create the Apple app record once

In [App Store Connect → Apps](https://appstoreconnect.apple.com/apps), open the matching record if it already exists. Otherwise choose **+ → New App**. Creating a record requires the Account Holder, Admin or App Manager role.

| Field | Value |
| --- | --- |
| Platform | iOS |
| Name | PokeDen Collectibles, if available |
| Primary language | English (U.S.) |
| Bundle ID | `com.cardshow.CardShowScanner` under the paid team |
| SKU | A unique internal identifier such as `CSS-IOS-001` |

Choose **Create**. If the bundle ID is missing from the dropdown, check the team and registration in step 1. Creating a record does not publish the app.

## 3. Upload from Xcode

For one-tap bug reports, follow the [private inbox setup](../server/feedback/README.md) before archiving. Verify the signed app’s feedback service hostname, use a synthetic report and check the issue and its status on the phone. Without a configured service, **Quick Feedback** offers local saving and manual sharing. A friend needs no GitHub or TCGTracking login to file a report.

1. Check the Release build result for the commit you intend to archive. In Xcode select the **CardShowScanner** scheme and **Any iOS Device (arm64)**. If Archive is disabled, check that you have a device destination selected.
2. Choose **Product → Archive**. When it finishes, open **Window → Organizer → Archives** and select version **1.0 (164)**. Use a fresh build number if Apple has already accepted that number.
3. Choose **Distribute App → App Store Connect**, use automatic signing and follow the prompts to upload. Some versions call this **TestFlight & App Store**. Avoid **TestFlight Internal Only** because that upload cannot go to friends outside your team.
4. Open the app’s **TestFlight** tab in App Store Connect. Wait for processing, check for email from Apple about validation, and complete any **Missing Compliance** questions based on the app’s encryption use. Verify the build number Apple received.

## 4. Install on your iPhone first

Under **Internal Testing**, create a group, add your own App Store Connect user and select the processed build. Install [TestFlight](https://apps.apple.com/app/testflight/id899247664) on an iPhone running iOS 17 or later. Open the invitation on that phone, accept it and tap **Install**. Check your existing lists and stock, then test a scan, a price lookup and a label.

## 5. Invite friends privately

Confirm provider permission for external testing of the bundled scanner modules. Keep sponsored access disabled unless permitted. Review the archive privacy report.

1. Fill out **Test Information** using the [beta description, reviewer instructions and tester checklist](TestFlightNotes.md). Add a monitored feedback email and review contact. Give Apple working sample access through private review fields. Keep customer inventory and personal keys out of the review account.
2. Under **External Testing**, create a group such as **Card Show Friends**. Add the build, enter **What to Test** and submit the first build for TestFlight App Review.
3. After approval, add friends by email and start testing or notify testers if necessary. Each friend installs TestFlight and opens the invitation on their own iPhone. They can use standalone inventory or sign in to their own TCGTracking account for website inventory. Each build expires 90 days after upload.

## Before the show

Install build 147 or later on each phone using Unassigned or custom local locations. Keep a backup before testing. Older builds cannot interpret these new destinations, so avoid downgrading after saving cards there.

One build serves the whole group. Each iPhone has a separate app installation and local database. There is no automatic stock sharing between phones. If several people sell from a shared table, assign distinct boxes so two phones cannot sell the same card.

1. Install and open the app on every phone while online. Existing users can open **Settings → Review Scanner Setup**. Select **Use Standalone**, choose the game and tap **Continue → Go to Scan**. No account, Beta key or hosted photo upload is needed.
2. With Wi-Fi on, choose **Scan into Inventory**. Allow camera access. Complete the game database download, scan a test card and confirm the match. Tap **Add 1 Card** to add it to inventory. Check **Show → Inventory** for one copy in Unassigned. Use **Destination** on Scan to choose Binder, Toploaders or another location for your next scan. Repeat the download for each game on each phone.
3. For a list you may want to keep separate, choose **Scan into List**. **Finish List** opens it. Choose **Add to Inventory** only for stock you own. For a recount, open **Show → Post-Show Count**. Start or resume a count, then review the totals and choose **Add to Inventory** for extra copies or **Replace Inventory** for a full recount of the selected location.
4. Open **Show → Choose Show**. If you've already created shows, select one or choose **Set Up New Show**. Check that its dates include the day of the event. For a practice sale use a separate test profile or test show. Verify the count, undo the transaction in **Transaction History** and verify the count again.
5. Relaunch in airplane mode, verify inventory and test recognition with the saved game. Reconnect for fresh prices and online features. If printing, pair the printer in **Settings → Label printer** and print a sample. Export a backup under **Show → Inventory → Inventory Settings → Export Inventory CSV** for each location. A CSV is a stock snapshot and omits profile settings and transaction history.
6. For website data, choose **Settings → Review Scanner Setup → Connect TCGTracking**, sign in with your own account and choose website locations. Review **From TCGTracking** before applying an import. Selecting a website location does not upload local cards. Avoid importing the same physical stock twice. Saved sign-ins and existing website bindings are preserved when revisiting setup.

### If Apple review is pending

External approval has no guaranteed turnaround. Keep the working installation in place. For a small group with their phones present and authorized for development testing, the paid team can register devices and run the app directly from Xcode. Use the same team and bundle ID, select the actual iPhone, trust the Mac when prompted, enable Developer Mode if required, and choose **Product → Run**. A development build relies on a valid provisioning profile. Test it with the phone disconnected. Back up data before changing how an app is installed. Avoid granting App Store Connect access to friends to speed up distribution. Keep a printed or exported inventory and a manual transaction log as a fallback.

## Which connection to use

| Feature | Access |
| --- | --- |
| Scan, save lists, manage local inventory and record sales | No login. Download a game database before scanning offline. Choose an active show for sales. Physical labels require a supported printer. |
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

Profiles do not lock out other users of an unlocked device. Scanner databases, device preferences, printer hardware and manual diagnostic exports are shared. Automatic failure reports and their consent are per profile. The app checks confirmed native login names and compares the website shipper ID when available. Some pages omit that ID. First association then depends on confirming the correct account. A location name or submitted form alone cannot verify ownership. Use separate phones for unrelated users.

## Privacy and acceptance


Review the archive privacy report against the actual deployment. The manifest declares linked photos for functionality and analytics, plus support and diagnostic data for app functionality, without tracking. Live scans and price-tag checks run locally. New Scan Plus reports storing matched uploads. Retention periods and handling of unmatched images are unspecified. Review website sign-in and identifiers, artwork and price queries, optional server logs and PSA certificate lookups, support links and the privacy policy. The optional manual feedback attachment includes device-wide diagnostics and may include aggregated counts across profiles. Check that your App Store privacy disclosures cover the optional failure logs, including crash, performance and interaction data for app functionality. Verify that [automatic failure reports](DeviceHealthMonitoring.md#automatic-failure-logs) start off in each profile and remain unavailable in builds without a feedback service.

The **testflight** GitHub Actions scope runs tooling, selected native and UI tests and an unsigned device Release build. CI performs no signing or submission. Build 141’s UI job timed out without identifying a failing test. Build 142 reports the stalled phase before cleanup. See [runner details](TestWorkflow.md).

Check a real upgrade and a fresh installation, two profiles with overlapping location IDs, sign-out, returning to the original lists and queue, public prices after denied premium access, cancellation of an NSP preview, physical camera refocus and Bluetooth printing. Use approved sample data and review any report before sharing it.
