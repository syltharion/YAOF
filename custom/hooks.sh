#!/usr/bin/env bash
# Custom extension hooks sourced by scripts/build.sh.
# Keeps all personal feeds, package overrides, feature toggles, and overlays isolated under custom/
# so upstream YAOF updates merge cleanly with near-zero conflicts.
#
# Also supports offline local preview:
#   ./custom/hooks.sh preview [x86-64|r5c|r4s|r3s|r2s|r2c|all] [--full]
#   INCLUDE_DOCKER=true ./custom/hooks.sh preview x86-64

CUSTOM_HOOKS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="${ROOT_DIR:-$(cd "${CUSTOM_HOOKS_DIR}/.." && pwd)}"
CUSTOM_DIR="${ROOT_DIR}/custom"
CUSTOM_PACKAGES_CONF="${CUSTOM_DIR}/packages.conf"
CUSTOM_FEED_BASE_URL="${CUSTOM_FEED_BASE_URL:-https://syltharion.github.io/openwrt-feed}"
CUSTOM_FEED_KEY_NAME="openwrt-feed.pem"
CUSTOM_IMAGE_SUFFIX="${CUSTOM_IMAGE_SUFFIX:-}"
_CUSTOM_ORIG_ROOTFS_PARTSIZE="${ROOTFS_PARTSIZE:-}"
REQUIRED_CUSTOM_PKGS=""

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

_custom_device_label() {
    printf '%s' "${1:-}" | sed 's/^friendlyarm_nanopi-/nanopi-/; s/^generic$/x86-64/'
}

_custom_init_env() {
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
}

_custom_init_env

_custom_apply_entry() {
    local entry="$1"
    local is_required=0
    local target kept pkg found req_kept req_pkg

    if [[ "$entry" == !* ]]; then
        is_required=1
        entry="${entry#!}"
    fi
    [ -n "$entry" ] || return 0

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

        req_kept=""
        for req_pkg in $REQUIRED_CUSTOM_PKGS; do
            [ "$req_pkg" = "$target" ] && continue
            req_kept="${req_kept}${req_kept:+ }${req_pkg}"
        done
        REQUIRED_CUSTOM_PKGS="$req_kept"

        case " ${PACKAGES} " in
            *" ${entry} "*) ;;
            *)
                if [ "$found" -eq 0 ]; then
                    PACKAGES="${PACKAGES}${PACKAGES:+ }${entry}"
                fi
                ;;
        esac
    else
        # If upstream excluded this package via -pkg, drop the exclusion first
        kept=""
        for pkg in $PACKAGES; do
            [ "$pkg" = "-${entry}" ] && continue
            kept="${kept}${kept:+ }${pkg}"
        done
        PACKAGES="$kept"

        case " ${PACKAGES} " in
            *" ${entry} "*) ;;
            *) PACKAGES="${PACKAGES}${PACKAGES:+ }${entry}" ;;
        esac
        if [ "$is_required" -eq 1 ]; then
            case " ${REQUIRED_CUSTOM_PKGS} " in
                *" ${entry} "*) ;;
                *) REQUIRED_CUSTOM_PKGS="${REQUIRED_CUSTOM_PKGS}${REQUIRED_CUSTOM_PKGS:+ }${entry}" ;;
            esac
        fi
    fi
}

_custom_apply_section() {
    local want_section="$1"
    local file="${2:-$CUSTOM_PACKAGES_CONF}"
    [ -f "$file" ] || return 0

    local current_section="" line
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [ -n "$line" ] || continue

        if [[ "$line" == \[*\] ]]; then
            current_section="${line#\[}"
            current_section="${current_section%\]}"
            continue
        fi

        if [ "$current_section" = "$want_section" ]; then
            _custom_apply_entry "$line"
        fi
    done < "$file"
}

_custom_apply_packages() {
    local device_label
    device_label="$(_custom_device_label "${PROFILE:-}")"

    _custom_apply_section "common"
    [ -n "${TARGET:-}" ] && _custom_apply_section "arch:${TARGET}"
    [ -n "$device_label" ] && _custom_apply_section "$device_label"

    if [ "$CUSTOM_DOCKER_ENABLED" -eq 1 ]; then
        log "Docker enabled (INCLUDE_DOCKER=${INCLUDE_DOCKER}): loading [feature:docker]"
        _custom_apply_section "feature:docker"
    else
        log "Docker disabled (default; set INCLUDE_DOCKER=true to enable)"
    fi

    if printf '%s\n' $PACKAGES | grep -qxF "dockerd"; then
        case "$CUSTOM_IMAGE_SUFFIX" in
            *-docker*) ;;
            *) CUSTOM_IMAGE_SUFFIX="${CUSTOM_IMAGE_SUFFIX}-docker" ;;
        esac
    fi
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

    _custom_apply_packages

    local device_label
    device_label="$(_custom_device_label "${PROFILE:-}")"
    if [ -n "$device_label" ] && [ -d "${CUSTOM_DIR}/files.${device_label}" ]; then
        log "Applying custom device overlay: custom/files.${device_label}"
        cp -af "${CUSTOM_DIR}/files.${device_label}/." "$OVERLAY_DIR/"
    fi

    if printf '%s\n' $PACKAGES | grep -qxF "dockerd" && [ -d "${CUSTOM_DIR}/dockerd-nftables" ]; then
        log "Applying native nftables dockerd init/config overlay..."
        cp -af "${CUSTOM_DIR}/dockerd-nftables/." "$OVERLAY_DIR/"
        chmod 0755 "${OVERLAY_DIR}/etc/init.d/dockerd"
        chmod 0644 "${OVERLAY_DIR}/etc/config/dockerd"
    fi
}

