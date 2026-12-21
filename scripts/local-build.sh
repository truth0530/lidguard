#!/bin/bash
# Local build signed with this Mac's Apple Development certificate.
# An ad hoc build changes identity on every build, so macOS clears the
# Accessibility permission the hotspot wake-up needs. The release script
# does not use this; public builds stay ad hoc.
set -euo pipefail
cd "$(dirname "$0")/.."
ID="${LIDGUARD_SIGN_IDENTITY:-}"
if [ -z "$ID" ]; then
  ID="$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')"
fi
[ -n "$ID" ] || { echo "중단: 사용할 수 있는 Apple Development 서명 인증서가 없습니다" >&2; exit 1; }
exec bash scripts/build.sh --sign-identity "$ID"
