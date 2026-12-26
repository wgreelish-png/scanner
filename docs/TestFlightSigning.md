# TestFlight signing on a Mac

## Use Xcode

1. In Xcode, confirm that the selected Apple account has access to the active paid Apple Developer team. Match the app target's bundle identifier to the intended App Store Connect record. The project's current identifier is `com.cardshow.CardShowScanner`.
2. Keep the team ID in the ignored `Config/Signing.local.xcconfig`. If this checkout has no local signing file, `python3 scripts/configure_signing.py --team ABCDE12345` creates one. Use your own team ID. If the file already exists, inspect it before intentionally changing teams. The app target uses automatic signing.
3. Open `CardShowScanner.xcodeproj`, choose **CardShowScanner** and **Any iOS Device**, then choose **Product → Archive**. The scheme archives in Release. Inspect the resulting app and signing in Xcode Organizer.

A Personal Team's development signature is for local testing. Keep the existing phone app installed and export any valuable lists before changing its signing team or app identifier.

## Optional command-line check and archive

From the checkout on a Mac with full Xcode selected, compare the effective iPhone Release settings with the team and bundle ID you expect.

```sh
python3 scripts/testflight_archive.py check \
  --team ABCDE12345 --bundle-id com.cardshow.CardShowScanner
```

The helper uses Xcode's resolved settings, including the existing local signing configuration. Confirm paid membership, provisioning and access to the matching app record in Xcode and App Store Connect.

When local signing is ready, explicitly request a signed archive with the same expected identity.

```sh
python3 scripts/testflight_archive.py archive \
  --team ABCDE12345 --bundle-id com.cardshow.CardShowScanner \
  --output-dir ~/Documents/CardShowScanner-Archives
```

The helper creates a fresh subfolder inside the output directory and verifies the archived application and signature. It uses the local signing assets Xcode already has. Open the resulting `.xcarchive` in Finder to inspect it in Xcode Organizer. If signing fails, resolve it in Xcode and retry or use **Product → Archive**. Upload and distribution are separate actions in Xcode Organizer.
