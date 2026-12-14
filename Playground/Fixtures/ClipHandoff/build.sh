#!/bin/bash
set -eu
if [[ $# != 2 && $# != 4 ]]; then
    echo "Usage: $0 REVERIE_REPO OUTPUT.ipa [SGProbe.o SGScreenCaptureCheck.o]" >&2
    exit 2
fi
repo=$(cd "$1" && pwd -P)
dir=$(cd "$(dirname "$0")" && pwd -P)
output=$2
metadata=${REVERIE_CAPTURE_METADATA_ONLY:-0}
start=${REVERIE_CAPTURE_START_CHECK:-0}
if [[ "$metadata:$start" != 0:0 && "$metadata:$start" != 1:0 && "$metadata:$start" != 0:1 ]]; then
    echo 'Choose at most one of REVERIE_CAPTURE_METADATA_ONLY=1 and REVERIE_CAPTURE_START_CHECK=1' >&2
    exit 2
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/reverie-clip-app.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
app="$work/Payload/ReverieCheck.app"
mkdir -p "$app"
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
cc=(xcrun --sdk iphoneos clang -target arm64-apple-ios14.0 -isysroot "$sdk" -fobjc-arc -fblocks -fno-modules -Os
    -I "$repo/Playground" -I "$repo/Shared" -I "$repo/Tweak" -Wno-deprecated-declarations)
support=("$repo/Shared/SGScreenCaptureSupport.m"
         "$repo/Shared/SGFunctionRange.m" "$repo/Shared/SGMethodArguments.m")
if [[ "$metadata" == 1 ]]; then
    "${cc[@]}" -DREVERIE_CAPTURE_METADATA_ONLY=1 "$dir/main.m" "$dir/RPCMetadata.m" \
        "${support[@]}" -framework UIKit -framework Foundation -o "$app/ReverieCheck"
elif [[ "$start" == 1 ]]; then
    "${cc[@]}" -DREVERIE_CAPTURE_START_CHECK=1 -DREVERIE_SENSOR_MODULE=1 \
        "$dir/main.m" "$dir/RPCMetadata.m" "$dir/StartSubmission.m" "$repo/Playground/SGScreenCaptureCheck.m" \
        "$repo/Tweak/SGScreenCaptureKit.m" "$repo/Tweak/SGAudioSample.m" "${support[@]}" \
        -framework UIKit -framework Foundation -framework CoreMedia -framework AudioToolbox -o "$app/ReverieCheck"
else
    if [[ $# == 4 ]]; then
        checkSources=("$3" "$4")
    else
        checkSources=("$repo/Playground/SGProbe.m" "$repo/Playground/SGScreenCaptureCheck.m")
    fi
    # The sensor module uses its own SGHost. Leave the guest's ordinary probe build flags intact.
    for source in "$dir/Readout.m" "$repo/Tweak/SGScreenCaptureKit.m" "$repo/Tweak/SGAudioSample.m"; do
        "${cc[@]}" -DREVERIE_SENSOR_MODULE=1 -c "$source" -o "$work/$(basename "$source" .m).o"
    done
    "${cc[@]}" "$dir/main.m" "${checkSources[@]}" "$work/"*.o \
        "$dir/SGOutputInspection.m" \
        "${support[@]}" \
        -framework UIKit -framework Foundation -framework QuartzCore -framework CoreGraphics \
        -framework CoreMotion -framework CoreLocation -framework AVFoundation -framework CoreMedia -framework CoreVideo \
        -framework AudioToolbox -framework CoreBluetooth -framework SystemConfiguration -framework Network \
        -framework GameController -weak_framework CoreNFC -weak_framework ARKit -weak_framework HomeKit \
        -weak_framework HealthKit -weak_framework MapKit -o "$app/ReverieCheck"
fi
for language in en zh-Hans; do
    mkdir -p "$app/$language.lproj"
    cp "$repo/Playground/Resources/$language.lproj/Localizable.strings" "$dir/$language.lproj/Handoff.strings" "$app/$language.lproj/"
done
cp "$repo"/Playground/Resources/AppIcon*.png "$app/"
python3 - "$repo/Playground/Info.plist" "$app" "$metadata" "$start" <<'PY'
import pathlib, plistlib, sys
base, app = map(pathlib.Path, sys.argv[1:3])
metadata = sys.argv[3] == '1'
start = sys.argv[4] == '1'
info = plistlib.loads(base.read_bytes())
keys = ('CFBundlePackageType', 'CFBundleExecutable', 'CFBundleIcons', 'CFBundleIcons~ipad', 'UIDeviceFamily',
        'UISupportedInterfaceOrientations', 'UILaunchScreen', 'NSMicrophoneUsageDescription', 'NSScreenCaptureUsageDescription')
guest = {key: info[key] for key in keys}
guest.update(CFBundleIdentifier='dev.torrekie.reverie.check.clip-handoff', CFBundleName='Reverie Clip Handoff',
             CFBundleDisplayName='Clip Handoff', CFBundleVersion='3', CFBundleShortVersionString='1.0',
             CFBundleDevelopmentRegion='en', CFBundleSupportedPlatforms=['iPhoneOS'], MinimumOSVersion='14.0')
if metadata:
    guest.update(CFBundleIdentifier='dev.torrekie.reverie.check.capture-interfaces',
                 CFBundleName='Reverie Capture Interfaces', CFBundleDisplayName='Capture Interfaces', CFBundleVersion='2')
    guest.pop('NSMicrophoneUsageDescription')
    guest.pop('NSScreenCaptureUsageDescription')
elif start:
    guest.update(CFBundleIdentifier='dev.torrekie.reverie.check.capture-start',
                 CFBundleName='Reverie Capture Start', CFBundleDisplayName='Capture Start', CFBundleVersion='1',
                 NSMicrophoneUsageDescription='Compare microphone settings for two starts. No audio is saved.',
                 NSScreenCaptureUsageDescription='Check two starts for this app. No video is saved.')
(app / 'Info.plist').write_bytes(plistlib.dumps(guest, fmt=plistlib.FMT_BINARY))
for lang, name, mic, capture in (
    ('en', 'Clip Handoff', 'Inspect microphone samples during this check.',
     'Share this app to check clip export. Temporary movies are deleted after inspection.'),
    ('zh-Hans', '蝶梦片段交接检查', '在本次检查中核对麦克风样本。',
     '共享本 App 以检查片段导出。检查结束后删除临时短片。'),
):
    if metadata:
        localized = dict(CFBundleDisplayName='采集接口声明' if lang == 'zh-Hans' else 'Capture Interfaces')
    elif start:
        localized = (dict(CFBundleDisplayName='采集启动检查',
                          NSMicrophoneUsageDescription='核对两次共享启动时的麦克风设置，不保存录音。',
                          NSScreenCaptureUsageDescription='核对本 App 的两次共享启动，不保存画面。')
                     if lang == 'zh-Hans' else {k: guest[k] for k in ('CFBundleDisplayName', 'NSMicrophoneUsageDescription',
                                                                       'NSScreenCaptureUsageDescription')})
    else:
        localized = dict(CFBundleDisplayName=name, NSMicrophoneUsageDescription=mic, NSScreenCaptureUsageDescription=capture)
    (app / f'{lang}.lproj' / 'InfoPlist.strings').write_bytes(plistlib.dumps(localized, fmt=plistlib.FMT_BINARY))
PY
/usr/bin/codesign --force --sign - --timestamp=none "$app"
/usr/bin/codesign --verify --strict "$app"
(cd "$work" && /usr/bin/zip -qrX built.ipa Payload)
/usr/bin/unzip -tqq "$work/built.ipa"
mv -f "$work/built.ipa" "$output"
