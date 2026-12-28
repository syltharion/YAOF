#!/usr/bin/env bash
# Custom extension hooks sourced by scripts/build.sh.
# Keeps all personal feeds, package overrides, and overlays isolated under custom/
# so upstream YAOF updates merge cleanly with near-zero conflicts.

CUSTOM_DIR="${ROOT_DIR}/custom"
CUSTOM_FEED_BASE_URL="${CUSTOM_FEED_BASE_URL:-https://syltharion.github.io/openwrt-feed}"
CUSTOM_FEED_KEY_NAME="openwrt-feed.pem"
CUSTOM_IMAGE_SUFFIX="${CUSTOM_IMAGE_SUFFIX:-}"

_custom_is_truthy() {
    case "${1:-}" in
        1|[Tt][Rr][Uu][Ee]|[Yy][Ee][Ss]|[Oo][Nn])
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

if _custom_is_truthy "${INCLUDE_DOCKER:-false}"; then
    CUSTOM_DOCKER_ENABLED=1
else
    CUSTOM_DOCKER_ENABLED=0
fi

# 按平台与功能开关分配默认 rootfs 大小（支持通过环境变量 ROOTFS_PARTSIZE 覆盖）：
# 启用 Docker、X86 或 R5C（eMMC + Samba4）默认 2048MB，其余 ARM 设备默认 1024MB 以加快刷写/升级。
if [ -z "${ROOTFS_PARTSIZE:-}" ]; then
    if [ "$CUSTOM_DOCKER_ENABLED" -eq 1 ]; then
        ROOTFS_PARTSIZE="2048"
    else
        case "${TARGET:-}:${PROFILE:-}" in
            x86:*|*:friendlyarm_nanopi-r5c)
                ROOTFS_PARTSIZE="2048"
                ;;
            *)
                ROOTFS_PARTSIZE="1024"
                ;;
        esac
    fi
fi
REQUIRED_CUSTOM_PKGS=""

_custom_read_packages() {
    local file="$1"
    [ -f "$file" ] || return 0
    grep -vE '^[[:space:]]*(#|$)' "$file" || true
}

_custom_apply_package_file() {
    local file="$1"
    local is_required="${2:-0}"
    [ -f "$file" ] || return 0

    local entry target kept pkg found
    while IFS= read -r entry || [ -n "$entry" ]; do
        entry="$(printf '%s' "$entry" | xargs)"
        [ -n "$entry" ] || continue

        if [[ "$entry" == -* ]]; then
            target="${entry#-}"
            kept=""
            found=0
            for pkg in $PACKAGES; do
                if [ "$pkg" = "$target" ]; then
                    found=1
                else
                    kept="${kept}${kept:+ }${pkg}"
                fi
            done
            PACKAGES="$kept"

            local req_kept="" req_pkg
            for req_pkg in $REQUIRED_CUSTOM_PKGS; do
                [ "$req_pkg" = "$target" ] && continue
                req_kept="${req_kept}${req_kept:+ }${req_pkg}"
            done
            REQUIRED_CUSTOM_PKGS="$req_kept"

            if [ "$found" -eq 0 ] && ! printf '%s\n' $PACKAGES | grep -qxF -- "$entry"; then
                PACKAGES="${PACKAGES}${PACKAGES:+ }${entry}"
            fi
        else
            # If upstream excluded this package via -pkg, drop the exclusion first
            kept=""
            for pkg in $PACKAGES; do
                [ "$pkg" = "-${entry}" ] && continue
                kept="${kept}${kept:+ }${pkg}"
            done
            PACKAGES="$kept"

            if ! printf '%s\n' $PACKAGES | grep -qxF -- "$entry"; then
                PACKAGES="${PACKAGES}${PACKAGES:+ }${entry}"
            fi
            if [ "$is_required" -eq 1 ]; then
                REQUIRED_CUSTOM_PKGS="${REQUIRED_CUSTOM_PKGS}${REQUIRED_CUSTOM_PKGS:+ }${entry}"
            fi
        fi
    done < <(_custom_read_packages "$file")
}

