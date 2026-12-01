#!/usr/bin/env bash
# =============================================================================
# build-local.sh — 本地复制 GitHub Actions 编译流程 (25.12-clx-s20p)
#
# 用法:
#   ./build-local.sh             编译 latest (上游 25.12 分支)
#   ./build-local.sh premerge    编译 premerge (钉死 1e340e24)
#   ./build-local.sh deps        只装编译依赖
#
# 可调环境变量 (都有默认值):
#   WORKDIR=/opt/openwrt-build   编译工作目录 (需要 50G+ 空闲)
#   REPO_URL / REPO_BRANCH / REPO_COMMIT / CONFIG_FILE  源码与配置
#   DISABLE_PACKAGES="nano"      要裁掉的包 (空格分隔)
#   KEEP_I18N="base"             保留的中文翻译白名单
#   JOBS=$(nproc)                并行数
#   CLEAN=1                      删掉 openwrt 树从头再来 (dl/ 缓存保留)
#   SKIP_DEPS=1                  跳过依赖安装
#   SWAP_SIZE=12G                创建 swapfile (默认不创建)
#
# 本地优势: staging_dir 工具链和 dl/ 下载缓存持久化,
#           第二次起编译快得多; make 本身增量, 改包重编只要几分钟.
# =============================================================================
set -euo pipefail

# ---------- 参数 / 环境 ----------
PROFILE="${1:-latest}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export GITHUB_WORKSPACE="$SCRIPT_DIR"   # diy 脚本引用这个变量, 与 CI 对齐

WORKDIR="${WORKDIR:-/opt/openwrt-build}"
JOBS="${JOBS:-$(nproc)}"
DISABLE_PACKAGES="${DISABLE_PACKAGES:-nano}"
KEEP_I18N="${KEEP_I18N:-base}"

case "$PROFILE" in
  premerge)
    REPO_URL="${REPO_URL:-https://github.com/NyakoWW/immortalwrt-mt798x-rebase}"
    REPO_BRANCH="${REPO_BRANCH:-premerge}"
    REPO_COMMIT="${REPO_COMMIT:-1e340e24fe2ab8096e6cd5ca357129d5ff4222a2}"
    CONFIG_FILE="${CONFIG_FILE:-25.12/mt7986-clx-s20p-premerge.config}"
    ;;
  latest|deps)
    REPO_URL="${REPO_URL:-https://github.com/chasey-dev/immortalwrt-mt798x-rebase}"
    REPO_BRANCH="${REPO_BRANCH:-25.12}"
    REPO_COMMIT="${REPO_COMMIT:-}"
    CONFIG_FILE="${CONFIG_FILE:-25.12/mt7986-clx-s20p.config}"
    ;;
  *) echo "未知 profile: $PROFILE (可选: latest / premerge / deps)"; exit 1 ;;
esac

DIY_P1_SH="25.12/diy-part1.sh"
DIY_P2_SH="25.12/diy-part2.sh"
DIY_P3_SH="diy-partX.sh"
FEEDS_CONF="feeds.conf.default"

log()  { echo -e "\033[1;32m>>> $*\033[0m"; }
warn() { echo -e "\033[1;33m⚠️  $*\033[0m"; }
die()  { echo -e "\033[1;31m❌ $*\033[0m" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] && die "不要用 root 跑编译 (OpenWrt 拒绝). 用普通用户 + sudo."

# =============================================================================
# 1. 依赖安装
# =============================================================================
install_deps() {
  [ "${SKIP_DEPS:-}" = "1" ] && { log "SKIP_DEPS=1, 跳过依赖安装"; return; }
  log "安装编译依赖..."
  sudo -E apt-get -yqq update
  sudo -E apt-get -yqq install clang llvm dwarves build-essential \
    libssl-dev libelf-dev bc flex bison python3 xz-utils tar dos2unix \
    libfuse-dev git curl wget zstd unzip
  sudo bash -c 'bash <(curl -sL https://build-scripts.immortalwrt.org/init_build_environment.sh)'
  log "依赖安装完成"
}

# =============================================================================
# 2. 可选 swap (内存不足时 rustc/llvm 容易 OOM)
# =============================================================================
setup_swap() {
  [ -z "${SWAP_SIZE:-}" ] && return
  local swp="$WORKDIR/swapfile"
  if swapon --show | grep -q "$swp"; then log "swap 已激活"; return; fi
  log "创建 $SWAP_SIZE swapfile..."
  sudo fallocate -l "$SWAP_SIZE" "$swp" && sudo chmod 600 "$swp"
  sudo mkswap "$swp" && sudo swapon "$swp"
  free -h
}

