#!/bin/zsh
# Builds Squeeze.app into ./build.
# Usage: ./build.sh [--install | --zip]   (--install copies to /Applications, --zip makes build/Squeeze.zip)
set -euo pipefail
cd "$(dirname "$0")"; mkdir -p build

# The Mac's real architecture, also from a shell running under Rosetta
ARCH=x86_64; [[ "$(sysctl -n hw.optional.arm64 2>/dev/null)" == 1 ]] && ARCH=arm64

if ! swift build -c release --arch $ARCH > build/compile.log 2>&1; then
  grep -E "error:" build/compile.log | sort -u; echo "build failed"; exit 1
fi
BIN="$(swift build -c release --arch $ARCH --show-bin-path)/Squeeze"
[[ -x $BIN ]] || { echo "build failed"; exit 1; }

APP=build/Squeeze.app
rm -rf $APP
mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
cp $BIN $APP/Contents/MacOS/Squeeze

# Where full Xcode is installed (the GitHub release build), also compile the layered
# Icon Composer icon: macOS 26+ then shows the dark version in dark mode. The .icns below
# stays as the icon everywhere else (Command Line Tools builds, older macOS).
ICON_STACK=0
if xcrun --find actool >/dev/null 2>&1; then
  if xcrun actool Resources/AppIcon.icon --compile $APP/Contents/Resources --app-icon AppIcon \
       --platform macosx --target-device mac --minimum-deployment-target 14.0 \
       --output-partial-info-plist build/actool-partial.plist \
       --output-format human-readable-text --errors --warnings > build/actool.log 2>&1 \
     && [[ -f $APP/Contents/Resources/Assets.car ]]; then
    ICON_STACK=1
  else
    cat build/actool.log; echo "actool failed: keeping the plain icon"
  fi
fi
iconutil -c icns Resources/AppIcon.iconset -o $APP/Contents/Resources/AppIcon.icns
cp Resources/MenuBarIcon*.png $APP/Contents/Resources/

cat > $APP/Contents/Info.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Squeeze</string>
  <key>CFBundleDisplayName</key><string>Squeeze</string>
  <key>CFBundleIdentifier</key><string>local.squeeze.app</string>
  <key>CFBundleExecutable</key><string>Squeeze</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.8.0</string>
  <key>CFBundleVersion</key><string>21</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>CFBundleURLTypes</key>
  <array><dict>
    <key>CFBundleURLName</key><string>local.squeeze.url</string>
    <key>CFBundleURLSchemes</key><array><string>squeeze</string></array>
  </dict></array>
  <key>CFBundleDocumentTypes</key>
  <array><dict>
    <key>CFBundleTypeName</key><string>Media</string>
    <key>CFBundleTypeRole</key><string>Editor</string>
    <key>LSHandlerRank</key><string>Alternate</string>
    <key>LSItemContentTypes</key><array><string>public.image</string><string>public.movie</string><string>public.audio</string><string>com.adobe.pdf</string></array>
  </dict></array>
  <key>NSServices</key>
  <array>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>Optimise with Squeeze</string></dict>
      <key>NSMessage</key><string>optimiseFiles</string>
      <key>NSRequiredContext</key><dict/>
      <key>NSSendFileTypes</key><array><string>public.folder</string><string>public.image</string><string>public.movie</string><string>public.audio</string><string>com.adobe.pdf</string></array>
    </dict>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>Optimise Aggressively with Squeeze</string></dict>
      <key>NSMessage</key><string>optimiseFilesAggressive</string>
      <key>NSRequiredContext</key><dict/>
      <key>NSSendFileTypes</key><array><string>public.folder</string><string>public.image</string><string>public.movie</string><string>public.audio</string><string>com.adobe.pdf</string></array>
    </dict>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>Downscale 50% with Squeeze</string></dict>
      <key>NSMessage</key><string>downscaleFiles</string>
      <key>NSRequiredContext</key><dict/>
      <key>NSSendFileTypes</key><array><string>public.image</string><string>public.movie</string></array>
    </dict>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>Edit or Combine as PDF with Squeeze</string></dict>
      <key>NSMessage</key><string>openInPDFTools</string>
      <key>NSRequiredContext</key><dict/>
      <key>NSSendFileTypes</key><array><string>com.adobe.pdf</string><string>public.image</string></array>
    </dict>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>Trim or Join Videos with Squeeze</string></dict>
      <key>NSMessage</key><string>openInVideoTools</string>
      <key>NSRequiredContext</key><dict/>
      <key>NSSendFileTypes</key><array><string>public.movie</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

[[ $ICON_STACK == 1 ]] && plutil -insert CFBundleIconName -string AppIcon $APP/Contents/Info.plist

codesign --force --sign - $APP >/dev/null 2>&1
echo "Built $APP"

if [[ "${1:-}" == "--zip" ]]; then
  rm -f build/Squeeze.zip
  ditto -c -k --sequesterRsrc --keepParent $APP build/Squeeze.zip
  echo "Packaged build/Squeeze.zip"
fi

if [[ "${1:-}" == "--install" ]]; then
  pkill -x Squeeze 2>/dev/null || true
  rm -rf /Applications/Squeeze.app
  cp -R $APP /Applications/
  /System/Library/CoreServices/pbs -update 2>/dev/null || true
  echo "Installed to /Applications/Squeeze.app"
fi
