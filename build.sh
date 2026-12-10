#!/bin/zsh
# Builds Stickler.app (universal: Apple Silicon + Intel) and a release zip in ./dist
# Needs only Xcode or the Command Line Tools (xcode-select --install).
set -euo pipefail
cd "$(dirname "$0")"
VERSION=1.0.0
WIMLIB=1.14.5
WIMLIB_SHA256=84221a3abd5b91228f15f8e6065c335a336237b5738197b75bf419eea561a194
APP="dist/Stickler.app"
mkdir -p build dist

# 1. wimlib (the WIM library Rufus also uses) — static, no dependencies, one binary per architecture
if [[ ! -x build/wimlib-imagex ]]; then
  [[ -f build/wimlib-$WIMLIB.tar.gz ]] || curl -fsSL -o build/wimlib-$WIMLIB.tar.gz https://wimlib.net/downloads/wimlib-$WIMLIB.tar.gz
  echo "$WIMLIB_SHA256  build/wimlib-$WIMLIB.tar.gz" | shasum -a 256 -c -
  for arch in x86_64 arm64; do
    rm -rf build/wimlib-$arch && mkdir -p build/wimlib-$arch
    tar xzf build/wimlib-$WIMLIB.tar.gz -C build/wimlib-$arch --strip-components 1
    host=$([[ $arch == arm64 ]] && echo aarch64-apple-darwin || echo x86_64-apple-darwin)
    (cd build/wimlib-$arch && ./configure --host=$host --without-ntfs-3g --without-fuse --disable-shared --enable-static \
        CC="clang -arch $arch" CFLAGS="-O2 -mmacosx-version-min=11.0" >/dev/null && make -j8 >/dev/null)
  done
  lipo -create build/wimlib-x86_64/wimlib-imagex build/wimlib-arm64/wimlib-imagex -output build/wimlib-imagex
fi

# 2. The app
for arch in x86_64 arm64; do
  swiftc -O -swift-version 5 -target $arch-apple-macos13.0 Sources/*.swift -o build/Stickler-$arch
done
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create build/Stickler-x86_64 build/Stickler-arm64 -output "$APP/Contents/MacOS/Stickler"
cp build/wimlib-imagex third_party/rufus-setup/setup_x64.exe third_party/rufus-setup/setup_arm64.exe "$APP/Contents/Resources/"
cp LICENSE "$APP/Contents/Resources/LICENSE-GPLv3.txt"
cp build/wimlib-x86_64/COPYING "$APP/Contents/Resources/wimlib-COPYING.txt"

# icon
rm -rf build/icon.iconset && mkdir -p build/icon.iconset
for s in 16 32 128 256 512; do
  sips -z $s $s assets/icon-1024.png --out build/icon.iconset/icon_${s}x${s}.png >/dev/null
  sips -z $((s*2)) $((s*2)) assets/icon-1024.png --out build/icon.iconset/icon_${s}x${s}@2x.png >/dev/null
done
iconutil -c icns build/icon.iconset -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Stickler</string>
  <key>CFBundleDisplayName</key><string>Stickler</string>
  <key>CFBundleIdentifier</key><string>io.github.brycearheeder-pixel.stickler</string>
  <key>CFBundleExecutable</key><string>Stickler</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>Stickler — a macOS port of Rufus 4.16 (© Pete Batard and contributors). GPLv3. Uses wimlib.</string>
  <key>NSRemovableVolumesUsageDescription</key><string>Stickler writes the Windows installer files to your USB drive.</string>
  <key>NSDownloadsFolderUsageDescription</key><string>Stickler reads the ISO image you select.</string>
</dict></plist>
PL

xattr -cr "$APP"
codesign --force -s - "$APP/Contents/Resources/wimlib-imagex"
codesign --force -s - "$APP"
codesign --verify --deep --strict "$APP"
rm -f dist/Stickler-$VERSION-macOS.zip
ditto -c -k --keepParent "$APP" dist/Stickler-$VERSION-macOS.zip
echo "Built $APP and dist/Stickler-$VERSION-macOS.zip"
for f in "$APP/Contents/MacOS/Stickler" "$APP/Contents/Resources/wimlib-imagex"; do echo "$(basename "$f"): $(lipo -archs "$f")"; done
