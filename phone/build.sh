#!/bin/bash
# Dot Phone.   ./build.sh gen | check | build | release | install [release] | log | ps
set -euo pipefail
cd "$(dirname "$0")"

# Your Apple team and a bundle ID of your own: copy signing.env.example to signing.env.
[ ! -f signing.env ] || . ./signing.env
export DOT_TEAM_ID="${DOT_TEAM_ID:-}" DOT_BUNDLE_ID="${DOT_BUNDLE_ID:-local.dotphone}"
BUNDLE_ID="$DOT_BUNDLE_ID"
# The unsigned compile check has its own output, so it can never replace a signed build.
DERIVED=".build/DerivedData"
DERIVED_CHECK=".build/DerivedData-check"

app_path() {   # $1 = Debug | Release
  echo "$DERIVED/Build/Products/$1-iphoneos/DotPhone.app"
}

gen() {
  command -v xcodegen >/dev/null || { echo "xcodegen is missing: brew install xcodegen" >&2; exit 1; }
  xcodegen generate --quiet
}

need_signing() {
  [ -n "$DOT_TEAM_ID" ] && [ "$DOT_BUNDLE_ID" != "local.dotphone" ] && [ "$DOT_BUNDLE_ID" != "com.example.dotphone" ] && return
  echo "Set your team and bundle ID first: cp signing.env.example signing.env, then edit it." >&2
  exit 1
}

xcb() {   # $1 = configuration, $2 = derived data path, rest = xcodebuild arguments
  local config="$1" derived="$2"
  shift 2
  xcodebuild -project DotPhone.xcodeproj -scheme DotPhone -configuration "$config" \
    -destination "generic/platform=iOS" -derivedDataPath "$derived" "$@"
}

# Sets DEVICE_ID to $DEVICE (udid, name or serial) if given, otherwise to the one iPhone that
# devicectl reports as available or connected. Exits when there is none, or more than one.
resolve_device() {
  DEVICE_ID="${DEVICE:-}"
  if [ -z "$DEVICE_ID" ]; then
    local json
    json="$(mktemp -t dotphone-devices)"
    # Column titles, as listed by devicectl itself; the JSON carries each match's "identifier".
    if ! xcrun devicectl list devices \
        --filter "Model BEGINSWITH 'iPhone' AND (State BEGINSWITH 'available' OR State BEGINSWITH 'connected')" \
        --json-output "$json" >/dev/null; then
      rm -f "$json"
      echo "devicectl could not list devices." >&2
      exit 1
    fi
    DEVICE_ID="$(/usr/bin/python3 - "$json" <<'PY'
import json, sys
devices = json.load(open(sys.argv[1])).get("result", {}).get("devices", [])
ids = [d.get("identifier", "") for d in devices if d.get("identifier")]
if len(ids) == 1:
    print(ids[0])
elif len(ids) > 1:
    sys.stderr.write("More than one iPhone is available: set DEVICE=<udid> (xcrun devicectl list devices).\n")
PY
)"
    rm -f "$json"
  fi
  if [ -z "$DEVICE_ID" ]; then
    echo "No single available iPhone. Plug it in and unlock it, or set DEVICE=<udid>." >&2
    exit 1
  fi
}

case "${1:-}" in
  gen)
    gen ;;
  check)   # compile only, no signing, separate output
    gen
    xcb Debug "$DERIVED_CHECK" CODE_SIGNING_ALLOWED=NO build ;;
  build)   # signed device build (Debug)
    need_signing
    gen
    xcb Debug "$DERIVED" -allowProvisioningUpdates build
    echo "Built $(app_path Debug)" ;;
  release) # signed device build (Release): use this one when measuring start-up time
    need_signing
    gen
    xcb Release "$DERIVED" -allowProvisioningUpdates build
    echo "Built $(app_path Release)" ;;
  install) # ./build.sh install  or  ./build.sh install release
    if [ "${2:-}" = "release" ]; then APP="$(app_path Release)"; else APP="$(app_path Debug)"; fi
    [ -d "$APP" ] || { echo "No build at $APP. Run ./build.sh build (or release) first." >&2; exit 1; }
    if ! codesign --verify --deep --strict "$APP" 2>/dev/null \
        || [ ! -f "$APP/embedded.mobileprovision" ]; then
      echo "$APP is not a signed device build. Run ./build.sh build (or release) first." >&2
      exit 1
    fi
    resolve_device
    xcrun devicectl device install app --device "$DEVICE_ID" "$APP" ;;
  log)
    resolve_device
    mkdir -p .build
    TMP="$(mktemp .build/dot-phone.log.XXXXXX)"
    if xcrun devicectl device copy from --device "$DEVICE_ID" \
        --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
        --source Documents/dot-phone.log --destination "$TMP" >/dev/null && [ -s "$TMP" ]; then
      mv "$TMP" .build/dot-phone.log      # the previous copy is only replaced by a good one
      cat .build/dot-phone.log
    else
      rm -f "$TMP"
      echo "Could not copy the log; the previous copy (if any) is untouched at .build/dot-phone.log." >&2
      exit 1
    fi ;;
  ps)      # is the app's process alive right now? Does NOT launch it.
    resolve_device
    echo "Processes matching DotPhone on $DEVICE_ID (no rows = the app is not running):"
    xcrun devicectl device info processes --device "$DEVICE_ID" --search DotPhone ;;
  *)
    echo "usage: $0 gen|check|build|release|install [release]|log|ps" >&2
    exit 2 ;;
esac
