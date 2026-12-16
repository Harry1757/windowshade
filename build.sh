#!/bin/zsh
set -euo pipefail

root="$(cd "$(dirname "$0")" && pwd)"
app="$root/dist/창 가리개.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
model_cache="$root/dist/sface-2021dec"
if [[ ! -d "$model_cache/SFace.mlmodelc" ]]; then
  model_stage="$(mktemp -d "$root/dist/.sface.XXXXXX")"
  trap 'rm -rf "$model_stage"' EXIT
  uv run --script "$root/tools/prepare-sface.py" "$model_stage"
  xcrun coremlcompiler compile "$model_stage/SFace.mlpackage" "$model_stage"
  mkdir -p "$model_cache"
  mv "$model_stage/SFace-LICENSE.txt" "$model_cache/"
  mv "$model_stage/SFace.mlmodelc" "$model_cache/"
fi
ditto "$model_cache/SFace.mlmodelc" "$app/Contents/Resources/SFace.mlmodelc"
cp "$model_cache/SFace-LICENSE.txt" "$app/Contents/Resources/"
cp "$root/Info.plist" "$app/Contents/Info.plist"
cp "$root/WindowShade.icns" "$app/Contents/Resources/WindowShade.icns"
xcrun swiftc -O -target arm64-apple-macos14.0 "$root/WindowShade.swift" -o "$app/Contents/MacOS/WindowShade"
codesign --force --sign - --entitlements "$root/WindowShade.entitlements" "$app"
ditto -c -k --keepParent "$app" "$root/dist/WindowShade.zip"
echo "$root/dist/WindowShade.zip"
