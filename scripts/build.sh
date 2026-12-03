#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

TARGET="${1:-}"
SUBTARGET="${2:-}"
PROFILE="${3:-}"
PACKAGES_PROFILE="${4:-}"
VERSION="${5:-}"

if [ -z "$TARGET" ] || [ -z "$SUBTARGET" ] || [ -z "$PROFILE" ] || [ -z "$PACKAGES_PROFILE" ]; then
    echo "Usage: $0 <TARGET> <SUBTARGET> <PROFILE> <PACKAGES_PROFILE> [VERSION]" >&2
    exit 1
fi

log() {
    printf '[%s] %s\n' "$(date +'%T')" "$*"
}

die() {
    printf '[%s] ERROR: %s\n' "$(date +'%T')" "$*" >&2
    exit 1
}

normalize_apk_file() {
    local apk_bin="$1"
    local apk_file="$2"
    local dir base meta tmp_adb
    [ -x "$apk_bin" ] && [ -f "$apk_file" ] || return 0
    dir="$(dirname "$apk_file")"
    base="$(basename "$apk_file")"

    meta="$("$apk_bin" adbdump --format json "$apk_file" 2>/dev/null \
        | jq -r '(.info // .packages[0] // empty) | select(.name and .version) | "\(.name)-\(.version).apk"' 2>/dev/null | head -n 1 || true)"

    if [ -z "$meta" ]; then
        tmp_adb="$(mktemp)"
        if "$apk_bin" mkndx --allow-untrusted --output "$tmp_adb" "$apk_file" >/dev/null 2>&1; then
            meta="$("$apk_bin" adbdump --format json "$tmp_adb" 2>/dev/null \
                | jq -r '(.packages[0] // empty) | select(.name and .version) | "\(.name)-\(.version).apk"' 2>/dev/null | head -n 1 || true)"
        fi
        rm -f "$tmp_adb"
    fi

    if [ -n "$meta" ] && [ "$meta" != "$base" ]; then
        log "Renaming APK to canonical name: ${base} -> ${meta}"
        mv -f "$apk_file" "${dir}/${meta}"
    fi
}

resolve_version() {
    local req="${1:-}"
    local default_major="25.12"
    if [ -z "$req" ] || [ "$req" = "latest" ]; then
        req="$default_major"
    fi

    local versions
    versions=$(curl -fsSL --retry 3 https://downloads.openwrt.org/releases/ 2>/dev/null | \
        grep -oE 'href="[0-9]+\.[0-9]+\.[0-9]+(-rc[0-9]+)?/"' | \
        sed 's/href="//;s/\///;s/"//' | sort -V || true)

    if [ -z "$versions" ]; then
        versions=$(git ls-remote --tags --refs https://github.com/openwrt/openwrt.git 2>/dev/null | awk -F'/' '{print $NF}' | sed 's/^v//' || true)
    fi

    if echo "$versions" | grep -qx "$req"; then
        echo "$req"
        return
    fi

    local matched
    local escaped_req="${req//./\\.}"
    matched=$(echo "$versions" | grep -E "^${escaped_req}\.[0-9]+" | grep -v 'rc' | sort -V | tail -n 1 || true)
    if [ -n "$matched" ]; then
        echo "$matched"
        return
    fi

    matched=$(echo "$versions" | grep -E "^${escaped_req}" | grep -v 'rc' | sort -V | tail -n 1 || true)
    if [ -n "$matched" ]; then
        echo "$matched"
        return
    fi

    echo "${req:-25.12.6}"
}

VERSION=$(resolve_version "$VERSION")
log "Using OpenWrt release: ${VERSION}"

case "$TARGET" in
    x86)
        ARCH="x86_64"
        ;;
    rockchip)
        ARCH="aarch64_generic"
        ;;
    *)
        die "Unsupported target: ${TARGET}"
        ;;
esac