custom_prepare_build() {
    if [ -n "$CUSTOM_FEED_BASE_URL" ]; then
        local key_url="${CUSTOM_FEED_BASE_URL}/keys/${CUSTOM_FEED_KEY_NAME}"
        local feed_url="${CUSTOM_FEED_BASE_URL}/${ARCH}/packages.adb"

        log "Fetching custom feed signing key: ${key_url}"
        curl -fsSL --retry 3 --retry-delay 2 "$key_url" -o "${IB_DIR}/keys/${CUSTOM_FEED_KEY_NAME}" \
            || die "Failed to download custom feed signing key: ${key_url}"
        cp -af "${IB_DIR}/keys/${CUSTOM_FEED_KEY_NAME}" "${OVERLAY_DIR}/etc/apk/keys/${CUSTOM_FEED_KEY_NAME}"

        if ! grep -qxF "$feed_url" "${IB_DIR}/repositories"; then
            sed -i "1i ${feed_url}" "${IB_DIR}/repositories"
        fi
        printf '%s\n' "$feed_url" > "${OVERLAY_DIR}/etc/apk/repositories.d/00-openwrt-feed.list"
    fi

    _custom_apply_package_file "${CUSTOM_DIR}/packages.common" 0
    _custom_apply_package_file "${CUSTOM_DIR}/${PACKAGES_PROFILE}" 0
    _custom_apply_package_file "${CUSTOM_DIR}/packages.feed" 1

    local device_label
    device_label="$(printf '%s' "${PROFILE:-}" | sed 's/^friendlyarm_nanopi-/nanopi-/; s/^generic$/x86-64/')"
    if [ -n "$device_label" ] && [ "$device_label" != "${PACKAGES_PROFILE#packages.}" ]; then
        _custom_apply_package_file "${CUSTOM_DIR}/packages.${device_label}" 0
        _custom_apply_package_file "${CUSTOM_DIR}/packages.feed.${device_label}" 1

        if [ -d "${CUSTOM_DIR}/files.${device_label}" ]; then
            log "Applying custom device overlay: custom/files.${device_label}"
            cp -af "${CUSTOM_DIR}/files.${device_label}/." "$OVERLAY_DIR/"
        fi
    fi

    if [ "$CUSTOM_DOCKER_ENABLED" -eq 1 ]; then
        log "Docker enabled (INCLUDE_DOCKER=${INCLUDE_DOCKER}): loading custom/packages.docker"
        _custom_apply_package_file "${CUSTOM_DIR}/packages.docker" 0
    else
        log "Docker disabled (default; set INCLUDE_DOCKER=true to enable)"
    fi

    if printf '%s\n' $PACKAGES | grep -qxF "dockerd"; then
        if [ -d "${CUSTOM_DIR}/dockerd-nftables" ]; then
            log "Applying native nftables dockerd init/config overlay..."
            cp -af "${CUSTOM_DIR}/dockerd-nftables/." "$OVERLAY_DIR/"
            chmod 0755 "${OVERLAY_DIR}/etc/init.d/dockerd"
            chmod 0644 "${OVERLAY_DIR}/etc/config/dockerd"
        fi
        case "$CUSTOM_IMAGE_SUFFIX" in
            *-docker*) ;;
            *) CUSTOM_IMAGE_SUFFIX="${CUSTOM_IMAGE_SUFFIX}-docker" ;;
        esac
    fi
}

custom_post_check() {
    if [ -n "$REQUIRED_CUSTOM_PKGS" ] && [ -n "$SKIPPED_PACKAGES" ]; then
        local req_pkg
        for req_pkg in $REQUIRED_CUSTOM_PKGS; do
            if printf '%s\n' $SKIPPED_PACKAGES | grep -qxF -- "$req_pkg"; then
                die "Required custom feed package was skipped during image build: ${req_pkg}. See ${BUILD_LOG}"
            fi
        done
    fi

    if [ "$CUSTOM_DOCKER_ENABLED" -eq 1 ] && [ -n "$SKIPPED_PACKAGES" ]; then
        if printf '%s\n' $SKIPPED_PACKAGES | grep -qxF -- "dockerd"; then
            die "Docker was enabled (INCLUDE_DOCKER=${INCLUDE_DOCKER}) but dockerd was skipped during image build. See ${BUILD_LOG}"
        fi
    fi
}
