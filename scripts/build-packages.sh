#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

TARGET="${1:-}"
SUBTARGET="${2:-}"
VERSION="${3:-}"
OUT_DIR="${4:-${ROOT_DIR}/custom-packages}"

if [ -z "$TARGET" ] || [ -z "$SUBTARGET" ] || [ -z "$VERSION" ]; then
    echo "Usage: $0 <TARGET> <SUBTARGET> <VERSION> [OUT_DIR]" >&2
    exit 1
fi

log() {
    printf '[%s] %s\n' "$(date +'%T')" "$*"
}

die() {
    printf '[%s] ERROR: %s\n' "$(date +'%T')" "$*" >&2
    exit 1
}

FEEDS_CONF="${ROOT_DIR}/profiles/custom-feeds.conf"
PKGS_CONF="${ROOT_DIR}/profiles/custom-packages.conf"

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
rm -rf "${OUT_DIR:?}"/*
mkdir -p "${OUT_DIR}/keys"

read_active_lines() {
    local file="$1"
    [ -f "$file" ] || return 0
    grep -vE '^[[:space:]]*(#|$)' "$file" || true
}

FEED_LINES="$(read_active_lines "$FEEDS_CONF")"
PKG_LINES="$(read_active_lines "$PKGS_CONF")"

if [ -z "$FEED_LINES" ] || [ -z "$PKG_LINES" ]; then
    log "No active custom feeds or packages configured; skipping SDK compilation."
    exit 0
fi

BASE_URL="https://downloads.openwrt.org/releases/${VERSION}/targets/${TARGET}/${SUBTARGET}"
log "Resolving OpenWrt SDK archive from ${BASE_URL}/sha256sums..."
SDK_FILE="$(curl -fsSL --retry 3 --retry-delay 2 "${BASE_URL}/sha256sums" \
    | grep -oE 'openwrt-sdk-[^ *]+\.tar\.zst' | head -n 1 || true)"
[ -n "$SDK_FILE" ] || die "Cannot find SDK archive in ${BASE_URL}/sha256sums"

WORK_DIR="${ROOT_DIR}/sdk_${TARGET}_${SUBTARGET}"
mkdir -p "$WORK_DIR"
SDK_DIR="${WORK_DIR}/${SDK_FILE%.tar.zst}"

if [ ! -d "$SDK_DIR" ]; then
    SDK_ARCHIVE="${WORK_DIR}/${SDK_FILE}"
    log "Downloading SDK: ${BASE_URL}/${SDK_FILE}"
    curl -fsSL --retry 3 --retry-delay 2 "${BASE_URL}/${SDK_FILE}" -o "$SDK_ARCHIVE" || die "Failed to download SDK archive"
    tar --zstd -xf "$SDK_ARCHIVE" -C "$WORK_DIR"
    rm -f "$SDK_ARCHIVE"
fi

[ -d "$SDK_DIR" ] || die "Extracted SDK directory not found: ${SDK_DIR}"
cd "$SDK_DIR"

cp -f feeds.conf.default feeds.conf
CUSTOM_FEEDS=()
while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    printf '%s\n' "$line" >> feeds.conf
    read -r _feed_type feed_name _rest <<< "$line"
    [ -n "$feed_name" ] || die "Invalid feed line in ${FEEDS_CONF}: ${line}"
    CUSTOM_FEEDS+=("$feed_name")
done <<< "$FEED_LINES"

log "Updating feeds..."
./scripts/feeds update -a

for feed in "${CUSTOM_FEEDS[@]}"; do
    log "Installing feed packages from '${feed}'..."
    ./scripts/feeds install -p "$feed" -a -f
done

cat > .config <<'EOF'
CONFIG_USE_APK=y
CONFIG_ALL_KMODS=n
CONFIG_ALL_NONSHARED=n
CONFIG_ALL=n
EOF

SPECS=()
PRIMARY_PKGS=()
ALL_PKGS=()

while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    read -r -a tokens <<< "$line"
    [ "${#tokens[@]}" -ge 2 ] || die "Invalid package line in ${PKGS_CONF}: ${line}"

    spec="${tokens[0]}"
    primary_pkg="${tokens[1]}"
    SPECS+=("$spec")
    PRIMARY_PKGS+=("$primary_pkg")

    for pkg in "${tokens[@]:1}"; do
        ALL_PKGS+=("$pkg")
        printf 'CONFIG_PACKAGE_%s=m\n' "$pkg" >> .config
    done
done <<< "$PKG_LINES"

log "Running make defconfig..."
make defconfig

JOBS="$(nproc 2>/dev/null || echo 4)"
for spec in "${SPECS[@]}"; do
    feed="${spec%%:*}"
    subdir="${spec#*:}"
    if [ ! -d "package/feeds/${feed}/${subdir}" ]; then
        ls -la "package/feeds/${feed}" 2>/dev/null || true
        die "Package directory not found: package/feeds/${feed}/${subdir}"
    fi

    log "Compiling package/feeds/${feed}/${subdir}..."
    if ! make "package/feeds/${feed}/${subdir}/compile" -j"$JOBS"; then
        log "Parallel build failed for ${feed}/${subdir}, retrying with -j1 V=s for diagnostics..."
        make "package/feeds/${feed}/${subdir}/compile" -j1 V=s
    fi
done

log "Collecting compiled .apk packages into ${OUT_DIR}..."
for feed in "${CUSTOM_FEEDS[@]}"; do
    if [ -d "bin/packages" ]; then
        find "bin/packages" -path "*/${feed}/*.apk" -type f -exec cp -vf {} "$OUT_DIR/" \;
    fi
done

SEARCH_DIRS=()
[ -d "bin/targets/${TARGET}/${SUBTARGET}/packages" ] && SEARCH_DIRS+=("bin/targets/${TARGET}/${SUBTARGET}/packages")
[ -d "bin/packages" ] && SEARCH_DIRS+=("bin/packages")

if [ "${#SEARCH_DIRS[@]}" -gt 0 ]; then
    for pkg in "${ALL_PKGS[@]}"; do
        find "${SEARCH_DIRS[@]}" -type f \( -name "${pkg}-[0-9]*.apk" -o -name "${pkg}_*.apk" \) -exec cp -vf {} "$OUT_DIR/" \;
    done
fi

for pkg in "${PRIMARY_PKGS[@]}"; do
    if ! compgen -G "${OUT_DIR}/${pkg}-[0-9]*.apk" >/dev/null && ! compgen -G "${OUT_DIR}/${pkg}_*.apk" >/dev/null; then
        log "Available .apk files in SDK bin/:"
        find bin -type f -name '*.apk' || true
        die "Missing expected compiled APK for primary package: ${pkg}"
    fi
done

printf '%s\n' "${PRIMARY_PKGS[@]}" > "${OUT_DIR}/required-packages.txt"

if [ -f "public-key.pem" ]; then
    cp -vf "public-key.pem" "${OUT_DIR}/keys/sdk-public-key.pem"
fi
if [ -f "keys/local-public-key.pem" ]; then
    cp -vf "keys/local-public-key.pem" "${OUT_DIR}/keys/sdk-local-public-key.pem"
fi

log "Collected APKs:"
ls -la "$OUT_DIR"
log "Collected SDK keys:"
ls -la "${OUT_DIR}/keys"
