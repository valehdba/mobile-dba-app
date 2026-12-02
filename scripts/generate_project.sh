#!/usr/bin/env bash
# Generate ios/MobileDBA.xcodeproj from ios/project.yml. Then open the project in Xcode, or let scripts/run_on_device.sh build it.
#
#   scripts/generate_project.sh              with the home-screen widget (needs the App Group capability: a paid Apple Developer team)
#   scripts/generate_project.sh --no-widget  without it: the app alone, which a free "Personal Team" Apple ID can sign
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
command -v xcodegen >/dev/null || { echo "error: XcodeGen not found (brew install xcodegen)" >&2; exit 2; }
MODE="${1:-}"
[[ $# -le 1 && ( -z "$MODE" || "$MODE" == "--no-widget" ) ]] || { echo "usage: $0 [--no-widget]" >&2; exit 2; }

if [[ "$MODE" == "--no-widget" ]]; then
  # the same spec without the lines marked "widget-only" (the extension target, its embedding and the App Group entitlement)
  python3 - "$ROOT/ios/project.yml" "$ROOT/ios/project.nowidget.yml" <<'PYEOF'
import sys
src, dst = sys.argv[1:3]
out, skipping = [], False
for line in open(src):
    if "widget-only:begin" in line: skipping = True; continue
    if "widget-only:end" in line: skipping = False; continue
    if skipping or "# widget-only" in line: continue
    out.append(line)
open(dst, "w").write("".join(out))
PYEOF
  ( cd "$ROOT/ios" && xcodegen generate --spec project.nowidget.yml >/dev/null )
  echo "Generated ios/MobileDBA.xcodeproj (without the widget)"
else
  ( cd "$ROOT/ios" && xcodegen generate >/dev/null )
  echo "Generated ios/MobileDBA.xcodeproj"
fi
