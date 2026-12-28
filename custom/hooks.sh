#!/usr/bin/env bash
# ==============================================================================
# YAOF 自定义扩展钩子脚本（由 scripts/build.sh 通过 source 加载，仅用于 GitHub Actions 构建）
#
# 设计目的：把个人软件源、包清单增删、Docker 开关、自定义文件覆盖全部隔离在 custom/ 目录下，
# 这样以后合并上游 QiuSimons/YAOF 更新时几乎不会产生冲突。
#
# 外部传入的主要变量（来自 scripts/build.sh 与工作流）：
#   ROOT_DIR         项目根目录路径
#   TARGET / PROFILE 目标架构与设备 Profile（如 x86 / generic，rockchip / friendlyarm_nanopi-r5c）
#   ARCH             APK 软件包架构名（x86_64 或 aarch64_generic）
#   IB_DIR           解压后的 OpenWrt ImageBuilder 目录
#   OVERLAY_DIR      将打包进固件根目录（/）的文件覆盖目录
#   PACKAGES         当前待安装的所有软件包（空格分隔）
#   INCLUDE_DOCKER   是否启用 Docker 插件（由 Actions 选项 include_docker 传入 true/false）
# ==============================================================================

# 自定义目录与包清单路径
CUSTOM_DIR="${ROOT_DIR}/custom"
CUSTOM_PACKAGES_CONF="${CUSTOM_DIR}/packages.conf"

# 个人预编译 APK 软件源地址与公钥文件名（${A:-B} 表示若未设置 A，则使用默认值 B）
CUSTOM_FEED_BASE_URL="${CUSTOM_FEED_BASE_URL:-https://syltharion.github.io/openwrt-feed}"
CUSTOM_FEED_KEY_NAME="openwrt-feed.pem"

# 固件文件名附加后缀（例如启用 Docker 时会变成 "-docker"）
CUSTOM_IMAGE_SUFFIX="${CUSTOM_IMAGE_SUFFIX:-}"

# 记录所有标了 "!" 的必填包，构建结束后用于校验是否被静默跳过
REQUIRED_CUSTOM_PKGS=""

# ------------------------------------------------------------------------------
# 判断一个值是否为“真”（支持 1 / true / yes / on，不区分大小写）
# 在 Shell 里 return 0 表示“成功/真”，return 1 表示“失败/假”
# ------------------------------------------------------------------------------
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

# 根据 INCLUDE_DOCKER 环境变量决定是否开启 Docker（1=开启，0=关闭）
if _custom_is_truthy "${INCLUDE_DOCKER:-false}"; then
    CUSTOM_DOCKER_ENABLED=1
else
    CUSTOM_DOCKER_ENABLED=0
fi

# ------------------------------------------------------------------------------
# 按平台与功能开关分配默认根分区（rootfs）大小（单位：MB）
# - 若外部未手动指定 ROOTFS_PARTSIZE：
#   * 开启 Docker、X86 平台、NanoPi R5C 默认 2048 MB（空间更充裕）
#   * 其余 ARM 设备（R2S/R2C/R3S/R4S）默认 1024 MB（缩小镜像体积、加快刷机速度）
# ------------------------------------------------------------------------------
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

# ------------------------------------------------------------------------------
# 将 OpenWrt 官方 Profile 名转换为简短的设备标识，用于匹配 packages.conf 中的分段名
# 例如：friendlyarm_nanopi-r5c -> nanopi-r5c，generic -> x86-64
# ------------------------------------------------------------------------------
_custom_device_label() {
    printf '%s' "${1:-}" | sed 's/^friendlyarm_nanopi-/nanopi-/; s/^generic$/x86-64/'
}

