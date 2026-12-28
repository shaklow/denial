#!/usr/bin/env bash
set -euo pipefail

ROOT="${GITHUB_WORKSPACE:?GITHUB_WORKSPACE is required}"
SHA="${GITHUB_SHA:?GITHUB_SHA is required}"
BASE="/tmp/denial-build"
ARTIFACTS="$ROOT/artifacts"
REPO="https://packages.denialwm.org/arch/aarch64"

mkdir -p \
  "$BASE/base-denial" "$BASE/base-pm" \
  "$BASE/payload-denial" "$BASE/payload-pm" \
  "$BASE/makepkg/sources" "$BASE/packages" "$ARTIFACTS"

db="$BASE/denial.db.tar.zst"
curl -fsSL "$REPO/denial.db.tar.zst" -o "$db"

read_package_entry() {
  local wanted="$1" member desc name
  while IFS= read -r member; do
    desc="$(bsdtar -xOf "$db" "$member")"
    name="$(awk '/^%NAME%$/{getline; print; exit}' <<<"$desc")"
    if [[ "$name" == "$wanted" ]]; then
      awk '/^%FILENAME%$/{getline; print; exit}' <<<"$desc"
      awk '/^%VERSION%$/{getline; print; exit}' <<<"$desc"
      return 0
    fi
  done < <(bsdtar -tf "$db" | grep '/desc$')
  return 1
}

