#!/usr/bin/env bash
# Generate ios/MobileDBA.xcodeproj from ios/project.yml.
#
#   scripts/generate_project.sh              the full app, including the Push Notifications capability (needs a paid
#                                            Apple Developer account to sign for a device)
#   scripts/generate_project.sh --no-push    the same app WITHOUT the push entitlement, so a free "Personal Team" Apple ID
#                                            can sign it. Everything works except push notifications (Face ID, the Secure
#                                            Enclave kill approval, all screens). Use this if Xcode says: "Personal development
#                                            teams do not support the Push Notifications capability".
#
# Then open ios/MobileDBA.xcodeproj in Xcode, or let scripts/run_on_device.sh build it. The entitlements file is generated
# (git-ignored), so this never changes anything you would commit.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
command -v xcodegen >/dev/null || { echo "error: XcodeGen not found (brew install xcodegen)" >&2; exit 2; }
NO_PUSH=0
case "${1:-}" in
  "") ;;
  --no-push) NO_PUSH=1 ;;
  *) echo "usage: $0 [--no-push]" >&2; exit 2 ;;
esac

( cd "$ROOT/ios" && xcodegen generate >/dev/null )
if [[ $NO_PUSH -eq 1 ]]; then
  cat > "$ROOT/ios/MobileDBA/MobileDBA.entitlements" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict/>
</plist>
PLIST
  echo "Generated ios/MobileDBA.xcodeproj WITHOUT the push entitlement (free Apple IDs can sign it; no push notifications)."
else
  echo "Generated ios/MobileDBA.xcodeproj with the push entitlement (needs a paid Apple Developer account for a device)."
fi
