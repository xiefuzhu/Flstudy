#!/bin/sh
set -eu

version=15.2.0
cache="${DERIVED_FILE_DIR}/ripgrep-$version"
bin_dir="${TARGET_BUILD_DIR}/${EXECUTABLE_FOLDER_PATH}"
resources="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}"
mkdir -p "$cache" "$bin_dir" "$resources"

fetch() {
  target=$1
  digest=$2
  archive="ripgrep-$version-$target-apple-darwin"
  if [ ! -f "$cache/$archive/rg" ]; then
    /usr/bin/curl --fail --location --retry 3 --connect-timeout 15 --max-time 120 \
      --output "$cache/$archive.tar.gz" \
      "https://github.com/BurntSushi/ripgrep/releases/download/$version/$archive.tar.gz"
    (cd "$cache" && printf '%s  %s\n' "$digest" "$archive.tar.gz" | /usr/bin/shasum -a 256 -c -)
    /usr/bin/tar -xzf "$cache/$archive.tar.gz" -C "$cache"
  fi
}

fetch aarch64 3750b2e93f37e0c692657da574d7019a101c0084da05a790c83fd335bad973e4
fetch x86_64 af7825fcc69a2afc7a7aea55fc9af90e26421d8f20fe59df32e233c0b8a231c1
arm="$cache/ripgrep-$version-aarch64-apple-darwin"
intel="$cache/ripgrep-$version-x86_64-apple-darwin"
/usr/bin/lipo -create "$arm/rg" "$intel/rg" -output "$bin_dir/rg"
/bin/chmod 755 "$bin_dir/rg"
/bin/cp "$arm/LICENSE-MIT" "$resources/ripgrep-LICENSE-MIT"

if [ "${CODE_SIGNING_ALLOWED:-NO}" = YES ]; then
  /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$bin_dir/rg"
fi
