#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
repo_root="$PWD"
engine="$repo_root/engine"
app="$repo_root/app"
test "$(uname -s)" = Darwin || { echo 'This build requires a macOS runner.' >&2; exit 1; }
test -d "$engine/libs/hbb_common/src" || { echo 'RustDesk submodules are missing.' >&2; exit 1; }
: "${VCPKG_ROOT:?Set VCPKG_ROOT first}"
# vcpkg builds both Mac host tools and iOS libraries. A global iOS deployment
# target makes host-tool executables un-runnable; the Xcode app target sets 15.0.
unset IPHONEOS_DEPLOYMENT_TARGET

# Keep the generated Rust wire ABI on the same FRB release as the existing client.
python3 "$repo_root/ci/patch_ios_engine.py" "$engine"
# Upstream uses extended_text 13 for bridge generation on Flutter 3.22/3.24.
# Only the native wire code is used; RemoteDesk's own pubspec is unchanged.
python3 - "$engine/flutter/pubspec.yaml" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
path.write_text(path.read_text().replace('extended_text: 14.0.0', 'extended_text: 13.0.0'))
PY
command -v cargo-expand >/dev/null 2>&1 || cargo install cargo-expand --version 1.0.95 --locked
command -v flutter_rust_bridge_codegen >/dev/null 2>&1 || cargo install flutter_rust_bridge_codegen --version 1.80.1 --features uuid --locked
(
  cd "$engine/flutter"
  flutter pub get
)
(
  cd "$engine"
  cargo fetch --locked --target aarch64-apple-ios
  python3 "$repo_root/ci/patch_ios_engine.py" --ios-crates
  cargo clean --release --target aarch64-apple-ios -p system-configuration -p hwcodec
  flutter_rust_bridge_codegen --rust-input ./src/flutter_ffi.rs \
    --dart-output ./flutter/lib/generated_bridge.dart \
    --c-output ./flutter/ios/Runner/bridge_generated.h
  "$VCPKG_ROOT/vcpkg" install --triplet arm64-ios --x-install-root="$VCPKG_ROOT/installed"
  CARGO_PROFILE_RELEASE_LTO=thin CARGO_PROFILE_RELEASE_CODEGEN_UNITS=8 \
  cargo rustc --color never --locked --features flutter,hwcodec --release --target aarch64-apple-ios --lib \
    -- --print native-static-libs 2>&1 | tee "$repo_root/native-build.log"
)

mkdir -p "$app/ios/Native"
cp "$engine/target/aarch64-apple-ios/release/liblibrustdesk.a" "$app/ios/Native/"
jpeg_dir="$VCPKG_ROOT/installed/arm64-ios/lib"
if [[ -f "$jpeg_dir/libjpeg.a" ]]; then
  cp "$jpeg_dir/libjpeg.a" "$app/ios/Native/libjpeg.a"
else
  cp "$jpeg_dir/libjpeg-static.a" "$app/ios/Native/libjpeg.a"
fi
python3 "$repo_root/ci/link_engine.py" "$app" "$repo_root/native-build.log"
(
  cd "$app"
  flutter pub get
  if [[ -n "${RD_BOOTSTRAP_HOSTS:-}" ]]; then
    flutter build ipa --release --no-codesign --dart-define="RD_BOOTSTRAP_HOSTS=${RD_BOOTSTRAP_HOSTS}"
  else
    flutter build ipa --release --no-codesign
  fi
)

# --no-codesign produces an xcarchive without an embedded signature on Runner.
# Ad-hoc sign every framework and Runner.app so TrollStore, LiveContainer,
# SideStore, AltStore, and Sideloadly can all install or re-sign cleanly.
runner="$app/build/ios/archive/Runner.xcarchive/Products/Applications/Runner.app"
test -f "$runner/Runner"
python3 "$repo_root/ci/link_engine.py" "$app" --verify "$runner/Runner"
rm -rf output/Payload
mkdir -p output/Payload
ditto "$runner" output/Payload/Runner.app
chmod 755 output/Payload/Runner.app/Runner
if [[ -d output/Payload/Runner.app/Frameworks ]]; then
  for fw in output/Payload/Runner.app/Frameworks/*.framework; do
    [[ -d "$fw" ]] || continue
    fw_bin="$fw/$(basename "$fw" .framework)"
    [[ -f "$fw_bin" ]] && chmod 755 "$fw_bin"
    /usr/bin/codesign --force --sign - --timestamp=none "$fw"
  done
fi
/usr/bin/codesign --force --sign - --timestamp=none output/Payload/Runner.app
/usr/bin/codesign --verify --deep --strict output/Payload/Runner.app
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "output/Payload/Runner.app/Info.plist")
(
  cd output
  /usr/bin/zip -qry "RemoteDesk-iPad-${version}-unsigned.ipa" Payload
  shasum -a 256 *.ipa > SHA256SUMS.txt
)
python3 - "$repo_root/output" <<'PY'
import pathlib, sys, zipfile
out = pathlib.Path(sys.argv[1])
ipa = next(out.glob('*.ipa'))
with zipfile.ZipFile(ipa) as z:
    names = set(z.namelist())
    assert 'Payload/Runner.app/Info.plist' in names
    assert 'Payload/Runner.app/Runner' in names
    assert 'Payload/Runner.app/_CodeSignature/CodeResources' in names
print('Ad-hoc signed IPA packaged:', ipa.name)
PY
# Only release files are uploaded by the workflow.
cp "$repo_root/INSTALL.txt" output/INSTALL.txt
