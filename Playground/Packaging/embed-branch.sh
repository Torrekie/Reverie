#!/bin/sh
# Called only for this app's build products. The SDK stays out of the tweak packages.
set -eu
case "${1:-}" in
    /*/ReverieCheck.app) app=$1 ;;
    *) echo 'Expected the path to the ReverieCheck.app build product.' >&2; exit 1 ;;
esac
framework="$app/Frameworks/Branch.framework"
marker="$app/ReverieBranchVariant.txt"
archive=${REVERIE_BRANCH_ARCHIVE:-}
if [ -z "$archive" ]; then
    if [ -d "$framework" ]; then
        # Only remove the files this build phase embeds, in its own app product.
        cmp -s "$(dirname "$0")/Branch-LICENSE.txt" "$framework/LICENSE.txt" || exit 1
        rm -f "$framework/Branch" "$framework/Info.plist" "$framework/LICENSE.txt"
        if [ -d "$framework/_CodeSignature" ]; then
            rm -f "$framework/_CodeSignature/CodeResources"
            rmdir "$framework/_CodeSignature"
        fi
        rmdir "$framework"
    fi
    rm -f "$marker"
    exit 0
fi
version=${REVERIE_BRANCH_VERSION:-1.45.0}
variant=${REVERIE_BRANCH_VARIANT:-standard}
case "$version/$variant" in
    1.45.0/standard|1.45.0/noidfa)
        if [ "$variant" = noidfa ]; then
            expected=5fad28456f40136c7dc8743e9fac6297e74224917dc127f9a4e89b9fc2cbf6c4
        else
            expected=893907b51f7e675e9b966cfb0e2ef16d4b35cccd8b20e169b4de57df37914ccd
        fi
        device=ios-arm64
        simulator=ios-arm64_x86_64-simulator
        ;;
    1.40.2/standard)
        expected=da0016d91331902ae3a140cd23f02e70a8fb7adb247a26fa70dbc48f7c1c0727
        device=ios-arm64_armv7
        simulator=ios-arm64_i386_x86_64-simulator
        ;;
    *) echo "Unsupported Branch SDK: $version $variant" >&2; exit 1 ;;
esac
case "${2:-}" in
    iphoneos) slice=$device ;;
    iphonesimulator) slice=$simulator ;;
    *) echo "Unsupported Branch test platform: $2" >&2; exit 1 ;;
esac
digest=$(shasum -a 256 "$archive")
if [ "${digest%% *}" != "$expected" ]; then
    echo "Expected the official Branch $version $variant archive." >&2
    exit 1
fi
mkdir -p "$framework"
for file in Branch Info.plist; do
    unzip -p "$archive" "Branch.xcframework/$slice/Branch.framework/$file" >"$framework/$file"
done
if [ "$version" = 1.40.2 ]; then
    case "$2" in
        iphoneos) lipo "$framework/Branch" -thin arm64 -output "$framework/Branch" ;;
        iphonesimulator) lipo "$framework/Branch" -remove i386 -output "$framework/Branch" ;;
    esac
fi
chmod 755 "$framework/Branch"
cp "$(dirname "$0")/Branch-LICENSE.txt" "$framework/LICENSE.txt"
codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --timestamp=none "$framework"
printf '%s\n' "$variant" > "$marker"
