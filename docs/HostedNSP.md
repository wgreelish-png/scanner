# New Scan Plus photo recognition

## Set up the iPhone

1. Link your active TCGTracking Beta Supporter account at [New Scan Plus](https://newscanplus.com/account). Create a separate scan key that allows your games, card count and network.
2. In **Settings → New Scan Plus**, paste the key, tap **Save Key**, then **Test Connection**. Testing sends no image. The service may return minute and daily quota headers. Missing values stay unknown.
3. Choose **Hybrid** for occasional checks or **Cloud** to preview every supported Photo Scan. **On-Device** is the default. Saving the key alone leaves recognition on the phone. **Forget Key** removes it from this iPhone and returns to On-Device. Revoke the key on the website to disable it on other devices.

## Use it

- **Cloud** — In Photo Scan, choose the game and take a single photo or use **Scan Binder Page**. The camera freezes. Check the image and game. For a page, adjust the maximum card count from 2 to 20. It starts at 9. Close to retake without sending.
- **Hybrid** — Start with local recognition. Tap **Check with NSP** on a match or a missed photo. The preview uses the captured still or the current pocket crop. Closing leaves the local choices intact. **Compare with Local Matches** combines compatible suggestions with the original choices.
- **Saved photo** — In New Scan Plus settings choose **Look Up Cards From a Photo**. Choose among 60 games and select a photo. This lookup leaves lists and inventory untouched. Eight games lack a native scanner mapping, including Rush of Ikorr and seven TCGTracking-only packs. They are available here.

Only **Upload This Photo** sends an image. New Scan Plus says it stores matched images to measure accuracy and improve recognition. Its retention period and handling of unmatched images are unspecified. Keep personal details out of frame. Cancelling stops the app from using a late result. It cannot recall data already sent.

For camera results, choose **Review … in Scanner** and verify the card, set, printing, condition and destination before tapping a match to add it. Accepted and tentative suggestions both require review. A page uses the full photo in service order because the documentation leaves corner coordinates ambiguous. Check for missed pockets, skip incorrect detections or search manually. Identical cards have separate review steps. An unsupported product or missing printing may require manual search. Live Scan and price-tag checks use on-device recognition.

## Integration notes

- The [December 17 API documentation](https://newscanplus.com/docs) describes a separate service from the bundled Quick Scan modules and TCGTracking’s public Scan API. The scanner still uses its usual game database and pricing provider. Suggestions cannot supply a trusted SKU, select a market price, mark a tag printed or save a card automatically.
- The device-only Keychain record supplies the native client’s X-Api-Key header. The client uses an ephemeral HTTPS session without redirects, cookies or stored URL credentials. Neither the JavaScript bridge nor the diagnostic log receives the key. Camera stills use a canvas JPEG. Photos picker images are oriented, resized and encoded from pixels without original location metadata.
- GET /api/v1/me checks the connection without spending daily scan quota. Only documented response headers supply counts. The provider has not published the account body schema.
- POST /api/v1/scans sends one multipart JPEG per confirmation with the full pack key, source phone, k of 5 and the requested maximum. The app caps the whole request at 15 MB. A single card uses a limit of 1. The documented ceilings are 100 requests per minute and 5,000 per UTC day. Account limits can be lower. Failed and empty scans may consume quota. The app never retries automatically.
- Response parsing checks the game and product identity. The public example omits the structure of ranked alternatives, so the app only includes alternatives with usable product and display fields. Validate with redacted real responses before depending on complete alternatives, geometry or account details.

## Validation

The photo_scan workflow exercises the client, catalog, decoder, account, upload controls, camera and saved-card flow with synthetic data. No account key is required. On an iPhone, verify connection and cancellation first. For a live test, explicitly approve one non-sensitive card photo and then a page with duplicate cards. Check the reported quota, correct printing and price source, individual saves and skips, and full-screen refocus. Repeat in Hybrid, close a comparison, then verify that changing to On-Device or enabling price-tag checks removes cloud actions.
