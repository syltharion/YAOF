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

case "$TARGET" in
    x86)
        ARCH="x86_64"
        GOARCH="amd64"
        ;;
    rockchip)
        ARCH="aarch64_generic"
        GOARCH="arm64"
        ;;
    *)
        die "Unsupported target: ${TARGET}"
        ;;
esac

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
RELEASE_PKGS=()
CUSTOM_SRC_DIR="${SDK_DIR}/custom-src"
HAS_LOCAL_CUSTOM_FEED=0
rm -rf "$CUSTOM_SRC_DIR"

while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    read -r -a ftokens <<< "$line"
    feed_type="${ftokens[0]}"

    case "$feed_type" in
        src-git|src-git-full|src-link)
            feed_name="${ftokens[1]:-}"
            [ -n "$feed_name" ] || die "Invalid feed line in ${FEEDS_CONF}: ${line}"
            printf '%s\n' "$line" >> feeds.conf
            CUSTOM_FEEDS+=("$feed_name")
            ;;
        pkg-git)
            [ "${#ftokens[@]}" -ge 3 ] || die "Invalid pkg-git line in ${FEEDS_CONF}: ${line}"
            pkg_dir="${ftokens[1]}"
            url="${ftokens[2]}"
            ref="${ftokens[3]:-}"
            dest="${CUSTOM_SRC_DIR}/${pkg_dir}"
            mkdir -p "$CUSTOM_SRC_DIR"
            rm -rf "$dest"

            log "Fetching pkg-git '${pkg_dir}' from ${url}${ref:+ (${ref})}..."
            if [ -z "$ref" ]; then
                git clone --depth=1 "$url" "$dest"
            elif [[ "$ref" =~ ^[0-9a-fA-F]{40}$ ]]; then
                git clone "$url" "$dest"
                git -C "$dest" checkout "$ref"
            else
                git clone --depth=1 --branch "$ref" "$url" "$dest"
            fi
            HAS_LOCAL_CUSTOM_FEED=1
            ;;
        pkg-sparse)
            [ "${#ftokens[@]}" -ge 5 ] || die "Invalid pkg-sparse line in ${FEEDS_CONF}: ${line}"
            pkg_dir="${ftokens[1]}"
            url="${ftokens[2]}"
            branch="${ftokens[3]}"
            subdir="${ftokens[4]}"
            commit="${ftokens[5]:-}"
            dest="${CUSTOM_SRC_DIR}/${pkg_dir}"
            mkdir -p "$CUSTOM_SRC_DIR"

            tmp_sparse="$(mktemp -d)"
            if [ -n "$commit" ]; then
                log "Sparse-cloning '${subdir}' as '${pkg_dir}' from ${url} (${branch}@${commit})..."
                git init -q "$tmp_sparse"
                git -C "$tmp_sparse" remote add origin "$url"
                git -C "$tmp_sparse" sparse-checkout set "$subdir"
                git -C "$tmp_sparse" fetch --depth=1 --filter=blob:none origin "$commit"
                git -C "$tmp_sparse" checkout --detach FETCH_HEAD
            else
                log "Sparse-cloning '${subdir}' as '${pkg_dir}' from ${url} (${branch})..."
                git clone --depth=1 --filter=blob:none --sparse --branch "$branch" "$url" "$tmp_sparse"
                git -C "$tmp_sparse" sparse-checkout set "$subdir"
            fi
            [ -d "${tmp_sparse}/${subdir}" ] || {
                rm -rf "$tmp_sparse"
                die "Sparse subdir not found: ${subdir} in ${url} (${branch}${commit:+@${commit}})"
            }
            rm -rf "$dest"
            mv "${tmp_sparse}/${subdir}" "$dest"
            rm -rf "$tmp_sparse"
            HAS_LOCAL_CUSTOM_FEED=1
            ;;
        apk-release)
            [ "${#ftokens[@]}" -ge 5 ] || die "Invalid apk-release line in ${FEEDS_CONF}: ${line}"
            repo="${ftokens[1]}"
            tag="${ftokens[2]}"
            rpkg="${ftokens[3]}"
            asset_regex="${ftokens[4]//\{ARCH\}/${ARCH}}"

            if [ "$tag" = "latest" ]; then
                tag="$(curl -fsSI --retry 3 --retry-delay 2 "https://github.com/${repo}/releases/latest" \
                    | grep -i '^location:' | head -n 1 | tr -d '\r' | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
                [ -n "$tag" ] || die "Failed to resolve latest release tag for ${repo}"
            fi

            assets="$(curl -fsSL --retry 3 --retry-delay 2 "https://github.com/${repo}/releases/expanded_assets/${tag}" \
                | grep -oE "href=\"/${repo}/releases/download/[^\"]+\.apk\"" \
                | sed -E 's|.*/([^/]+)"$|\1|' | sort -u || true)"
            [ -n "$assets" ] || die "No .apk assets found in ${repo} release ${tag}"

            matched_asset="$(printf '%s\n' "$assets" | grep -E "$asset_regex" | head -n 1 || true)"
            if [ -z "$matched_asset" ]; then
                log "Available .apk assets in ${repo} (${tag}):"
                printf '%s\n' "$assets" >&2
                die "No .apk asset matching '${asset_regex}' in ${repo} (${tag})"
            fi

            apk_url="https://github.com/${repo}/releases/download/${tag}/${matched_asset}"
            log "Downloading prebuilt release APK (${rpkg}): ${apk_url}"
            curl -fsSL --retry 3 --retry-delay 2 "$apk_url" -o "${OUT_DIR}/${matched_asset}" \
                || die "Failed to download ${apk_url}"
            normalize_apk_file "${SDK_DIR}/staging_dir/host/bin/apk" "${OUT_DIR}/${matched_asset}"
            RELEASE_PKGS+=("$rpkg")
            ;;
        apk-url)
            [ "${#ftokens[@]}" -ge 3 ] || die "Invalid apk-url line in ${FEEDS_CONF}: ${line}"
            rpkg="${ftokens[1]}"
            apk_url="${ftokens[2]//\{ARCH\}/${ARCH}}"
            apk_base="$(basename "${apk_url%%\?*}")"
            [ -n "$apk_base" ] || die "Invalid apk-url filename in ${FEEDS_CONF}: ${line}"

            log "Downloading direct prebuilt APK (${rpkg}): ${apk_url}"
            curl -fsSL --retry 3 --retry-delay 2 "$apk_url" -o "${OUT_DIR}/${apk_base}" \
                || die "Failed to download ${apk_url}"
            normalize_apk_file "${SDK_DIR}/staging_dir/host/bin/apk" "${OUT_DIR}/${apk_base}"
            RELEASE_PKGS+=("$rpkg")
            ;;
        apk-tarball)
            [ "${#ftokens[@]}" -ge 5 ] || die "Invalid apk-tarball line in ${FEEDS_CONF}: ${line}"
            repo="${ftokens[1]}"
            tag="${ftokens[2]}"
            asset_regex="${ftokens[3]//\{ARCH\}/${ARCH}}"

            if [ "$tag" = "latest" ]; then
                tag="$(curl -fsSI --retry 3 --retry-delay 2 "https://github.com/${repo}/releases/latest" \
                    | grep -i '^location:' | head -n 1 | tr -d '\r' | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
                [ -n "$tag" ] || die "Failed to resolve latest release tag for ${repo}"
            fi

            assets="$(curl -fsSL --retry 3 --retry-delay 2 "https://github.com/${repo}/releases/expanded_assets/${tag}" \
                | grep -oE "href=\"/${repo}/releases/download/[^\"]+\"" \
                | sed -E 's|.*/([^/]+)"$|\1|' | sort -u || true)"
            [ -n "$assets" ] || die "No release assets found in ${repo} release ${tag}"

            matched_asset="$(printf '%s\n' "$assets" | grep -E "$asset_regex" | head -n 1 || true)"
            if [ -z "$matched_asset" ]; then
                log "Available assets in ${repo} (${tag}):"
                printf '%s\n' "$assets" >&2
                die "No asset matching '${asset_regex}' in ${repo} (${tag})"
            fi

            tar_url="https://github.com/${repo}/releases/download/${tag}/${matched_asset}"
            log "Downloading prebuilt APK tarball: ${tar_url}"
            tmp_tar_dir="$(mktemp -d)"
            curl -fsSL --retry 3 --retry-delay 2 "$tar_url" -o "${tmp_tar_dir}/${matched_asset}" \
                || { rm -rf "$tmp_tar_dir"; die "Failed to download ${tar_url}"; }
            tar -xf "${tmp_tar_dir}/${matched_asset}" -C "$tmp_tar_dir"

            extracted_count=0
            while IFS= read -r extracted_apk; do
                dest_apk="${OUT_DIR}/$(basename "$extracted_apk")"
                cp -vf "$extracted_apk" "$dest_apk"
                normalize_apk_file "${SDK_DIR}/staging_dir/host/bin/apk" "$dest_apk"
                extracted_count=$((extracted_count + 1))
            done < <(find "$tmp_tar_dir" -type f -name '*.apk')
            rm -rf "$tmp_tar_dir"

            [ "$extracted_count" -gt 0 ] || die "No .apk files found inside ${tar_url}"

            for rpkg in "${ftokens[@]:4}"; do
                RELEASE_PKGS+=("$rpkg")
            done
            ;;
        bin-tarball)
            [ "${#ftokens[@]}" -ge 6 ] || die "Invalid bin-tarball line in ${FEEDS_CONF}: ${line}"
            repo="${ftokens[1]}"
            tag="${ftokens[2]}"
            asset_regex="${ftokens[3]//\{ARCH\}/${ARCH}}"
            asset_regex="${asset_regex//\{GOARCH\}/${GOARCH}}"
            tar_member="${ftokens[4]}"
            dest_path="${ftokens[5]}"

            if [ "$tag" = "latest" ]; then
                tag="$(curl -fsSI --retry 3 --retry-delay 2 "https://github.com/${repo}/releases/latest" \
                    | grep -i '^location:' | head -n 1 | tr -d '\r' | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
                [ -n "$tag" ] || die "Failed to resolve latest release tag for ${repo}"
            fi

            assets="$(curl -fsSL --retry 3 --retry-delay 2 "https://github.com/${repo}/releases/expanded_assets/${tag}" \
                | grep -oE "href=\"/${repo}/releases/download/[^\"]+\"" \
                | sed -E 's|.*/([^/]+)"$|\1|' | sort -u || true)"
            [ -n "$assets" ] || die "No release assets found in ${repo} release ${tag}"

            matched_asset="$(printf '%s\n' "$assets" | grep -E "$asset_regex" | head -n 1 || true)"
            if [ -z "$matched_asset" ]; then
                log "Available assets in ${repo} (${tag}):"
                printf '%s\n' "$assets" >&2
                die "No asset matching '${asset_regex}' in ${repo} (${tag})"
            fi

            tar_url="https://github.com/${repo}/releases/download/${tag}/${matched_asset}"
            log "Downloading prebuilt binary tarball: ${tar_url}"
            tmp_tar_dir="$(mktemp -d)"
            curl -fsSL --retry 3 --retry-delay 2 "$tar_url" -o "${tmp_tar_dir}/${matched_asset}" \
                || { rm -rf "$tmp_tar_dir"; die "Failed to download ${tar_url}"; }
            tar -xf "${tmp_tar_dir}/${matched_asset}" -C "$tmp_tar_dir"

            if [ ! -f "${tmp_tar_dir}/${tar_member}" ]; then
                rm -rf "$tmp_tar_dir"
                die "Expected archive member not found: ${tar_member} in ${tar_url}"
            fi

            dest_file="${OUT_DIR}/overlay/${dest_path#/}"
            mkdir -p "$(dirname "$dest_file")"
            cp -vf "${tmp_tar_dir}/${tar_member}" "$dest_file"
            chmod 0755 "$dest_file"
            rm -rf "$tmp_tar_dir"
            [ -s "$dest_file" ] || die "Extracted binary is empty or missing: ${dest_file}"
            printf '%s\n' "${dest_path#/}" >> "${OUT_DIR}/overlay-exec.txt"
            ;;
        *)
            die "Unsupported feed type in ${FEEDS_CONF}: ${line}"
            ;;
    esac