WORK_DIR="${ROOT_DIR}/build_${TARGET}_${SUBTARGET}_${PROFILE}"
OUTPUT_DIR="${ROOT_DIR}/artifact"
mkdir -p "$WORK_DIR" "$OUTPUT_DIR"

IB_NAME="openwrt-imagebuilder-${VERSION}-${TARGET}-${SUBTARGET}.Linux-x86_64"
IB_DIR="${WORK_DIR}/${IB_NAME}"

if [ ! -d "$IB_DIR" ]; then
    IB_ARCHIVE="${WORK_DIR}/${IB_NAME}.tar.zst"
    IB_URL="https://downloads.openwrt.org/releases/${VERSION}/targets/${TARGET}/${SUBTARGET}/${IB_NAME}.tar.zst"
    log "Downloading ImageBuilder: ${IB_URL}"
    curl -fsSL --retry 3 --retry-delay 2 "$IB_URL" -o "$IB_ARCHIVE" || die "Failed to download ImageBuilder archive"
    tar --zstd -xf "$IB_ARCHIVE" -C "$WORK_DIR"
    rm -f "$IB_ARCHIVE"
fi

mkdir -p "${IB_DIR}/keys"
KEY_URL="https://qiusimons.github.io/OpenWrt-Add/keys/custom-feed.rsa.pub"
log "Fetching feed signing key: ${KEY_URL}"
curl -fsSL --retry 3 --retry-delay 2 "$KEY_URL" -o "${IB_DIR}/keys/custom-feed.rsa.pub" || die "Failed to download feed signing key"

FEED_URL="https://qiusimons.github.io/OpenWrt-Add/${ARCH}/packages.adb"
if ! grep -qxF "$FEED_URL" "${IB_DIR}/repositories"; then
    sed -i "1i ${FEED_URL}" "${IB_DIR}/repositories"
fi