custom_post_check() {
    if [ -n "$REQUIRED_CUSTOM_PKGS" ] && [ -n "$SKIPPED_PACKAGES" ]; then
        local req_pkg
        for req_pkg in $REQUIRED_CUSTOM_PKGS; do
            if printf '%s\n' $SKIPPED_PACKAGES | grep -qxF -- "$req_pkg"; then
                die "Required custom package was skipped during image build: ${req_pkg}. See ${BUILD_LOG}"
            fi
        done
    fi
}

_custom_preview_one() {
    local device="$1"
    local show_full="${2:-0}"
    local target profile pkg_profile

    case "$device" in
        x86|x86-64|x86_64)
            target="x86"; profile="generic"; pkg_profile="packages.x86_64" ;;
        r2s|nanopi-r2s)
            target="rockchip"; profile="friendlyarm_nanopi-r2s"; pkg_profile="packages.rockchip" ;;
        r2c|nanopi-r2c)
            target="rockchip"; profile="friendlyarm_nanopi-r2c"; pkg_profile="packages.rockchip" ;;
        r3s|nanopi-r3s)
            target="rockchip"; profile="friendlyarm_nanopi-r3s"; pkg_profile="packages.rockchip" ;;
        r4s|nanopi-r4s)
            target="rockchip"; profile="friendlyarm_nanopi-r4s"; pkg_profile="packages.rockchip" ;;
        r5c|nanopi-r5c)
            target="rockchip"; profile="friendlyarm_nanopi-r5c"; pkg_profile="packages.rockchip" ;;
        *)
            printf 'Unknown device: %s\n' "$device" >&2
            return 1 ;;
    esac

    TARGET="$target"
    PROFILE="$profile"
    PACKAGES_PROFILE="$pkg_profile"
    ROOTFS_PARTSIZE="$_CUSTOM_ORIG_ROOTFS_PARTSIZE"
    CUSTOM_IMAGE_SUFFIX=""
    REQUIRED_CUSTOM_PKGS=""
    _custom_init_env

    local load_file
    load_file() {
        grep -v '^[[:space:]]*#' "$1" | grep -v '^[[:space:]]*$' | tr '\n' ' '
    }
    PACKAGES="$(load_file "${ROOT_DIR}/profiles/packages.common") $(load_file "${ROOT_DIR}/profiles/${PACKAGES_PROFILE}")"
    _custom_apply_packages

    local label overlays="" total_count req_count
    label="$(_custom_device_label "$PROFILE")"
    [ -d "${CUSTOM_DIR}/files.${label}" ] && overlays="${overlays}${overlays:+, }files.${label}"
    printf '%s\n' $PACKAGES | grep -qxF "dockerd" && [ -d "${CUSTOM_DIR}/dockerd-nftables" ] && overlays="${overlays}${overlays:+, }dockerd-nftables"
    [ -n "$overlays" ] || overlays="(none)"

    total_count="$(printf '%s\n' $PACKAGES | wc -w | xargs)"
    req_count="$(printf '%s\n' $REQUIRED_CUSTOM_PKGS | wc -w | xargs)"

    printf '=== %s (target=%s, profile=%s) ===\n' "$label" "$TARGET" "$PROFILE"
    printf '  Docker:        %s\n' "$([ "$CUSTOM_DOCKER_ENABLED" -eq 1 ] && echo enabled || echo disabled)"
    printf '  ROOTFS:        %s MB\n' "$ROOTFS_PARTSIZE"
    printf '  Image name:    YAOF-%s%s-<ver>-<date>-...\n' "$label" "$CUSTOM_IMAGE_SUFFIX"
    printf '  Overlays:      %s\n' "$overlays"
    printf '  Total pkgs:    %s (required: %s)\n' "$total_count" "$req_count"
    printf '  Required pkgs: %s\n' "${REQUIRED_CUSTOM_PKGS:-(none)}"
    if [ "$show_full" -eq 1 ]; then
        printf '  All pkgs:      %s\n' "$PACKAGES"
    fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    set -euo pipefail
    log() { :; }
    die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

    cmd="${1:-preview}"
    shift || true
    case "$cmd" in
        preview)
            target_dev="all"
            show_full=0
            for arg in "$@"; do
                if [ "$arg" = "--full" ]; then
                    show_full=1
                else
                    target_dev="$arg"
                fi
            done
            if [ "$target_dev" = "all" ]; then
                for dev in x86-64 r2s r2c r3s r4s r5c; do
                    _custom_preview_one "$dev" "$show_full"
                done
            else
                _custom_preview_one "$target_dev" "$show_full"
            fi
            ;;
        *)
            printf 'Usage: %s preview [x86-64|r2s|r2c|r3s|r4s|r5c|all] [--full]\n' "$0" >&2
            exit 1 ;;
    esac
fi