done <<< "$FEED_LINES"

if [ "$HAS_LOCAL_CUSTOM_FEED" -eq 1 ]; then
    for mk in "${CUSTOM_SRC_DIR}"/*/Makefile; do
        [ -f "$mk" ] || continue
        sed -i -E 's|^include[[:space:]]+\.\./\.\./luci\.mk|include $(TOPDIR)/feeds/luci/luci.mk|' "$mk"
    done
    printf 'src-link custom %s\n' "$CUSTOM_SRC_DIR" >> feeds.conf
    CUSTOM_FEEDS+=("custom")
fi

log "Updating feeds..."
./scripts/feeds update -a

NORMALIZED_PO=0
for feed in "${CUSTOM_FEEDS[@]}"; do
    [ -e "feeds/${feed}" ] || continue
    while IFS= read -r po_dir; do
        parent_dir="$(dirname "$po_dir")"
        if [ ! -e "${parent_dir}/zh_Hans" ]; then
            log "Normalizing legacy translation dir: ${po_dir} -> ${parent_dir}/zh_Hans"
            ln -s zh-cn "${parent_dir}/zh_Hans"
            NORMALIZED_PO=1
        fi
    done < <(find -L "feeds/${feed}" -type d -path '*/po/zh-cn')
done
if [ "$NORMALIZED_PO" -eq 1 ]; then
    log "Refreshing feed index after normalizing legacy po/zh-cn directories..."
    ./scripts/feeds update -i
