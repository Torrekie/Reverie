#!/bin/bash
set -euo pipefail
if [[ $# != 2 && ! ( $# == 3 && $3 == --interfaces ) ]]; then
    echo "Usage: $0 REVERIE_REPO OUTPUT.tipa [--interfaces]" >&2
    exit 2
fi
repo=$(cd "$1" && pwd -P)
dir=$(cd "$(dirname "$0")" && pwd -P)
output=$2
work=$(mktemp -d "${TMPDIR:-/tmp}/reverie-photo-depth.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
app="$work/Payload/ReverieCheck.app"
mkdir -p "$app"
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
cc=(xcrun --sdk iphoneos clang -target arm64-apple-ios14.0 -isysroot "$sdk" -fobjc-arc -fblocks -fno-modules -Os
    -I "${THEOS:-$HOME/theos}/vendor/include" -I "$repo/Shared" -I "$repo/Tweak" -Wno-deprecated-declarations)
interfaces=0
if [[ ${3:-} == --interfaces ]]; then interfaces=1; fi
"${cc[@]}" -DREVERIE_SENSOR_MODULE=1 -DREVERIE_PHOTO_INTERFACES=$interfaces -Wl,-dead_strip "$dir/main.m" \
    "$repo/Tweak/SGPhotoObjects.m" "$repo/Tweak/SGPhotoMatteAccess.m" "$repo/Tweak/SGDepthAccess.m" \
    "$repo/Shared/SGFunctionRange.m" \
    -framework UIKit -framework Foundation -framework AVFoundation -framework ImageIO \
    -framework CoreVideo -framework CoreMedia -framework CoreGraphics -framework IOSurface -o "$app/ReverieCheck"
for language in en zh-Hans; do
    mkdir -p "$app/$language.lproj"
    cp "$dir/$language.lproj/Localizable.strings" "$app/$language.lproj/"
    /usr/bin/plutil -lint "$app/$language.lproj/Localizable.strings"
done
cp "$repo"/Playground/Resources/AppIcon*.png "$app/"
python3 - "$repo/Playground/Info.plist" "$app" "${3:-}" <<'PY'
import pathlib, plistlib, sys
base, app = map(pathlib.Path, sys.argv[1:3])
interfaces = sys.argv[3] == '--interfaces'
info = plistlib.loads(base.read_bytes())
guest = {key: info[key] for key in ('CFBundlePackageType', 'CFBundleExecutable', 'CFBundleIcons', 'CFBundleIcons~ipad',
                                    'UIDeviceFamily', 'UISupportedInterfaceOrientations', 'UILaunchScreen')}
guest.update(CFBundleIdentifier='dev.torrekie.reverie.check.photo-depth', CFBundleName='Reverie Photo Depth',
             CFBundleVersion='5', CFBundleShortVersionString='5.0', CFBundleDevelopmentRegion='en',
             CFBundleSupportedPlatforms=['iPhoneOS'], MinimumOSVersion='14.0')
if interfaces:
    guest.update(CFBundleIdentifier='dev.torrekie.reverie.check.photo-interfaces',
                 CFBundleName='Reverie Photo Interfaces')
for lang, name, usage in (
    ('en', 'Photo Depth', 'Take one front camera photo to compare depth readings. No photo or depth map is saved or sent.'),
    ('zh-Hans', '照片深度', '使用前置相机拍摄一次，核对照片深度。不保存或传输照片和深度图。'),
):
    if interfaces:
        localized = dict(CFBundleDisplayName='Photo Interfaces' if lang == 'en' else '照片读取接口')
    else:
        localized = dict(CFBundleDisplayName=name, NSCameraUsageDescription=usage)
    if lang == 'en':
        guest.update(localized)
    (app / f'{lang}.lproj' / 'InfoPlist.strings').write_bytes(plistlib.dumps(localized, fmt=plistlib.FMT_BINARY))
(app / 'Info.plist').write_bytes(plistlib.dumps(guest, fmt=plistlib.FMT_BINARY))
PY
/usr/bin/codesign --force --sign - --timestamp=none "$app"
/usr/bin/codesign --verify --strict "$app"
(cd "$work" && /usr/bin/zip -qrX built.ipa Payload)
/usr/bin/unzip -tqq "$work/built.ipa"
mv -f "$work/built.ipa" "$output"