# =============================================================================
# 3. 克隆 / 更新源码 (保留 build_dir + staging_dir 实现增量编译)
# =============================================================================
clone_source() {
  mkdir -p "$WORKDIR/dl"
  cd "$WORKDIR"
  if [ "${CLEAN:-}" = "1" ] && [ -d openwrt ]; then
    log "CLEAN=1, 删除旧源码树 (dl/ 缓存保留)"
    rm -rf openwrt
  fi
  if [ -d openwrt/.git ]; then
    log "源码树已存在, 更新到 $REPO_BRANCH ${REPO_COMMIT:-}(HEAD)"
    git -C openwrt fetch --depth=1 origin "$REPO_BRANCH" || git -C openwrt fetch origin "$REPO_BRANCH"
    git -C openwrt reset --hard FETCH_HEAD
    # 不做 git clean: build_dir/staging_dir 是增量编译的本钱,
    # 残留的 feeds 软链会被后面的 feeds update/install 自动修正
  else
    log "克隆 $REPO_URL ($REPO_BRANCH)"
    git clone "$REPO_URL" -b "$REPO_BRANCH" --single-branch --depth=1 openwrt
  fi
  if [ -n "$REPO_COMMIT" ]; then
    log "钉到 commit $REPO_COMMIT"
    git -C openwrt fetch --depth=1 origin "$REPO_COMMIT" 2>/dev/null || true
    git -C openwrt checkout --detach "$REPO_COMMIT" 2>/dev/null \
      || git -C openwrt checkout --detach FETCH_HEAD
  fi
  git -C openwrt log --oneline -1
  # dl/ 共享缓存: 树里的 dl 换成指向 $WORKDIR/dl 的软链
  if [ ! -L openwrt/dl ]; then
    rm -rf openwrt/dl
    ln -s "$WORKDIR/dl" openwrt/dl
  fi
}

# =============================================================================
# 4. feeds + diy 脚本 (与 CI step 3/4/5/5.5 一致)
# =============================================================================
feeds_and_diy() {
  cd "$WORKDIR/openwrt"
  log "feeds update/install (初始)"
  ./scripts/feeds update -a
  ./scripts/feeds install -a

  log "执行 $DIY_P1_SH"
  [ -e "$GITHUB_WORKSPACE/$FEEDS_CONF" ] && cp "$GITHUB_WORKSPACE/$FEEDS_CONF" feeds.conf.default || true
  bash "$GITHUB_WORKSPACE/$DIY_P1_SH"

  log "复制 .config + 执行 $DIY_P2_SH"
  [ -e "$GITHUB_WORKSPACE/files" ] && cp -r "$GITHUB_WORKSPACE/files" files || true
  cp "$GITHUB_WORKSPACE/$CONFIG_FILE" .config
  bash "$GITHUB_WORKSPACE/$DIY_P2_SH"

  if [ -f "$GITHUB_WORKSPACE/$DIY_P3_SH" ]; then
    log "执行 $DIY_P3_SH"
    KEEP_I18N="$KEEP_I18N" bash "$GITHUB_WORKSPACE/$DIY_P3_SH"
  fi
}