fi

log "Installing luci-base (for LuCI i18n Kconfig symbols)..."
./scripts/feeds install luci-base

for feed in "${CUSTOM_FEEDS[@]}"; do
    log "Installing feed packages from '${feed}'..."
    ./scripts/feeds install -p "$feed" -a -f
done

cat > .config <<'EOF'
CONFIG_USE_APK=y
# CONFIG_ALL_KMODS is not set
# CONFIG_ALL_NONSHARED is not set
# CONFIG_ALL is not set
CONFIG_PACKAGE_luci-base=y
CONFIG_LUCI_LANG_zh_Hans=y
CONFIG_LUCI_LANG_zh-cn=y
EOF

SPECS=()
ALL_PKGS=()

while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    read -r -a tokens <<< "$line"
    [ "${#tokens[@]}" -ge 2 ] || die "Invalid package line in ${PKGS_CONF}: ${line}"

    spec="${tokens[0]}"
    SPECS+=("$spec")

    for pkg in "${tokens[@]:1}"; do
        ALL_PKGS+=("$pkg")
        printf 'CONFIG_PACKAGE_%s=m\n' "$pkg" >> .config
    done
done <<< "$PKG_LINES"

log "Running make defconfig..."
make defconfig

log "Resolved Kconfig entries:"
grep -E '^(# )?CONFIG_ALL(_KMODS|_NONSHARED)?[= ]' .config || true
grep -E '^CONFIG_LUCI_LANG_zh' .config || true
for pkg in "${ALL_PKGS[@]}"; do
    grep -E "^(# )?CONFIG_PACKAGE_${pkg}[= ]" .config || log "WARNING: CONFIG_PACKAGE_${pkg} not found in .config"
