#!/bin/bash
set -euo pipefail
if [[ $# != 2 ]]; then
    echo "Usage: $0 REVERIE_REPO OUTPUT.tipa" >&2
    exit 2
fi
repo=$(cd "$1" && pwd -P)
dir=$(cd "$(dirname "$0")" && pwd -P)
output=$2
work=$(mktemp -d "${TMPDIR:-/tmp}/reverie-pressure.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
app="$work/Payload/ReverieCheck.app"
mkdir -p "$app"
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
cc=(xcrun --sdk iphoneos clang -target arm64-apple-ios14.0 -isysroot "$sdk" -fobjc-arc -fblocks -fno-modules -Os
    -I "${THEOS:-$HOME/theos}/vendor/include" -I "$repo/Shared" -I "$repo/Tweak" -Wno-deprecated-declarations)
"${cc[@]}" -Wl,-dead_strip "$dir/main.m" "$repo/Shared/SGDirectPressureSupport.m" \
    -framework UIKit -framework Foundation -framework CoreMotion -o "$app/ReverieCheck"
for language in en zh-Hans; do
    mkdir -p "$app/$language.lproj"
    cp "$dir/$language.lproj/Localizable.strings" "$app/$language.lproj/"
    /usr/bin/plutil -lint "$app/$language.lproj/Localizable.strings"
done
cp "$repo"/Playground/Resources/AppIcon*.png "$app/"
python3 - "$repo/Playground/Info.plist" "$app" <<'PY'
import pathlib, plistlib, sys
base, app = map(pathlib.Path, sys.argv[1:])
info = plistlib.loads(base.read_bytes())
guest = {key: info[key] for key in ('CFBundlePackageType', 'CFBundleExecutable', 'CFBundleIcons', 'CFBundleIcons~ipad',
                                    'UIDeviceFamily', 'UISupportedInterfaceOrientations', 'UILaunchScreen')}
guest.update(CFBundleIdentifier='dev.torrekie.reverie.check.pressure-readings', CFBundleName='Reverie Pressure Readings',
             CFBundleVersion='2', CFBundleShortVersionString='1.1', CFBundleDevelopmentRegion='en',
             CFBundleSupportedPlatforms=['iPhoneOS'], MinimumOSVersion='14.0')
for lang, name in (('en', 'Pressure Readings'), ('zh-Hans', '气压与温度')):
    localized = dict(CFBundleDisplayName=name)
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