# ------------------------------------------------------------------------------
# 处理 custom/packages.conf 中的单条包规则：
#   !pkg  -> 添加包，并加入必填校验清单（缺失时报错中止构建）
#   -pkg  -> 从已选列表中移除 pkg（若原本没选，则追加 -pkg 通知 ImageBuilder 排除该默认包）
#   pkg   -> 普通添加包（如果上游用 -pkg 排除了它，先取消排除）
# ------------------------------------------------------------------------------
_custom_apply_entry() {
    local entry="$1"
    local is_required=0
    local target kept pkg found req_kept req_pkg

    # 检查是否以 "!" 开头：是则标记为必填包，并去掉开头的 "!"
    if [[ "$entry" == !* ]]; then
        is_required=1
        entry="${entry#!}"
    fi
    [ -n "$entry" ] || return 0

    if [[ "$entry" == -* ]]; then
        # 情况 1：以 "-" 开头，表示要剔除某个包
        target="${entry#-}"
        kept=""
        found=0
        # 遍历当前 PACKAGES，过滤掉 target
        for pkg in $PACKAGES; do
            if [ "$pkg" = "$target" ]; then
                found=1
            else
                kept="${kept}${kept:+ }${pkg}"
            fi
        done
        PACKAGES="$kept"

        # 同步从必填校验清单中移除（防止既要剔除又要校验）
        req_kept=""
        for req_pkg in $REQUIRED_CUSTOM_PKGS; do
            [ "$req_pkg" = "$target" ] && continue
            req_kept="${req_kept}${req_kept:+ }${req_pkg}"
        done
        REQUIRED_CUSTOM_PKGS="$req_kept"

        # 如果原本列表里没找到 target，说明可能是设备自带的默认包，追加 "-pkg" 让 ImageBuilder 剔除它
        case " ${PACKAGES} " in
            *" ${entry} "*) ;;
            *)
                if [ "$found" -eq 0 ]; then
                    PACKAGES="${PACKAGES}${PACKAGES:+ }${entry}"
                fi
                ;;
        esac
    else
        # 情况 2：普通添加包。先检查上游是否写过 "-pkg"，有的话先删掉排除项
        kept=""
        for pkg in $PACKAGES; do
            [ "$pkg" = "-${entry}" ] && continue
            kept="${kept}${kept:+ }${pkg}"
        done
        PACKAGES="$kept"

        # 去重后追加到 PACKAGES（用两侧加空格的 case 匹配整词，避免子串误判）
        case " ${PACKAGES} " in
            *" ${entry} "*) ;;
            *) PACKAGES="${PACKAGES}${PACKAGES:+ }${entry}" ;;
        esac

        # 若标了 "!"，同时去重加入 REQUIRED_CUSTOM_PKGS
        if [ "$is_required" -eq 1 ]; then
            case " ${REQUIRED_CUSTOM_PKGS} " in
                *" ${entry} "*) ;;
                *) REQUIRED_CUSTOM_PKGS="${REQUIRED_CUSTOM_PKGS}${REQUIRED_CUSTOM_PKGS:+ }${entry}" ;;
            esac
        fi
    fi
}

# ------------------------------------------------------------------------------
# 读取 custom/packages.conf 中指定 [分段名] 下的所有有效条目并逐条应用
# 参数：$1 = 目标分段名（如 common / x86-64 / nanopi-r5c / feature:docker）
# ------------------------------------------------------------------------------
_custom_apply_section() {
    local want_section="$1"
    local file="${2:-$CUSTOM_PACKAGES_CONF}"
    [ -f "$file" ] || return 0

    local current_section="" line
    # 逐行读取文件（IFS= 保留行首尾空格，|| [ -n "$line" ] 防止最后一行无换行符时漏读）
    while IFS= read -r line || [ -n "$line" ]; do
        # 去掉 "#" 及之后的注释内容
        line="${line%%#*}"
        # 去掉行首和行尾的所有空白字符（纯 Bash 写法，无需启动外部进程）
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [ -n "$line" ] || continue

        # 遇到 [xxx] 分段头时，更新当前所处分段名
        if [[ "$line" == \[*\] ]]; then
            current_section="${line#\[}"
            current_section="${current_section%\]}"
            continue
        fi

        # 仅当处于目标分段时，才应用当前行的包规则
        if [ "$current_section" = "$want_section" ]; then
            _custom_apply_entry "$line"
        fi
    done < "$file"
}

