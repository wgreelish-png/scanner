#!/usr/bin/env bash
# Run interactively on the Mac used for archiving. Only a hostname is saved locally.
set -euo pipefail
cd "$(dirname "$0")"
for tool in gh node npx; do
    if ! command -v "$tool" >/dev/null; then
        echo "Install GitHub CLI and Node.js 22 or newer before starting." >&2
        exit 1
    fi
done
node -e 'if (Number(process.versions.node.split(".")[0]) < 22) throw Error("Use Node.js 22 or newer")'
if ! gh auth status --hostname github.com >/dev/null 2>&1; then
    gh auth login --hostname github.com --web
fi
owner="$(gh api user --jq .login)"
repo="$owner/PokeDen-Feedback"
echo "This sets up $repo for private reports and deploys or updates the pokeden-feedback Cloudflare Worker."
echo "Anyone with the Worker URL can file reports. Only repository collaborators can read them."
read -r -p "Continue with this GitHub account and Worker name? [y/N] " answer
case "$answer" in y|Y) ;; *) exit 0 ;; esac
if ! gh repo view "$repo" --json visibility >/dev/null 2>&1; then
    gh repo create "$repo" --private --add-readme
    gh api --method PUT "repos/$repo/actions/permissions" -F enabled=false
fi
if [[ "$(gh repo view "$repo" --json visibility,hasIssuesEnabled,isArchived --jq '.visibility == "PRIVATE" and .hasIssuesEnabled and (.isArchived | not)')" != true ]]; then
    echo "The repository must be private with Issues enabled and must be active." >&2
    exit 1
fi
if [[ "$(gh api "repos/$repo/actions/permissions" --jq .enabled)" != false ]]; then
    echo "Disable GitHub Actions for this dedicated inbox and rerun setup." >&2
    exit 1
fi
echo "Visit https://github.com/settings/personal-access-tokens/new"
echo "Create an expiring fine-grained token for $repo only. Grant read and write for Issues and Contents."
echo "Use the token only at Wrangler’s secret prompt below."
npx --yes wrangler@4 login
npx --yes wrangler@4 deploy
printf '%s' "$repo" | npx --yes wrangler@4 secret put GITHUB_REPOSITORY
npx --yes wrangler@4 secret put GITHUB_TOKEN
read -r -p "Paste the Worker URL printed by deploy (https://pokeden-feedback.…workers.dev) " address
host="$(node -e '
    const url = new URL(process.argv[1]);
    if (url.protocol !== "https:" || url.username || url.password || url.port || url.search || url.hash ||
        url.pathname !== "/" || !/^pokeden-feedback\.[a-z0-9-]+\.workers\.dev$/.test(url.hostname)) {
        throw Error("Use the HTTPS workers.dev URL from this deployment.");
    }
    console.log(url.hostname);
' "$address")"
config=../../Config/Feedback.local.xcconfig
if [[ -e "$config" && "$(cat "$config")" != "POKEDEN_FEEDBACK_HOST = $host" ]]; then
    echo "Existing feedback configuration preserved. Set POKEDEN_FEEDBACK_HOST = $host in Config/Feedback.local.xcconfig." >&2
    exit 1
fi
printf 'POKEDEN_FEEDBACK_HOST = %s\n' "$host" > "$config"
echo "Reopen Xcode and build. Send one practice report from the bug button."
echo "Check its number at https://github.com/$repo/issues"

# Projects permission is only needed for this one-time CLI step. The Worker
# uses the separate repository-scoped token and never needs Projects access.
read -r -p "Also set up a private GitHub Project for the inbox? [Y/n] " board
case "$board" in n|N) exit 0 ;; esac
if ! gh project list --owner "$owner" --limit 1 --format json >/dev/null 2>&1; then
    gh auth refresh --hostname github.com --scopes project
fi
number="$(gh project list --owner "$owner" --limit 100 --format json \
    --jq '.projects[] | select(.title == "PokeDen Feedback" and .public == false) | .number' | head -n 1)"
if [[ -z "$number" ]]; then
    number="$(gh project create --owner "$owner" --title "PokeDen Feedback" --format json --jq .number)"
    gh project edit "$number" --owner "$owner" --visibility PRIVATE
fi
if [[ "$(gh project view "$number" --owner "$owner" --format json --jq .public)" != false ]]; then
    echo "Could not confirm project privacy. Keep using the private repository’s Issues tab." >&2
    exit 1
fi
gh project link "$number" --owner "$owner" --repo PokeDen-Feedback
echo "Open https://github.com/users/$owner/projects/$number and choose Board as the layout."
echo "In Workflows, enable Auto-add to project for $repo using filter is:issue."
