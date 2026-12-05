#!/usr/bin/env bash
# Called by the app target. Pass --fetch-only <cache> to prepare or verify the package without Xcode.
set -euo pipefail
revision=b4e4b30b41a4ed5ea75f9764faf9ecf233abc7d6
name=DepthAnythingV3Mono
url="https://huggingface.co/sdkv2/DepthAnythingV3Mono-CoreML/resolve/$revision/$name.mlpackage"
if [[ ${1:-} == --fetch-only ]]; then
  cache=${2:?Pass a model cache directory}
else
  cache="$BUILD_DIR/StereoShiftDepthModels"
fi
mkdir -p "$cache/$revision"
package="$cache/$revision/$name.mlpackage"
mkdir -p "$package/Data/com.apple.CoreML/weights"
stage=$(mktemp -d "$cache/$revision/stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT

fetch_file() {
  local path=$1 expected=$2
  if [[ -f "$package/$path" ]] && [[ $(shasum -a 256 < "$package/$path" | cut -d' ' -f1) == "$expected" ]]; then
    return
  fi
  echo "Downloading $name/$path"
  curl --fail --location --silent --show-error --retry 3 --connect-timeout 30 "$url/$path" -o "$stage/download"
  echo "$expected  $stage/download" | shasum -a 256 -c - >/dev/null
  mv -f "$stage/download" "$package/$path"
}
fetch_file Manifest.json e989933bd32fcb7b46e11642000ade454269f5f64597f1a689db7f86431e99fb
fetch_file Data/com.apple.CoreML/model.mlmodel 646be564e8cc2390092445ee56cd3be3a372bcf3c4b66dbb76da793f1558409e
fetch_file Data/com.apple.CoreML/weights/weight.bin 81e54c69cb206ef53ce9aa8665917bc39baed7ebf76f9280c7fd07b9a411c9e9
[[ ${1:-} != --fetch-only ]] || exit 0

mkdir -p "$stage/compiled"
xcrun coremlcompiler compile "$package" "$stage/compiled"
out="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH"
mkdir -p "$out"
ditto "$stage/compiled/$name.mlmodelc" "$out/$name.mlmodelc"