# ------------------------------------------------------------------------------
# 构建前准备钩子（由 scripts/build.sh 在调用 make image 之前执行）
# 依次完成：注入个人 APK 软件源 -> 加载包清单 -> 注入自定义文件 -> 处理 Docker 联动
# ------------------------------------------------------------------------------
custom_prepare_build() {
    # 1. 配置个人签名软件源（下载公钥、注册给 ImageBuilder 以及写入固件内 apk 配置）
    if [ -n "$CUSTOM_FEED_BASE_URL" ]; then
        local key_url="${CUSTOM_FEED_BASE_URL}/keys/${CUSTOM_FEED_KEY_NAME}"
        local feed_url="${CUSTOM_FEED_BASE_URL}/${ARCH}/packages.adb"

        log "Fetching custom feed signing key: ${key_url}"
        curl -fsSL --retry 3 --retry-delay 2 "$key_url" -o "${IB_DIR}/keys/${CUSTOM_FEED_KEY_NAME}" \
            || die "Failed to download custom feed signing key: ${key_url}"
        # 把公钥同时放进固件的 /etc/apk/keys/，刷机后路由器也能信任个人源
        cp -af "${IB_DIR}/keys/${CUSTOM_FEED_KEY_NAME}" "${OVERLAY_DIR}/etc/apk/keys/${CUSTOM_FEED_KEY_NAME}"

        # 把个人源插到 ImageBuilder repositories 的第 1 行（高优先级），避免重复写入
        if ! grep -qxF "$feed_url" "${IB_DIR}/repositories"; then
            sed -i "1i ${feed_url}" "${IB_DIR}/repositories"
        fi
        # 写入固件内的 /etc/apk/repositories.d/，供路由器日后 apk update / upgrade 使用
        printf '%s\n' "$feed_url" > "${OVERLAY_DIR}/etc/apk/repositories.d/00-openwrt-feed.list"
    fi

    # 2. 按顺序加载 custom/packages.conf 中各分段：通用 -> 架构 -> 具体设备 -> 可选功能
    local device_label
    device_label="$(_custom_device_label "${PROFILE:-}")"

    _custom_apply_section "common"
    [ -n "${TARGET:-}" ] && _custom_apply_section "arch:${TARGET}"
    [ -n "$device_label" ] && _custom_apply_section "$device_label"

    if [ "$CUSTOM_DOCKER_ENABLED" -eq 1 ]; then
        log "Docker enabled (include_docker=true): loading [feature:docker]"
        _custom_apply_section "feature:docker"
    else
        log "Docker disabled (default; check include_docker in GitHub Actions to enable)"
    fi

    # 3. 若存在设备专属文件覆盖目录（如 custom/files.nanopi-r5c/），复制到固件根目录
    if [ -n "$device_label" ] && [ -d "${CUSTOM_DIR}/files.${device_label}" ]; then
        log "Applying custom device overlay: custom/files.${device_label}"
        cp -af "${CUSTOM_DIR}/files.${device_label}/." "$OVERLAY_DIR/"
    fi

    # 4. 仅当最终包列表里确实包含 dockerd 时，才注入原生 nftables 配置并附加 -docker 文件名后缀
    if printf '%s\n' $PACKAGES | grep -qxF "dockerd"; then
        if [ -d "${CUSTOM_DIR}/dockerd-nftables" ]; then
            log "Applying native nftables dockerd init/config overlay..."
            cp -af "${CUSTOM_DIR}/dockerd-nftables/." "$OVERLAY_DIR/"
            # 确保 init.d 启动脚本有可执行权限（0755），配置文件为普通读写权限（0644）
            chmod 0755 "${OVERLAY_DIR}/etc/init.d/dockerd"
            chmod 0644 "${OVERLAY_DIR}/etc/config/dockerd"
        fi
        # 为固件文件名加上 -docker 后缀（避免覆盖同一 Release 下不带 Docker 的版本）
        case "$CUSTOM_IMAGE_SUFFIX" in
            *-docker*) ;;
            *) CUSTOM_IMAGE_SUFFIX="${CUSTOM_IMAGE_SUFFIX}-docker" ;;
        esac
    fi
}

# ------------------------------------------------------------------------------
# 构建后校验钩子（由 scripts/build.sh 在 make image 完成后执行）
# 防止个人源或关键包（标了 "!" 的包）因为找不到而被 scripts/build.sh 静默跳过
# ------------------------------------------------------------------------------
custom_post_check() {
    if [ -n "$REQUIRED_CUSTOM_PKGS" ] && [ -n "$SKIPPED_PACKAGES" ]; then
        local req_pkg
        for req_pkg in $REQUIRED_CUSTOM_PKGS; do
            # 如果任一必填包出现在 SKIPPED_PACKAGES 中，立即报错中止，拒绝产出缺包固件
            if printf '%s\n' $SKIPPED_PACKAGES | grep -qxF -- "$req_pkg"; then
                die "Required custom package was skipped during image build: ${req_pkg}. See ${BUILD_LOG}"
            fi
        done
    fi
}
