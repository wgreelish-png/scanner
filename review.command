#!/bin/bash
# Double-click in Finder, or use e.g. ./review.command tags
set -euo pipefail
cd "$(dirname "$0")"
# Finder can launch Terminal with only Apple's minimal PATH.
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  case "$(xcode-select -p 2>/dev/null || true)" in
    ""|*/CommandLineTools) export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ;;
  esac
fi
for python in python3 /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3; do
  if "$python" -c 'import sys; sys.exit(sys.version_info < (3, 9))' 2>/dev/null; then
    exec "$python" -u scripts/review_mac.py "$@"
  fi
done
echo "Install and open Xcode 16 or newer. This review also needs Python 3.9 or newer (brew install python)." >&2
exit 1
