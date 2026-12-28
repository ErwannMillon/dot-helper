#!/bin/bash
set -eu
cd "$(dirname "$0")"
app="dist/Dot Helper.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" dist/cache
flags=(-swift-version 5 -module-cache-path "$PWD/dist/cache")
case "${1:-build}" in
  test)
    swiftc "${flags[@]}" Sources/{Dot,Note}.swift Tests/Tests.swift -o dist/tests
    dist/tests
    swiftc "${flags[@]}" -D DOT_TEST Sources/{Dot,Note}.swift Tests/Transport.swift -o dist/transport-tests
    dist/transport-tests
    swiftc "${flags[@]}" Sources/Transcript.swift Tests/TranscriptTests.swift -o dist/transcript-tests
    dist/transcript-tests
    swiftc "${flags[@]}" Sources/{Dot,Note,AX,DotCall}.swift Tests/CallTests.swift -o dist/call-tests
    dist/call-tests
    swiftc "${flags[@]}" Sources/{Dot,Note,AX,DotWindow}.swift Tests/DotWindowTests.swift -o dist/window-tests
    dist/window-tests
    swiftc "${flags[@]}" Sources/{Dot,Note,Transcript,Panel,Draft,Views,MessageText}.swift Tests/DraftTests.swift -o dist/draft-tests
    dist/draft-tests
    swiftc "${flags[@]}" Sources/Startup.swift Tests/StartupTests.swift -o dist/startup-tests
    dist/startup-tests
    swiftc "${flags[@]}" Sources/Focus.swift Tests/FocusTests.swift -o dist/focus-tests
    dist/focus-tests
    ;;
  check)
    swiftc "${flags[@]}" Sources/{Dot,Note}.swift Tests/Check.swift -o dist/check
    dist/check
    ;;
  respect)
    swiftc "${flags[@]}" Sources/{Dot,Note,Focus}.swift Tests/Respect.swift -o dist/respect
    dist/respect
    ;;
  preview)
    swiftc "${flags[@]}" Sources/{Dot,Note,Views,Draft,MessageText}.swift Tests/Preview.swift -o dist/preview
    dist/preview
    ;;
  focus-preview)
    swiftc "${flags[@]}" Sources/{Dot,Note,Views,Draft,MessageText,Focus,FocusViews}.swift Tests/FocusPreview.swift -o dist/focus-preview
    dist/focus-preview
    ;;
  build)
    swiftc "${flags[@]}" -O Sources/*.swift -o dist/DotHelper
    swiftc "${flags[@]}" Resources/MakeIcon.swift -o dist/make-icon
    dist/make-icon
    iconutil -c icns dist/Dot.iconset -o "$app/Contents/Resources/Dot.icns"
    cp Resources/Info.plist "$app/Contents/"
    cp dist/DotHelper dist/DotHelper.next
    mv dist/DotHelper.next "$app/Contents/MacOS/DotHelper"
    # Prefer a stable identity so macOS can associate subsequent builds with this app.
    identity="${DOT_SIGN_IDENTITY:-}"
    if [[ -z "$identity" ]]; then
        identity="$(security find-identity -v -p codesigning | awk '/"Apple Development: / { ++n; id=$2 } END { if (n == 1) print id }')"
    fi
    if [[ -z "$identity" ]]; then
        echo "No unique Apple Development identity. Using an ad hoc signature. Permissions may reset." >&2
        identity=-
    fi
    codesign --force --sign "$identity" --timestamp=none "$app"
    codesign --verify --strict "$app"
    ;;
  *) exit 2 ;;
esac
