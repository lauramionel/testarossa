#!/bin/zsh
# Builds Testarossa.app next to this script.
# Needs: Xcode command line tools and `brew install whisper-cpp` (1.9.1 or later, for libparakeet).
set -e
cd "$(dirname "$0")"
BREW="$(brew --prefix)"
APP="Testarossa.app"

if [[ ! -f "$BREW/include/parakeet.h" ]]; then
  echo "whisper.cpp with Parakeet not found. Run: brew install whisper-cpp   (or brew upgrade whisper-cpp)" >&2
  exit 1
fi

compile() {
  swiftc -O -swift-version 5 -target arm64-apple-macos14.0 \
    -I CWhisper -Xcc -I"$BREW/include" \
    -L"$BREW/lib" -lwhisper -lparakeet -lggml -lggml-base \
    Sources/*.swift -o "$1" 2> >(grep -v "ld: warning" >&2)
}

# `./build.sh preview` builds build/testarossa-preview only and leaves the installed app
# (and its macOS permissions) alone: use it for --demo, --render, --simulate and --file.
if [[ "$1" == "preview" ]]; then
  mkdir -p build
  compile build/testarossa-preview
  echo "built $PWD/build/testarossa-preview"
  exit 0
fi

# `./build.sh film` builds build/testarossa-film, the demo-film renderer (Film/main.swift on the
# real indicator and the real cleaner).
if [[ "$1" == "film" ]]; then
  mkdir -p build
  swiftc -O -swift-version 5 -target arm64-apple-macos14.0 Sources/Overlay.swift Sources/Clean.swift Film/main.swift -o build/testarossa-film
  echo "built $PWD/build/testarossa-film"
  exit 0
fi

mkdir -p "$APP/Contents/MacOS"
compile "$APP/Contents/MacOS/Testarossa"
cp Info.plist "$APP/Contents/Info.plist"

# macOS ties the Accessibility permission to the app's signature. Signed with the self-signed
# "Testarossa Local" identity made by ./setup-signing.sh, the app keeps the same identity across
# rebuilds and keeps its permissions. Without it the app is ad-hoc signed and must be allowed
# again after each build.
KC="$HOME/Library/Keychains/testarossa-signing.keychain-db"
if [[ -f "$KC" ]]; then
  security unlock-keychain -p testarossa-local "$KC"
  codesign --force --keychain "$KC" --sign "Testarossa Local" "$APP"
else
  codesign --force --sign - "$APP"
  echo "ad-hoc signed: run ./setup-signing.sh once to keep macOS permissions across rebuilds"
fi
echo "built $PWD/$APP"
