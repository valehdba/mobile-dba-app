#!/usr/bin/env bash
# Generate ios/MobileDBA.xcodeproj from ios/project.yml. The app has no push or other special capabilities, so a free
# "Personal Team" Apple ID can sign it. Then open the project in Xcode, or let scripts/run_on_device.sh build it.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
command -v xcodegen >/dev/null || { echo "error: XcodeGen not found (brew install xcodegen)" >&2; exit 2; }
[[ $# -eq 0 ]] || { echo "usage: $0" >&2; exit 2; }
( cd "$ROOT/ios" && xcodegen generate >/dev/null )
echo "Generated ios/MobileDBA.xcodeproj"
