#!/bin/bash
set -euo pipefail

usage() {
    printf '%s\n' 'Usage: bash ios-shell/scripts/build-ios.sh [--configuration Debug|Release] [--sdk iphonesimulator|iphoneos] [--destination VALUE] [--derived-data PATH] [--signing unsigned|configured] [--setting KEY=VALUE ...] [--quiet]' \
        'Builds the Pure Swift Xcode scheme (unsigned by default; configured signing uses local Xcode settings). No archive, export, upload, or installation is performed.' \
        'Repeatable --setting entries are forwarded to xcodebuild as build settings; --quiet suppresses xcodebuild log output.' \
        'Only arm64 iOS devices and arm64 simulators are supported. macOS and full Xcode are required (no JDK or Gradle needed).'
}
fail() { printf 'error: %s\n' "$*" >&2; exit 69; }
configuration=Debug
sdk=iphonesimulator
destination=""
derived_data=""
signing=unsigned
quiet=false
extra_settings=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --configuration|--sdk|--destination|--derived-data|--signing)
            [[ $# -ge 2 && -n "$2" ]] || fail "Missing value for $1."
            case "$1" in
                --configuration) configuration="$2" ;;
                --sdk) sdk="$2" ;;
                --destination) destination="$2" ;;
                --derived-data) derived_data="$2" ;;
                --signing) signing="$2" ;;
            esac
            shift 2 ;;
        --setting)
            [[ $# -ge 2 && "$2" == *=* ]] || fail "Expected --setting KEY=VALUE."
            extra_settings+=("$2")
            shift 2 ;;
        --quiet) quiet=true; shift ;;
        --help|-h) usage; exit 0 ;;
        *) usage >&2; fail "Unknown argument: $1." ;;
    esac
done
case "$configuration" in Debug|Release) ;; *) fail "Expected --configuration Debug or Release." ;; esac
case "$sdk" in iphonesimulator|iphoneos) ;; *) fail "Expected --sdk iphonesimulator or iphoneos." ;; esac
case "$signing" in unsigned|configured) ;; *) fail "Expected --signing unsigned or configured." ;; esac
[[ "$(uname -s)" == Darwin ]] || fail "ZeehoCoui iOS build requires macOS with full Xcode; no app or framework was built."
command -v xcodebuild >/dev/null || fail "xcodebuild is missing; install and select full Xcode."
command -v xcrun >/dev/null || fail "xcrun is missing; install and select full Xcode."
command -v python3 >/dev/null || fail "Python 3 is required for native product verification."
xcodebuild -version
xcrun --sdk "$sdk" --show-sdk-path >/dev/null

script_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ios_root="$(cd "$script_directory/.." && pwd)"
python3 -S "$ios_root/../tools/ios-app-icons.py"
if [[ -z "$destination" ]]; then
    if [[ "$sdk" == iphoneos ]]; then destination='generic/platform=iOS'; else destination='generic/platform=iOS Simulator'; fi
fi
if [[ -z "$derived_data" ]]; then derived_data="$ios_root/build/DerivedData/$configuration/$sdk"; fi

signing_arguments=()
if [[ "$signing" == unsigned ]]; then signing_arguments=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO); fi
settings_file="$(mktemp "${TMPDIR:-/tmp}/zeeho-coui-settings.XXXXXXXX")"
trap 'rm -f "$settings_file"' EXIT
xcode_arguments=(
    -project "$ios_root/ZeehoCouiApp.xcodeproj"
    -scheme ZeehoCouiApp
    -configuration "$configuration"
    -sdk "$sdk"
    -destination "$destination"
    -derivedDataPath "$derived_data"
)
if [[ ${#signing_arguments[@]} -gt 0 ]]; then xcode_arguments+=("${signing_arguments[@]}"); fi
xcodebuild "${xcode_arguments[@]}" -showBuildSettings -json > "$settings_file"
build_arguments=("${xcode_arguments[@]}")
if [[ ${#extra_settings[@]} -gt 0 ]]; then build_arguments+=("${extra_settings[@]}"); fi
if [[ "$quiet" == true ]]; then build_arguments+=(-quiet); fi
xcodebuild "${build_arguments[@]}" build

app="$derived_data/Build/Products/$configuration-$sdk/ZeehoCouiApp.app"
[[ -d "$app" ]] || fail "xcodebuild completed without the expected app directory: $app."
[[ -f "$app/PrivacyInfo.xcprivacy" ]] || fail "The app privacy manifest was not packaged."
[[ -f "$app/vehicle-viewer/model-viewer-umd.min.js" ]] || fail "The offline 3D model-viewer directory was not packaged."
[[ -f "$app/coui_audio_market.json" ]] || fail "The bundled audio market JSON was not packaged."

# Package official AMap static SDK resource bundles when AMap SDK was fetched into ios-shell/Vendor/AMap.
if [[ -d "$ios_root/Vendor/AMap/AMapNaviKit.framework/AMap.bundle" ]]; then
    ditto "$ios_root/Vendor/AMap/AMapNaviKit.framework/AMap.bundle" "$app/AMap.bundle"
fi
if [[ -d "$ios_root/Vendor/AMap/AMapNaviKit.framework/AMapNavi.bundle" ]]; then
    ditto "$ios_root/Vendor/AMap/AMapNaviKit.framework/AMapNavi.bundle" "$app/AMapNavi.bundle"
fi
if [[ -d "$ios_root/Vendor/AMap/AMapSearchKit.framework/AMapSearch.bundle" ]]; then
    ditto "$ios_root/Vendor/AMap/AMapSearchKit.framework/AMapSearch.bundle" "$app/AMapSearch.bundle"
fi

python3 "$script_directory/verify-products.py" "$app" "$(dirname "$app")" "$settings_file" "$signing" "$sdk"
printf 'App built (%s): %s\n' "$signing" "$app"
