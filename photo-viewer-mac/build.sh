#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
project_dir="$PWD"
build_dir="$project_dir/.build"
dist_dir="$project_dir/dist"
case "$(uname -m)" in
    arm64|x86_64) target="$(uname -m)-apple-macosx14.0" ;;
    *) printf 'This build requires macOS.\n' >&2; exit 1 ;;
esac
mkdir -p "$build_dir" "$dist_dir"
export CLANG_MODULE_CACHE_PATH="$build_dir/clang-cache"
stage="$(mktemp -d "$build_dir/app.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/原片快览.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp Info.plist "$bundle/Contents/Info.plist"
cp -R Resources/PortraitLUTs "$bundle/Contents/Resources/"
xcrun swiftc -swift-version 5 -O -parse-as-library -target "$target" \
    -module-cache-path "$build_dir/swift-cache" \
    Sources/*.swift -o "$bundle/Contents/MacOS/OriginalPhotoViewer"
/usr/bin/codesign --force --sign - "$bundle"
/usr/bin/plutil -lint "$bundle/Contents/Info.plist"
/usr/bin/ditto "$bundle" "$dist_dir/原片快览.app"
/usr/bin/codesign --verify --strict "$dist_dir/原片快览.app"
printf '%s\n' "$dist_dir/原片快览.app"