done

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

I18N_SRC_DIR="${ROOT_DIR}/profiles/i18n"
if [ -d "$I18N_SRC_DIR" ] && compgen -G "${I18N_SRC_DIR}/*.po" >/dev/null; then
    PO2LMO_BIN=""
    for candidate in \
        "${SDK_DIR}/staging_dir/hostpkg/bin/po2lmo" \
        "${SDK_DIR}/staging_dir/host/bin/po2lmo"; do
        if [ -x "$candidate" ]; then
            PO2LMO_BIN="$candidate"
            break
        fi
    done
    if [ -z "$PO2LMO_BIN" ]; then
        PO2LMO_BIN="$(find "${SDK_DIR}/staging_dir" -type f -name po2lmo -perm -111 2>/dev/null | head -n 1 || true)"
    fi
    if [ -z "$PO2LMO_BIN" ]; then
        log "po2lmo not yet built; compiling luci-base host tool..."
        make package/feeds/luci/luci-base/host/compile -j"$JOBS"
        PO2LMO_BIN="$(find "${SDK_DIR}/staging_dir" -type f -name po2lmo -perm -111 2>/dev/null | head -n 1 || true)"
    fi
    [ -n "$PO2LMO_BIN" ] && [ -x "$PO2LMO_BIN" ] || die "po2lmo binary not found in SDK staging_dir"

    mkdir -p "${OUT_DIR}/i18n"
    for po_file in "${I18N_SRC_DIR}"/*.po; do
        [ -f "$po_file" ] || continue
        po_base="$(basename "$po_file" .po)"
        lmo_out="${OUT_DIR}/i18n/${po_base}.lmo"
        log "Compiling LuCI translation: ${po_base}.po -> ${po_base}.lmo"
        "$PO2LMO_BIN" "$po_file" "$lmo_out"
        [ -s "$lmo_out" ] || die "Compiled .lmo file is empty or missing: ${lmo_out}"
    done
fi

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

REQUIRED_PKGS=()
[ "${#ALL_PKGS[@]}" -gt 0 ] && REQUIRED_PKGS+=("${ALL_PKGS[@]}")
[ "${#RELEASE_PKGS[@]}" -gt 0 ] && REQUIRED_PKGS+=("${RELEASE_PKGS[@]}")

for pkg in "${REQUIRED_PKGS[@]}"; do
    if ! compgen -G "${OUT_DIR}/${pkg}-[0-9]*.apk" >/dev/null && ! compgen -G "${OUT_DIR}/${pkg}_*.apk" >/dev/null; then
        log "Available .apk files in SDK bin/:"
        find bin -type f -name '*.apk' || true
        die "Missing expected compiled APK for configured package: ${pkg}"
    fi
done

printf '%s\n' "${REQUIRED_PKGS[@]}" > "${OUT_DIR}/required-packages.txt"

if [ -f "public-key.pem" ]; then
    cp -vf "public-key.pem" "${OUT_DIR}/keys/sdk-public-key.pem"
fi
if [ -f "keys/local-public-key.pem" ]; then
    cp -vf "keys/local-public-key.pem" "${OUT_DIR}/keys/sdk-local-public-key.pem"
fi

log "Collected APKs:"
ls -la "$OUT_DIR"
if [ -d "${OUT_DIR}/i18n" ]; then
    log "Collected i18n LMO files:"
    ls -la "${OUT_DIR}/i18n"
fi
if [ -d "${OUT_DIR}/overlay" ]; then
    log "Collected custom overlay files:"
    find "${OUT_DIR}/overlay" -type f -exec ls -lh {} +
fi
log "Collected SDK keys:"
ls -la "${OUT_DIR}/keys"
