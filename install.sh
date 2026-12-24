#!/bin/zsh
# Squeeze installer.
#
#   curl -fsSL https://raw.githubusercontent.com/luvai-052/squeeze/main/install.sh | zsh
#
# Downloads the latest release, installs it to /Applications and starts it.
# Options (pass after `zsh -s --`):
#   --with-encoders   also `brew install` the optional encoders for smaller files
#   --from-source     build locally instead of downloading (needs Xcode Command Line Tools)
set -euo pipefail

REPO="luvai-052/squeeze"
APP="/Applications/Squeeze.app"
WITH_ENCODERS=0; FROM_SOURCE=0
for a in "$@"; do
  case $a in
    --with-encoders) WITH_ENCODERS=1 ;;
    --from-source) FROM_SOURCE=1 ;;
    *) echo "Unknown option: $a"; exit 1 ;;
  esac
done

say() { print -P "%F{green}==>%f %B$1%b"; }
die() { print -P "%F{red}error:%f $1"; exit 1; }

[[ $(uname -s) == Darwin ]] || die "Squeeze is a macOS app."
major=$(sw_vers -productVersion | cut -d. -f1)
(( major >= 14 )) || die "Squeeze needs macOS 14 (Sonoma) or later."
(( FROM_SOURCE )) || [[ $(uname -m) == arm64 ]] || die "Release builds are Apple Silicon only. Use --from-source on Intel Macs."

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

if (( FROM_SOURCE )); then
  xcode-select -p >/dev/null 2>&1 || die "Install the Command Line Tools first: xcode-select --install"
  say "Building from source"
  git clone --depth 1 "https://github.com/$REPO.git" "$TMP/src" >/dev/null
  "$TMP/src/build.sh" >/dev/null
  SRC_APP="$TMP/src/build/Squeeze.app"
else
  say "Downloading the latest release"
  curl -fsSL -o "$TMP/Squeeze.zip" "https://github.com/$REPO/releases/latest/download/Squeeze.zip" \
    || die "Download failed. Check your connection, or try --from-source."
  ditto -x -k "$TMP/Squeeze.zip" "$TMP"
  SRC_APP="$TMP/Squeeze.app"
fi

[[ -d $SRC_APP ]] || die "Squeeze.app not found in the download."

say "Installing to $APP"
pkill -x Squeeze 2>/dev/null || true
rm -rf "$APP"
ditto "$SRC_APP" "$APP"
# The app is ad-hoc signed (not notarised), so remove the download quarantine flag
# that would otherwise make Gatekeeper refuse to open it.
xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true
/System/Library/CoreServices/pbs -update 2>/dev/null || true   # registers the Finder Quick Actions

if (( WITH_ENCODERS )); then
  if command -v brew >/dev/null; then
    say "Installing optional encoders with Homebrew"
    brew install pngquant jpegoptim gifsicle ghostscript webp ffmpeg
  else
    print "Homebrew not found – skipping encoders. Squeeze works without them (see README)."
  fi
fi

say "Starting Squeeze – look for its icon in the menu bar"
open "$APP"
print "\nUninstall any time with:  rm -rf $APP \"\$HOME/Library/Application Support/Squeeze\""
