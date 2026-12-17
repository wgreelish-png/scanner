Quick Scan Watch 1.3.0
For CardShowScanner • Chrome or Edge on a computer

Set up once
1. Extract the entire ZIP to a permanent folder, e.g. Documents\Quick-Scan-Watch.
   Keep the folder in place after installing.
2. Open chrome://extensions or edge://extensions in the address bar.
3. Turn on Developer mode, choose Load unpacked and select the extracted
   folder containing manifest.json. Only install where permitted by your browser.
4. Pin Quick Scan Watch from the Extensions menu.
5. Open or reload https://tcgtracking.com/newscanplus/quick and use it normally.

Updating an existing installation
Replace the files in the original extension folder. Click Reload on its
extension card, then reload the Quick Scan tab.

Every visit
The extension watches the active Quick Scan page, including later loads.
Use the games and scan actions you care about. The site may need a working
camera for some features to load. Opening the extension is optional.

A number on the icon means modules are waiting for review. A question mark
indicates unresolved checks in your history. Click the icon for details.
The green strip shows progress for the open tab. The Review and All tracked
lists span visits. Updating the extension in the same folder preserves the
December checkpoint history and reviewed alerts.

The December 15, 2026 checkpoint contains verified hashes for 96 public
script paths. Review compares a file with its most recent verified copy, or
with the checkpoint on its first check. All tracked also shows the separate
comparison with the 55 vendor scripts pinned in CardShowScanner Build 140.
Seven scripts have iPhone-specific changes. Their comparison uses the
original vendor hashes. Saved observations can be checked against these
pins offline. Each pinned script in the report includes its iOS feature.

• First seen — a module path outside the checkpoint, observed in this history
  for the first time. It may have existed before this visit.
• Changed — different bytes from the last verified copy or checkpoint hash.
  The checker can catch changes even when the version in the URL stays put.
• Version only — an unfamiliar version is waiting for byte verification.
  A successful matching hash clears this alert.
• Now checked — the first copy of a previously reviewed, unverified new path
  is available for review.
• Declared only — the page mentioned the module without an observed request.
• Query omitted — only the path was recorded. No verification request was
  made for a URL with unrecognized parameters.

Save evidence
Keep the Quick Scan tab open, click the icon and wait for checks to finish.
Choose Save review ZIP. It includes the accessible scripts from this tab,
manifest.csv with per-URL results and report.json with the history, checkpoint
hashes and versions, iOS pins, and unobserved paths. If the tab has closed, Save report ZIP
exports metadata only. Check the contents before sharing any code. Only
share materials you are authorized to share. Do not run exported scripts.

For declared iOS scripts, expand the capture list in the popup or see
unverifiedIOSVersions in report.json. Different URL versions appear first. Open DevTools
Network, enable Preserve log and Disable cache, reload Quick Scan and use
live scanning, photo scanning and OCR. Workers can load scripts that the
extension cannot see. Save the JavaScript response bodies matching the listed
URLs alongside the review ZIP. Each checkpoint or iOS hash identifies a
previously verified file until the current response has been collected.

Mark reviewed clears the displayed pending alerts. Later comparisons use
the same checkpoint and your last verified hashes. Reload Quick Scan to check
again. To erase the local history, remove the extension from your browser.
Downloaded files remain in the download folder until you remove them.

How discovery works
The extension checks script elements, module preloads, import maps and new
Resource Timing entries, including dynamic imports that appear after initial
page load. New filenames and folders work without editing a checklist.
It watches the top-level Quick Scan page on tcgtracking.com. Public .js and
.mjs files under /newscanplus/assets/ are eligible, along with equivalent
assets, js and vendor directories on nsp-static.tcgtracking.com.

Only scripts already requested by the page are eligible for an extra GET.
It omits credentials and referrers, disallows redirects, and revalidates
public cache entries. Only recognized public v parameters are retained.
The SHA-256 describes this separate response, which could differ from the
bytes executed by the site. A hash difference alone says nothing about
recognition quality. No camera permissions are requested by this extension.
It does not save card data, photos, headers, cookies, account responses or
HAR files. Script bodies stay in the tab until exported or the tab closes.
No uploads, external notifications, app updates or vendor replacements occur.

Coverage limits
No scheduled checks run while Quick Scan is closed. Each URL is checked at
most once per page load. Unexercised features, worker-internal imports,
inline scripts, blobs, other hosts and resources omitted by the browser may
be missed. A missing file on a visit is never treated as a confirmed removal.
Failed, blocked, redirected or invalid responses are excluded from the ZIP.
Responses require a JavaScript MIME type and nonempty UTF-8 text. The tool
checks for common error pages without executing the scripts.
Limits per tab are 160 URLs, two simultaneous checks, 15 seconds per check,
12 MiB per script, about 32 MiB read and 22 MiB retained for export. History
has room for 512 distinct module paths. History shows the latest observation
per normalized path. The ZIP distinguishes different versions in this tab.

If your browser blocks unpacked extensions, use a permitted PC or the earlier
manual capture method. This extension operates separately from the iPhone app
and the hosted Scan API.
