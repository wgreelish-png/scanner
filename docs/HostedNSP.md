# New Scan Plus photo recognition

## Set up the iPhone

1. Link your active TCGTracking Beta Supporter account at [New Scan Plus](https://newscanplus.com/account). Create a separate scan key that allows your games, card count and network.
2. In **Settings → New Scan Plus**, paste the key, tap **Save Key**, then **Test Connection**. Testing sends no image. The service may return minute and daily quota headers. Missing values stay unknown.
3. Choose **Hybrid** for occasional checks or **Cloud** to preview every supported Photo Scan. **On-Device** is the default. Saving the key alone leaves recognition on the phone. **Forget Key** removes it from this iPhone and returns to On-Device. Revoke the key on the website to disable it on other devices.

## Use it

- **Cloud** — In Photo Scan, choose the game and take a single photo or use **Scan Binder Page**. The camera freezes. Check the image and game. A page starts at the last reported account limit, capped at 20. If that limit is unknown, it starts at 20. Lower the maximum to any value down to 2. An account limited to one card can still use on-device page scanning. Close to retake without sending.
- **Hybrid** — Start with local recognition. Tap **Check with NSP** on a match or a missed photo. The preview uses the captured still or the current pocket crop. Closing leaves the local choices intact. **Compare with Local Matches** combines compatible suggestions with the original choices.
- **Saved photo** — In New Scan Plus settings choose **Look Up Cards From a Photo**. Choose among 60 games and select a photo. This lookup leaves lists and inventory untouched. Eight games lack a native scanner mapping, including Rush of Ikorr and seven TCGTracking-only packs. They are available here.

Only **Upload This Photo** sends an image. New Scan Plus says it stores matched images to measure accuracy and improve recognition. Its retention period and handling of unmatched images are unspecified. Keep personal details out of frame. Cancelling stops the app from using a late result. It cannot recall data already sent.

For camera results, choose **Review … in Scanner** and verify the card, set, printing, condition and destination before tapping a match to add it. Accepted and tentative suggestions both require review. Live Scan and price-tag checks use on-device recognition.

### Review a binder page

1. Compare the count to the photo. Tap an outline or a number to change pockets. Numbers follow the order returned by NSP. The numbered controls remain available if corners are missing or inconsistent with the photo.
2. Check the stamp, set, number and printing. An exclamation mark flags an uncertain match or edition. For a tie, compare the ranked products and confirm the physical edition even if both scores are high. A missing finish requires a choice from the product’s available printings or **Find Printing**. The app checks the downloaded catalog by exact product ID.
3. Add, skip or search. Closing search without a save returns to that pocket. Changing pockets preserves your edits during the review. An added copy gets a checkmark and a skipped one gets a minus. Separate copies keep their own positions.
4. Check for missing cards before finishing. Scan omissions separately. Saved cards and **Scan Order** labels keep the original numbered order regardless of tap order. Pending reviews are in memory only.

A missed single-card photo offers **Look Up PSA Slab**. Opening it passes the game into Research. You choose whether to scan a barcode or enter a certificate. A miss alone triggers no PSA lookup or re-upload.

## Integration notes

- The [December 17 API documentation](https://newscanplus.com/docs) describes a separate service from the bundled Quick Scan modules and TCGTracking’s public Scan API. The scanner still uses its usual game database and pricing provider. Suggestions cannot supply a trusted SKU, select a market price, mark a tag printed or save a card automatically.
- The device-only Keychain record supplies the native client’s X-Api-Key header. The client uses an ephemeral HTTPS session without redirects, cookies or stored URL credentials. Neither the JavaScript bridge nor the diagnostic log receives the key. Camera stills use a canvas JPEG. Photos picker images are oriented, resized and encoded from pixels without original location metadata.
- GET /api/v1/me checks the connection without spending daily scan quota. Only documented response headers supply counts. The provider has not published the account body schema.
- POST /api/v1/scans sends one multipart JPEG per confirmation with the full pack key, source phone, k of 5 and the requested maximum. The app caps the whole request at 15 MB. A single card uses a limit of 1. The documented ceilings are 100 requests per minute and 5,000 per UTC day. Account limits can be lower. Failed and empty scans may consume quota. The app never retries automatically.
- Response parsing checks the game and product identity. The public example omits the structure of ranked alternatives, so the app only includes alternatives with usable product and display fields. Build 156 treats `quad`, pixel dimensions `w` and `h`, printing options and alternative labels as optional. Neither the website demo nor its listing helper is called. The December 29 capture contained no authenticated v1 scan. Validate with redacted real responses before depending on complete alternatives, geometry or account details.

## Validation

The photo_scan workflow exercises the client, catalog, decoder, account, upload controls, camera and saved-card flow with synthetic data. No account key is required. On an iPhone, verify connection and cancellation first. For a live test, explicitly approve one non-sensitive card photo and then a page with duplicate cards. Check the reported quota, correct printing and price source, individual saves and skips, and full-screen refocus. Repeat in Hybrid, close a comparison, then verify that changing to On-Device or enabling price-tag checks removes cloud actions.