# =============================================================================
# 5. dockerd 补丁 (与 CI step 5.55~5.58 一致)
# =============================================================================
dockerd_patches() {
  cd "$WORKDIR/openwrt"
  local MAKEFILE="feeds/packages/utils/dockerd/Makefile"
  if [ -f "$MAKEFILE" ]; then
    log "dockerd: 移除 iptables 依赖"
    sed -i -E \
      -e '/^[[:space:]]*\+(IPV6:)?(iptables|ip6tables|iptables-mod-[a-z0-9-]+|ip6tables-mod-[a-z0-9-]+|kmod-ipt-[a-z0-9-]+)[[:space:]]*\\?[[:space:]]*$/d' \
      "$MAKEFILE"
    sed -i -E \
      -e 's/\+(IPV6:)?(iptables|ip6tables|iptables-mod-[a-z0-9-]+|ip6tables-mod-[a-z0-9-]+|kmod-ipt-[a-z0-9-]+)([[:space:]]+|$)/ /g' \
      "$MAKEFILE"
    grep -Eq '\+(IPV6:)?(iptables|ip6tables|kmod-ipt-)' "$MAKEFILE" \
      && die "dockerd iptables 依赖未清干净"
  else
    warn "dockerd Makefile 不存在, 跳过依赖补丁"
  fi

  log "dockerd: 生成 daemon.json + uci-defaults"
  mkdir -p files/etc/docker files/etc/uci-defaults
  if [ -f "$MAKEFILE" ] && grep -Eq '^PKG_VERSION:=(2[9-9]|[3-9][0-9])\.' "$MAKEFILE"; then
    cat > files/etc/docker/daemon.json <<'EOF'
{
  "iptables": false,
  "ip6tables": false,
  "firewall-backend": "nftables",
  "data-root": "/opt/docker",
  "log-driver": "local",
  "log-opts": { "max-size": "10m", "max-file": "3", "compress": "true" },
  "registry-mirrors": [
    "https://docker.1ms.run", "https://docker.xuanyuan.me",
    "https://docker.m.daocloud.io", "https://docker.1panel.live",
    "https://dockerproxy.net"
  ]
}
EOF
  else
    cat > files/etc/docker/daemon.json <<'EOF'
{
  "iptables": false,
  "ip6tables": false,
  "data-root": "/opt/docker",
  "log-driver": "local",
  "log-opts": { "max-size": "10m", "max-file": "3", "compress": "true" },
  "registry-mirrors": [
    "https://docker.1ms.run", "https://docker.xuanyuan.me",
    "https://docker.m.daocloud.io", "https://docker.1panel.live",
    "https://dockerproxy.net"
  ]
}
EOF
  fi

  cat > files/etc/uci-defaults/99-dockerd-nftables <<'EOF'
#!/bin/sh
[ -f /etc/config/dockerd ] || touch /etc/config/dockerd
uci -q get dockerd.globals >/dev/null || uci -q set dockerd.globals=globals
uci -q set dockerd.globals.alt_config_file='/etc/docker/daemon.json'
uci -q set dockerd.globals.iptables='0'
uci -q set dockerd.globals.ip6tables='0'
uci -q commit dockerd
if ! uci -q get firewall.docker >/dev/null; then
  uci -q add firewall zone >/dev/null
  uci -q rename firewall.@zone[-1]='docker'
  uci -q set firewall.docker.name='docker'
  uci -q set firewall.docker.input='ACCEPT'
  uci -q set firewall.docker.output='ACCEPT'
  uci -q set firewall.docker.forward='ACCEPT'
  uci -q set firewall.docker.masq='1'
  uci -q add_list firewall.docker.network='docker'
  uci -q commit firewall
fi
exit 0
EOF
  chmod +x files/etc/uci-defaults/99-dockerd-nftables

  log "生成 p6->/opt 挂载 uci-defaults"
  cat > files/etc/uci-defaults/98-fix-fstab <<'EOF'
#!/bin/sh
touch /etc/config/fstab
for s in $(uci -q show fstab | sed -n 's/^fstab\.\([^.]*\)\.device=.*/\1/p'); do
  case "$(uci -q get fstab.$s.device)" in
    *mmcblk0p5*) uci -q delete fstab.$s ;;
  esac
done
uci -q get fstab.optroot >/dev/null || {
  uci -q set fstab.optroot=mount
  uci -q set fstab.optroot.target='/opt'
  uci -q set fstab.optroot.device='/dev/mmcblk0p6'
  uci -q set fstab.optroot.fstype='ext4'
  uci -q set fstab.optroot.options='rw,noatime'
  uci -q set fstab.optroot.enabled='1'
}
uci -q commit fstab
exit 0
EOF
  chmod +x files/etc/uci-defaults/98-fix-fstab

  cat > files/etc/uci-defaults/99-mount-opt <<'EOF'
#!/bin/sh
mkdir -p /opt
(
  n=0
  while [ "$n" -lt 10 ] && [ ! -b /dev/mmcblk0p6 ]; do
    sleep 1; n=$((n+1))
  done
  if ! grep -qs " /opt " /proc/mounts && [ -b /dev/mmcblk0p6 ]; then
    mount -o rw,noatime /dev/mmcblk0p6 /opt 2>/dev/null \
      && logger -t mount-opt "mounted /dev/mmcblk0p6 -> /opt"
  fi
) &
exit 0
EOF
  chmod +x files/etc/uci-defaults/99-mount-opt

  log "dockerd.init: 启动前等待 /opt 挂载"
  local INIT="feeds/packages/utils/dockerd/files/dockerd.init"
  if [ -f "$INIT" ]; then
    python3 - <<'PY'
from pathlib import Path
p = Path("feeds/packages/utils/dockerd/files/dockerd.init")
s = p.read_text()
wait = """start_service() {
\t# wait for /opt (mmcblk0p6) to be mounted, max 15s
\tlocal n=0
\twhile [ "$n" -lt 15 ]; do
\t\tgrep -qs " /opt " /proc/mounts && break
\t\t[ -b /dev/mmcblk0p6 ] || break
\t\tsleep 1
\t\tn=$((n+1))
\tdone
"""
if "wait for /opt" not in s:
    assert "start_service() {" in s, "anchor not found, upstream changed!"
    s = s.replace("start_service() {", wait, 1)
p.write_text(s)
PY
  fi
}