mapfile -t denial_entry < <(read_package_entry denial)
mapfile -t pm_entry < <(read_package_entry denial-plugin-manager)
((${#denial_entry[@]} == 2)) || {
  printf 'could not resolve the latest denial package from %s\n' "$REPO" >&2
  exit 1
}
((${#pm_entry[@]} == 2)) || {
  printf 'could not resolve the latest denial-plugin-manager package from %s\n' "$REPO" >&2
  exit 1
}
denial_file="${denial_entry[0]}"
denial_repo_version="${denial_entry[1]}"
pm_file="${pm_entry[0]}"
pm_repo_version="${pm_entry[1]}"
base_version="${denial_repo_version%-*}"
VERSION="${base_version}.1.g${SHA:0:8}"
printf 'Latest repository packages: denial %s (%s), denial-plugin-manager %s\n' \
  "$denial_repo_version" "$denial_file" "$pm_repo_version"

base_marker="$BASE/base-packages"
if [[ ! -f "$base_marker" || "$(cat -- "$base_marker")" != "$denial_repo_version/$pm_repo_version" ]]; then
  rm -rf -- "$BASE/base-denial" "$BASE/base-pm"
  mkdir -p "$BASE/base-denial" "$BASE/base-pm"
  curl -fsSL "$REPO/$denial_file" -o "$BASE/denial-base.pkg.tar.zst"
  bsdtar -xf "$BASE/denial-base.pkg.tar.zst" -C "$BASE/base-denial"
  curl -fsSL "$REPO/$pm_file" -o "$BASE/pm-base.pkg.tar.zst"
  bsdtar -xf "$BASE/pm-base.pkg.tar.zst" -C "$BASE/base-pm"
  printf '%s/%s\n' "$denial_repo_version" "$pm_repo_version" > "$base_marker"
fi
chmod -R u+w "$BASE/base-denial" "$BASE/base-pm"

kit="$BASE/base-pm/usr/lib/denial/plugin-build-kit"
rm -rf "$kit/flutter/bin/cache/dart-sdk"
ln -s "$BASE/base-pm/usr/lib/denial/dart-sdk" \
  "$kit/flutter/bin/cache/dart-sdk"
rm -rf "$kit/engine/out/denial_linux_arm64_release/dart-sdk"
ln -s "$BASE/base-pm/usr/lib/denial/dart-sdk" \
  "$kit/engine/out/denial_linux_arm64_release/dart-sdk"
flutter="$kit/flutter/bin/flutter"

echo "Building aarch64 deniald..."
cd "$ROOT/compositor"
CARGO_TARGET_DIR="$BASE/cargo-target" \
CARGO_PROFILE_RELEASE_LTO=false \
CARGO_PROFILE_RELEASE_CODEGEN_UNITS=8 \
  cargo build --locked --release --features flutter \
    --bin deniald --jobs "$(nproc)"

echo "Building aarch64 shell bundle..."
cd "$ROOT/dart_shell"
"$flutter" pub get --enforce-lockfile
rm -rf "$BASE/shell-assembly"
mkdir -p "$BASE/shell-assembly"
"$flutter" assemble \
  --suppress-analytics \
  --resource-pool-size="$(nproc)" \
  --output="$BASE/shell-assembly" \
  -dTargetFile=lib/main.dart \
  -dBuildMode=release \
  -dTargetPlatform=linux-arm64 \
  -dDartObfuscation=false \
  -dTrackWidgetCreation=true \
  -dTreeShakeIcons=true \
  release_bundle_linux-arm64_assets

echo "Assembling package payloads..."
payload_denial="$BASE/payload-denial"
payload_pm="$BASE/payload-pm"
cp -a "$BASE/base-denial/." "$payload_denial/"
cp -a "$BASE/base-pm/." "$payload_pm/"
for payload in "$payload_denial" "$payload_pm"; do
  rm -f "$payload/.PKGINFO" "$payload/.BUILDINFO" \
    "$payload/.MTREE" "$payload/.INSTALL"
  rm -rf "$payload/.CHANGELOG"
done

install -m755 "$BASE/cargo-target/release/deniald" \
  "$payload_denial/usr/bin/deniald"
rm -rf "$payload_denial/usr/lib/denial/flutter/data/flutter_assets"
cp -a "$BASE/shell-assembly/flutter_assets" \
  "$payload_denial/usr/lib/denial/flutter/data/flutter_assets"
chmod -R u=rwX,go=rX \
  "$payload_denial/usr/lib/denial/flutter/data/flutter_assets"
install -m755 "$BASE/shell-assembly/lib/libapp.so" \
  "$payload_denial/usr/lib/denial/flutter/lib/libapp.so"

python3 - "$ROOT" "$payload_pm/usr/lib/denial/plugin-build-kit" <<'PY'
import hashlib
import json
import os
import pathlib
import shutil
import sys

repo = pathlib.Path(sys.argv[1])
kit = pathlib.Path(sys.argv[2])
manifest_path = kit / "kit.json"
manifest = json.loads(manifest_path.read_text())
prefixes = (
    "runtime/packages/denial_flutter_sdk/",
    "runtime/plugins/denial_desktop/",
    "runtime/protocol/generated/dart/",
)
for rel in list(manifest["files"]):
    if not rel.startswith(prefixes):
        continue
    source = repo / rel[len("runtime/"):]
    if not source.is_file():
        continue
    destination = kit / rel
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source, destination)
    os.chmod(destination, 0o644)
    manifest["files"][rel] = hashlib.sha256(destination.read_bytes()).hexdigest()
manifest_path.write_text(
    json.dumps(manifest, separators=(",", ":"), sort_keys=True)
)
PY

echo "Building Arch packages..."
export DENIAL_PACKAGE_VERSION="$VERSION"
export DENIAL_PACKAGE_RELEASE=1
export DENIAL_PACKAGE_SOURCE_ROOT="$ROOT"
export PKGDEST="$BASE/packages"
export BUILDDIR="$BASE/makepkg"
export SRCDEST="$BASE/makepkg/sources"
export PACKAGER="Denial Actions <doctor.logix@gmail.com>"
export PKGEXT='.pkg.tar.zst'

DENIAL_PACKAGE_PAYLOAD_ROOT="$payload_denial" makepkg \
  --dir "$ROOT/packaging/arch" \
  --force --cleanbuild --clean --nodeps --noconfirm
DENIAL_PACKAGE_PAYLOAD_ROOT="$payload_pm" makepkg \
  --dir "$ROOT/packaging/arch/plugin-manager" \
  --force --cleanbuild --clean --nodeps --noconfirm

cp "$BASE"/packages/*.pkg.tar.zst "$ARTIFACTS/"
(cd "$BASE/packages" && sha256sum *.pkg.tar.zst) \
  > "$ARTIFACTS/SHA256SUMS"
denial_pkg="$BASE/packages/denial-${VERSION}-1-aarch64.pkg.tar.zst"
pm_pkg="$BASE/packages/denial-plugin-manager-${VERSION}-1-aarch64.pkg.tar.zst"
bsdtar -xOf "$denial_pkg" .PKGINFO | grep -F "pkgver = $VERSION-1"
bsdtar -xOf "$pm_pkg" .PKGINFO | grep -F "depend = denial=$VERSION-1"
cat "$ARTIFACTS/SHA256SUMS"