LOCAL_PKG_DIR="${LOCAL_PKG_DIR:-${ROOT_DIR}/custom-packages}"
REQUIRED_CUSTOM_PKGS=""
if [ -d "$LOCAL_PKG_DIR" ] && compgen -G "${LOCAL_PKG_DIR}/*.apk" >/dev/null; then
    log "Injecting local custom APK packages from ${LOCAL_PKG_DIR}..."
    mkdir -p "${IB_DIR}/packages"
    cp -vf "${LOCAL_PKG_DIR}"/*.apk "${IB_DIR}/packages/"
    for local_apk in "${IB_DIR}/packages/"*.apk; do
        [ -f "$local_apk" ] && normalize_apk_file "${IB_DIR}/staging_dir/host/bin/apk" "$local_apk"
    done
    # Remove stale index files so ImageBuilder regenerates packages/packages.adb via apk mkndx
    rm -f "${IB_DIR}/packages/packages.adb" "${IB_DIR}/packages/index.json"

    if [ -d "${LOCAL_PKG_DIR}/keys" ]; then
        for pub in "${LOCAL_PKG_DIR}"/keys/*.pem "${LOCAL_PKG_DIR}"/keys/*.pub; do
            [ -f "$pub" ] && cp -vf "$pub" "${IB_DIR}/keys/"
        done
    fi

    log "Building local package index and prioritizing local APKs over remote feeds..."
    make -C "$IB_DIR" package_index
    LOCAL_FEED_PATH="${IB_DIR}/packages/packages.adb"
    if [ -f "$LOCAL_FEED_PATH" ] && ! grep -qxF "$LOCAL_FEED_PATH" "${IB_DIR}/repositories"; then
        sed -i "1i ${LOCAL_FEED_PATH}" "${IB_DIR}/repositories"
    fi

    if [ -f "${LOCAL_PKG_DIR}/required-packages.txt" ]; then
        REQUIRED_CUSTOM_PKGS="$(grep -v '^[[:space:]]*#' "${LOCAL_PKG_DIR}/required-packages.txt" | grep -v '^[[:space:]]*$' | tr '\n' ' ' || true)"
    fi
fi

OVERLAY_DIR="${WORK_DIR}/overlay"
rm -rf "$OVERLAY_DIR"
mkdir -p "$OVERLAY_DIR"

if [ -d "${ROOT_DIR}/files" ]; then
    cp -af "${ROOT_DIR}/files/." "$OVERLAY_DIR/"
fi

if [ -d "${LOCAL_PKG_DIR}/i18n" ] && compgen -G "${LOCAL_PKG_DIR}/i18n/*.lmo" >/dev/null; then
    log "Injecting compiled LuCI i18n .lmo files into firmware overlay..."
    mkdir -p "${OVERLAY_DIR}/usr/lib/lua/luci/i18n"
    cp -vf "${LOCAL_PKG_DIR}"/i18n/*.lmo "${OVERLAY_DIR}/usr/lib/lua/luci/i18n/"
    chmod 0644 "${OVERLAY_DIR}/usr/lib/lua/luci/i18n/"*.lmo
fi

if [ -d "${LOCAL_PKG_DIR}/overlay" ]; then
    log "Injecting custom overlay files from ${LOCAL_PKG_DIR}/overlay..."
    cp -af "${LOCAL_PKG_DIR}/overlay/." "$OVERLAY_DIR/"
fi

if [ -f "${LOCAL_PKG_DIR}/overlay-exec.txt" ]; then
    while IFS= read -r rel_exec || [ -n "$rel_exec" ]; do
        [ -n "$rel_exec" ] && [ -f "${OVERLAY_DIR}/${rel_exec}" ] || continue
        chmod 0755 "${OVERLAY_DIR}/${rel_exec}"
    done < "${LOCAL_PKG_DIR}/overlay-exec.txt"
fi

mkdir -p "${OVERLAY_DIR}/usr/bin"
FUCK_URL="https://raw.githubusercontent.com/QiuSimons/OpenWrt-Add/master/core/tools/clean-overlay.sh"
log "Fetching fuck utility: ${FUCK_URL}"
curl -fsSL --retry 3 --retry-delay 2 "$FUCK_URL" -o "${OVERLAY_DIR}/usr/bin/fuck" || die "Failed to download clean-overlay.sh"
chmod +x "${OVERLAY_DIR}/usr/bin/fuck"

mkdir -p "${OVERLAY_DIR}/etc/apk/keys"
cp -af "${IB_DIR}/keys/custom-feed.rsa.pub" "${OVERLAY_DIR}/etc/apk/keys/"

mkdir -p "${OVERLAY_DIR}/etc/apk/repositories.d"
echo "https://qiusimons.github.io/OpenWrt-Add/${ARCH}/packages.adb" > "${OVERLAY_DIR}/etc/apk/repositories.d/customfeeds.list"

if [ "$TARGET" = "rockchip" ]; then
    mkdir -p "${OVERLAY_DIR}/etc/apk"
    echo "aarch64_generic" >> "${OVERLAY_DIR}/etc/apk/arch"
fi

load_packages() {
    local file="$1"
    [ -f "$file" ] || die "Package profile not found: $file"
    grep -v '^[[:space:]]*#' "$file" | grep -v '^[[:space:]]*$' | tr '\n' ' '
}

PACKAGES="$(load_packages "${ROOT_DIR}/profiles/packages.common") $(load_packages "${ROOT_DIR}/profiles/${PACKAGES_PROFILE}")"
if printf '%s\n' $PACKAGES | grep -qxF "dockerd" && [ -d "${ROOT_DIR}/profiles/dockerd-nftables" ]; then
    log "Applying native nftables dockerd init/config overlay..."
    cp -af "${ROOT_DIR}/profiles/dockerd-nftables/." "$OVERLAY_DIR/"
    chmod 0755 "${OVERLAY_DIR}/etc/init.d/dockerd"
    chmod 0644 "${OVERLAY_DIR}/etc/config/dockerd"
fi
BUILD_LOG="${WORK_DIR}/build.log"
SKIPPED_PACKAGES=""
MAX_SKIP_ROUNDS=5

build_firmware() {
    local packages="$1"
    make -C "$IB_DIR" image \
        PROFILE="$PROFILE" \
        PACKAGES="$packages" \
        FILES="$OVERLAY_DIR" \
        ROOTFS_PARTSIZE="2048" 2>&1 | tee "$BUILD_LOG"
}

missing_packages_from_log() {
    local log_file="$1"
    # apk (OpenWrt 25.x): "<pkg> (no such package):"
    sed -nE 's/^[[:space:]]*([^ ]+) \(no such package\):[[:space:]]*$/\1/p' "$log_file"
    # opkg (OpenWrt 24.x and older): "opkg_install_cmd: Cannot install package <pkg>."
    sed -nE 's/.*opkg_install_cmd: Cannot install package ([^ ]+)\.$/\1/p' "$log_file"
}

log "Assembling firmware for ${PROFILE} (${VERSION})..."
skip_round=0
while :; do
    if build_firmware "$PACKAGES"; then
        break
    fi

    missing="$(missing_packages_from_log "$BUILD_LOG" | sort -u)"
    kept=""
    skipped=""
    for pkg in $PACKAGES; do
        if printf '%s\n' "$missing" | grep -qxF -- "$pkg"; then
            skipped="${skipped}${skipped:+ }${pkg}"
        else
            kept="${kept}${kept:+ }${pkg}"
        fi
    done

    if [ -z "$skipped" ]; then
        die "Firmware build failed (no unavailable package detected). See ${BUILD_LOG}"
    fi

    skip_round=$((skip_round + 1))
    if [ "$skip_round" -gt "$MAX_SKIP_ROUNDS" ]; then
        die "Too many unavailable packages; last skipped: ${skipped}. See ${BUILD_LOG}"
    fi

    log "WARNING: Package(s) not available in repositories, skipping: ${skipped}"
    SKIPPED_PACKAGES="${SKIPPED_PACKAGES}${SKIPPED_PACKAGES:+ }${skipped}"
    PACKAGES="$kept"
done

if [ -n "$SKIPPED_PACKAGES" ]; then
    log "WARNING: Firmware built without unavailable package(s): ${SKIPPED_PACKAGES}"
fi

if [ -n "$REQUIRED_CUSTOM_PKGS" ] && [ -n "$SKIPPED_PACKAGES" ]; then
    for req_pkg in $REQUIRED_CUSTOM_PKGS; do
        if printf '%s\n' $SKIPPED_PACKAGES | grep -qxF -- "$req_pkg"; then
            die "Required custom package was skipped during image build: ${req_pkg}. See ${BUILD_LOG}"
        fi
    done
fi

IB_BIN_DIR="${IB_DIR}/bin/targets/${TARGET}/${SUBTARGET}"
[ -d "$IB_BIN_DIR" ] || die "Output directory not found: $IB_BIN_DIR"

DATE_STR=$(date +%Y-%m-%d)
PLATFORM_LABEL=$(echo "$PROFILE" | sed 's/^friendlyarm_nanopi-/nanopi-/; s/^generic$/x86-64/')

MATCH_PATTERN="*sysupgrade.img.gz"
if [ "$TARGET" = "x86" ]; then
    MATCH_PATTERN="*combined-efi.img.gz"
fi

find "$IB_BIN_DIR" -type f -name "$MATCH_PATTERN" | while read -r img; do
    fname=$(basename "$img")
    clean_suffix=$(echo "$fname" | sed -E "s/^openwrt-.*-${TARGET}-${SUBTARGET}-${PROFILE}-//")
    out_name="YAOF-${PLATFORM_LABEL}-${VERSION}-${DATE_STR}-${clean_suffix}"
    cp -f "$img" "${OUTPUT_DIR}/${out_name}"
    log "Saved: ${out_name}"
done

log "Build completed successfully for ${PROFILE}."