# =============================================================================
# 6. 裁剪软件包 + i18n (与 CI step 5.59 / 7 一致)
# =============================================================================
trim_config() {
  cd "$WORKDIR/openwrt"
  log "禁用包: $DISABLE_PACKAGES"
  for name in $DISABLE_PACKAGES; do
    [ -n "$name" ] || continue
    sym="CONFIG_PACKAGE_${name}"
    sed -i -E "s/^${sym}=(y|m)\$/# ${sym} is not set/" .config
    grep -qE "^# ${sym} is not set\$" .config || echo "# ${sym} is not set" >> .config
  done
  make defconfig
  for name in $DISABLE_PACKAGES; do
    [ -n "$name" ] || continue
    if grep -qE "^CONFIG_PACKAGE_${name}=(y|m)" .config; then
      warn "${name} 禁用失败 (可能被其他包 select), 继续"
    fi
  done

  log "裁剪 LuCI 中文翻译 (白名单: ${KEEP_I18N:-<空>})"
  sed -i '/^CONFIG_LUCI_LANG_zh_Hans=/d; /^# CONFIG_LUCI_LANG_zh_Hans is not set$/d' .config
  echo '# CONFIG_LUCI_LANG_zh_Hans is not set' >> .config
  sed -i -E 's/^(CONFIG_PACKAGE_luci-i18n-[a-zA-Z0-9_-]+-zh-cn)=(y|m)/# \1 is not set/' .config
  for name in ${KEEP_I18N:-}; do
    [ -n "$name" ] || continue
    sym="CONFIG_PACKAGE_luci-i18n-${name}-zh-cn"
    sed -i "s|^# ${sym} is not set|${sym}=y|" .config
    grep -q "^${sym}=y$" .config || echo "${sym}=y" >> .config
  done
  make defconfig
}

# =============================================================================
# 7. 下载 + 编译
# =============================================================================
build() {
  cd "$WORKDIR/openwrt"

  log "下载源码包 (make download)"
  make download -j8 || make download -j1 V=s
  find -L dl -size -1024c -exec rm -f {} \; 2>/dev/null || true

  # 工具链: 本地持久化, make 自动增量, 无缓存 dance
  log "编译 tools + toolchain (已编译过会自动跳过)"
  make tools/install -j"$JOBS" || make tools/install -j1 V=s
  make toolchain/install -j"$JOBS" || make toolchain/install -j1 V=s

  log "编译内核 ($JOBS 线程)"
  if ! make target/linux/compile -j"$JOBS" 2>&1 | tee kernel_build.log; then
    warn "并行内核编译失败, 单线程 V=s 重跑"
    make target/linux/compile -j1 V=s 2>&1 | tee kernel_build_verbose.log \
      || { tail -150 kernel_build_verbose.log; die "内核编译失败"; }
  fi

  # vmlinux BTF blob (与 CI 一致; config 未启用 vmlinux-btf 包时无害)
  local VMLINUX
  VMLINUX=$(find build_dir/target-*/linux-* -name vmlinux -type f 2>/dev/null | head -n1)
  local BTF_BLOB="$WORKDIR/vmlinux-btf-blob" KERNEL_VER=""
  if [ -n "$VMLINUX" ]; then
    cp "$VMLINUX" "$BTF_BLOB"
    KERNEL_VER=$(basename "$(dirname "$VMLINUX")" | sed 's/^linux-//')
    log "BTF blob: $VMLINUX (kernel $KERNEL_VER)"
  else
    warn "未找到 vmlinux, 跳过 BTF blob (vmlinux-btf 包若启用会失败)"
  fi

  log "全量编译 ($JOBS 线程) — 可以去喝杯咖啡了"
  if ! make VMLINUX_BTF_SRC="$BTF_BLOB" VMLINUX_BTF_VERSION="$KERNEL_VER" -j"$JOBS"; then
    warn "并行编译失败, 单线程 V=s 重跑定位错误"
    make VMLINUX_BTF_SRC="$BTF_BLOB" VMLINUX_BTF_VERSION="$KERNEL_VER" -j1 V=s
  fi
}

# =============================================================================
# main
# =============================================================================
echo "============================================"
echo " profile:  $PROFILE"
echo " workdir:  $WORKDIR"
echo " source:   $REPO_URL @ $REPO_BRANCH ${REPO_COMMIT:+(pin $REPO_COMMIT)}"
echo " config:   $CONFIG_FILE"
echo " jobs:     $JOBS"
echo "============================================"

install_deps
[ "$PROFILE" = "deps" ] && { log "依赖安装完成, 退出"; exit 0; }
mkdir -p "$WORKDIR"
setup_swap
clone_source
feeds_and_diy
dockerd_patches
trim_config
build

echo ""
log "✅ 编译完成! 固件在:"
find "$WORKDIR/openwrt/bin/targets" -maxdepth 2 -type d 2>/dev/null
ls -lh "$WORKDIR"/openwrt/bin/targets/*/*/*.bin "$WORKDIR"/openwrt/bin/targets/*/*/*.img.gz 2>/dev/null || true
