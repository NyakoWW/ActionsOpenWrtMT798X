#!/usr/bin/env bash
# ==============================================================================
# 本地编译脚本 (对应 .github/workflows/25.12-clx-s20p.yml)
# 支持通过参数配置 SOCKS5 代理，适用于 Linux / WSL2 本地编译环境
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# 默认参数
REPO_URL="https://github.com/chasey-dev/immortalwrt-mt798x-rebase"
REPO_BRANCH="25.12"
FEEDS_CONF="feeds.conf.default"
CONFIG_FILE="25.12/mt7986-clx-s20p.config"
DIY_P1_SH="25.12/diy-part1.sh"
DIY_P2_SH="25.12/diy-part2.sh"
DIY_P3_SH="diy-partX.sh"
DISABLE_PACKAGES="nano"
KEEP_I18N="base"
WORKDIR="${SCRIPT_DIR}/build_workdir"
JOBS="$(nproc)"
SOCKS5_PROXY=""
SKIP_CLONE=false
RUN_MENUCONFIG=false

usage() {
  cat <<'EOF'
用法:
  ./build-local.sh [选项]

常用选项:
  -x, --socks5 <addr>          启用 SOCKS5 代理 (例: 127.0.0.1:1080 或 socks5h://127.0.0.1:1080)
  -w, --workdir <dir>          编译工作目录 (默认: ./build_workdir)
  -c, --config <file>          配置文件路径 (默认: 25.12/mt7986-clx-s20p.config)
  -j, --jobs <N>               并行编译线程数 (默认: CPU 核心数)
  --repo-url <url>             源码仓库地址 (默认: https://github.com/chasey-dev/immortalwrt-mt798x-rebase)
  --repo-branch <branch>       源码分支 (默认: 25.12)
  --disable-packages "<pkgs>"  空格分隔的动态禁用包 (默认: "nano"，留空传 "")
  --keep-i18n "<list>"         保留的 LuCI 中文翻译白名单 (默认: "base"，留空传 "")
  --skip-clone                 跳过 git clone，复用 workdir/openwrt 已有源码
  --menuconfig                 在下载和编译前打开 make menuconfig
  -h, --help                   显示帮助信息

示例:
  ./build-local.sh --socks5 127.0.0.1:1080
  ./build-local.sh -x 127.0.0.1:7890 -j 8 --menuconfig
  ./build-local.sh --socks5 socks5h://user:pass@127.0.0.1:1080 --skip-clone
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -x|--socks5)
      [[ $# -ge 2 ]] || { echo "ERROR: $1 需要指定代理地址"; exit 1; }
      SOCKS5_PROXY="$2"
      shift 2
      ;;
    -w|--workdir)
      [[ $# -ge 2 ]] || { echo "ERROR: $1 需要指定目录"; exit 1; }
      WORKDIR="$2"
      shift 2
      ;;
    -c|--config)
      [[ $# -ge 2 ]] || { echo "ERROR: $1 需要指定配置文件"; exit 1; }
      CONFIG_FILE="$2"
      shift 2
      ;;
    -j|--jobs)
      [[ $# -ge 2 ]] || { echo "ERROR: $1 需要指定线程数"; exit 1; }
      JOBS="$2"
      shift 2
      ;;
    --repo-url)
      [[ $# -ge 2 ]] || { echo "ERROR: $1 需要指定仓库地址"; exit 1; }
      REPO_URL="$2"
      shift 2
      ;;
    --repo-branch)
      [[ $# -ge 2 ]] || { echo "ERROR: $1 需要指定分支"; exit 1; }
      REPO_BRANCH="$2"
      shift 2
      ;;
    --disable-packages)
      [[ $# -ge 2 ]] || { echo "ERROR: $1 需要指定参数"; exit 1; }
      DISABLE_PACKAGES="$2"
      shift 2
      ;;
    --keep-i18n)
      [[ $# -ge 2 ]] || { echo "ERROR: $1 需要指定参数"; exit 1; }
      KEEP_I18N="$2"
      shift 2
      ;;
    --skip-clone)
      SKIP_CLONE=true
      shift
      ;;
    --menuconfig)
      RUN_MENUCONFIG=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: 未知参数: $1"
      usage
      exit 1
      ;;
  esac
done

# 禁止以 root 直接编译（OpenWrt 默认会拒绝）
if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
  echo "⚠️ 检测到 root 用户，OpenWrt 编译不建议使用 root；如确需继续请设置 FORCE_UNSAFE_CONFIGURE=1。"
fi

# 规范化并导出 SOCKS5 代理环境变量
setup_proxy() {
  if [[ -z "$SOCKS5_PROXY" ]]; then
    echo ">>> 未指定 SOCKS5 代理，使用直连网络"
    return
  fi

  local proxy_url="$SOCKS5_PROXY"
  if [[ "$proxy_url" =~ ^socks5:// ]]; then
    proxy_url="socks5h://${proxy_url#socks5://}"
  elif [[ ! "$proxy_url" =~ ^socks5h:// ]]; then
    proxy_url="socks5h://${proxy_url}"
  fi

  export ALL_PROXY="$proxy_url"
  export all_proxy="$proxy_url"
  export HTTP_PROXY="$proxy_url"
  export http_proxy="$proxy_url"
  export HTTPS_PROXY="$proxy_url"
  export https_proxy="$proxy_url"
  export NO_PROXY="localhost,127.0.0.1,::1"
  export no_proxy="localhost,127.0.0.1,::1"

  # 供 curl / git 等工具稳定走 socks5h（远端 DNS 解析）
  export GIT_CONFIG_COUNT=2
  export GIT_CONFIG_KEY_0="http.proxy"
  export GIT_CONFIG_VALUE_0="$proxy_url"
  export GIT_CONFIG_KEY_1="https.proxy"
  export GIT_CONFIG_VALUE_1="$proxy_url"

  echo ">>> 已启用 SOCKS5 代理: $proxy_url"
}

resolve_path() {
  local p="$1"
  if [[ "$p" = /* ]]; then
    echo "$p"
  else
    echo "${SCRIPT_DIR}/${p}"
  fi
}

CONFIG_PATH="$(resolve_path "$CONFIG_FILE")"
DIY_P1_PATH="$(resolve_path "$DIY_P1_SH")"
DIY_P2_PATH="$(resolve_path "$DIY_P2_SH")"
DIY_P3_PATH="$(resolve_path "$DIY_P3_SH")"
FEEDS_CONF_PATH="$(resolve_path "$FEEDS_CONF")"

[[ -f "$CONFIG_PATH" ]] || { echo "ERROR: 找不到配置文件: $CONFIG_PATH"; exit 1; }

setup_proxy

mkdir -p "$WORKDIR"
OPENWRT_DIR="${WORKDIR}/openwrt"

echo "=========================================="
echo "本地 OpenWrt 编译配置"
echo "  仓库: ${REPO_URL} (${REPO_BRANCH})"
echo "  配置: ${CONFIG_PATH}"
echo "  目录: ${OPENWRT_DIR}"
echo "  线程: ${JOBS}"
echo "=========================================="

# =========================================================
# 1. 克隆源码
# =========================================================
if [[ "$SKIP_CLONE" == "true" ]]; then
  [[ -d "$OPENWRT_DIR" ]] || { echo "ERROR: --skip-clone 已启用，但目录不存在: $OPENWRT_DIR"; exit 1; }
  echo ">>> [1/10] 跳过克隆，复用已有源码目录: $OPENWRT_DIR"
else
  echo ">>> [1/10] 克隆源码..."
  if [[ -d "$OPENWRT_DIR" ]]; then
    echo "ERROR: 目标目录已存在: $OPENWRT_DIR（如需复用请加 --skip-clone，或手动删除后重试）"
    exit 1
  fi
  git clone "$REPO_URL" -b "$REPO_BRANCH" --single-branch --depth=1 "$OPENWRT_DIR"
fi

cd "$OPENWRT_DIR"

# =========================================================
# 2. 更新并安装 Feeds
# =========================================================
echo ">>> [2/10] 更新并安装 Feeds..."
./scripts/feeds update -a
./scripts/feeds install -a

# =========================================================
# 3. 加载自定义 Feeds (diy-part1.sh)
# =========================================================
echo ">>> [3/10] 执行 diy-part1.sh..."
[[ -e "$FEEDS_CONF_PATH" ]] && cp "$FEEDS_CONF_PATH" feeds.conf.default
if [[ -f "$DIY_P1_PATH" ]]; then
  chmod +x "$DIY_P1_PATH"
  "$DIY_P1_PATH"
fi

# =========================================================
# 4. 加载自定义配置 (diy-part2.sh)
# =========================================================
echo ">>> [4/10] 加载配置文件并执行 diy-part2.sh..."
[[ -e "${SCRIPT_DIR}/files" ]] && cp -r "${SCRIPT_DIR}/files" files
cp "$CONFIG_PATH" .config
if [[ -f "$DIY_P2_PATH" ]]; then
  chmod +x "$DIY_P2_PATH"
  "$DIY_P2_PATH"
fi

# =========================================================
# 5. 执行 diy-partX.sh
# =========================================================
echo ">>> [5/10] 执行 diy-partX.sh..."
if [[ -f "$DIY_P3_PATH" ]]; then
  chmod +x "$DIY_P3_PATH"
  KEEP_I18N="$KEEP_I18N" "$DIY_P3_PATH"
fi

# =========================================================
# 6. Dockerd 去 iptables 依赖 + nftables 配置 + /opt 挂载
# =========================================================
echo ">>> [6/10] 应用 dockerd 与 eMMC /opt 挂载补丁..."

DOCKERD_MK="feeds/packages/utils/dockerd/Makefile"
if [[ -f "$DOCKERD_MK" ]]; then
  sed -i -E \
    -e '/^[[:space:]]*\+(IPV6:)?(iptables|ip6tables|iptables-mod-[a-z0-9-]+|ip6tables-mod-[a-z0-9-]+|kmod-ipt-[a-z0-9-]+)[[:space:]]*\\?[[:space:]]*$/d' \
    "$DOCKERD_MK"
  sed -i -E \
    -e 's/\+(IPV6:)?(iptables|ip6tables|iptables-mod-[a-z0-9-]+|ip6tables-mod-[a-z0-9-]+|kmod-ipt-[a-z0-9-]+)([[:space:]]+|$)/ /g' \
    "$DOCKERD_MK"
  if grep -Eq '\+(IPV6:)?(iptables|ip6tables|kmod-ipt-)' "$DOCKERD_MK"; then
    echo "ERROR: dockerd iptables 依赖清理失败"
    exit 1
  fi
fi

mkdir -p files/etc/docker files/etc/uci-defaults
if [[ -f "$DOCKERD_MK" ]] && grep -Eq '^PKG_VERSION:=(2[9-9]|[3-9][0-9])\.' "$DOCKERD_MK"; then
  cat > files/etc/docker/daemon.json <<'EOF'
{
  "iptables": false,
  "ip6tables": false,
  "firewall-backend": "nftables",
  "data-root": "/opt/docker",
  "log-driver": "local",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3",
    "compress": "true"
  },
  "registry-mirrors": [
    "https://docker.1ms.run",
    "https://docker.xuanyuan.me",
    "https://docker.m.daocloud.io",
    "https://docker.1panel.live",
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
  "log-opts": {
    "max-size": "10m",
    "max-file": "3",
    "compress": "true"
  },
  "registry-mirrors": [
    "https://docker.1ms.run",
    "https://docker.xuanyuan.me",
    "https://docker.m.daocloud.io",
    "https://docker.1panel.live",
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

DOCKERD_INIT="feeds/packages/utils/dockerd/files/dockerd.init"
if [[ -f "$DOCKERD_INIT" ]]; then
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

# =========================================================
# 7. 动态禁用指定包 + 翻译白名单裁剪
# =========================================================
echo ">>> [7/10] 裁剪禁用包与 LuCI 中文翻译..."
for name in $DISABLE_PACKAGES; do
  [[ -n "$name" ]] || continue
  sym="CONFIG_PACKAGE_${name}"
  sed -i -E "s/^${sym}=(y|m)\$/# ${sym} is not set/" .config
  grep -qE "^# ${sym} is not set\$" .config || echo "# ${sym} is not set" >> .config
done

make defconfig

for name in $DISABLE_PACKAGES; do
  [[ -n "$name" ]] || continue
  if grep -qE "^CONFIG_PACKAGE_${name}=(y|m)" .config; then
    echo "ERROR: ${name} 禁用失败（可能被其他已选包 select 依赖）"
    exit 1
  fi
done

sed -i '/^CONFIG_LUCI_LANG_zh_Hans=/d; /^# CONFIG_LUCI_LANG_zh_Hans is not set$/d' .config
echo '# CONFIG_LUCI_LANG_zh_Hans is not set' >> .config
sed -i -E 's/^(CONFIG_PACKAGE_luci-i18n-[a-zA-Z0-9_-]+-zh-cn)=(y|m)/# \1 is not set/' .config

for name in ${KEEP_I18N:-}; do
  [[ -n "$name" ]] || continue
  sym="CONFIG_PACKAGE_luci-i18n-${name}-zh-cn"
  sed -i "s|^# ${sym} is not set|${sym}=y|" .config
  grep -q "^${sym}=y$" .config || echo "${sym}=y" >> .config
done

if [[ "$RUN_MENUCONFIG" == "true" ]]; then
  make menuconfig
fi

# =========================================================
# 8. 下载源码包
# =========================================================
echo ">>> [8/10] 下载软件包源码..."
make download -j8 || make download -j1 V=s
find dl -size -1024c -exec ls -l {} \;
find dl -size -1024c -exec rm -f {} \;

# =========================================================
# 9. 编译内核并固定 vmlinux BTF
# =========================================================
echo ">>> [9/10] 编译内核与提取 vmlinux BTF..."
make defconfig
make target/linux/compile -j"$JOBS" || make target/linux/compile -j1 V=s

VMLINUX="$(find build_dir/target-*/linux-* -name vmlinux -type f 2>/dev/null | head -n1)"
if [[ -z "$VMLINUX" ]]; then
  echo "ERROR: 未找到 vmlinux"
  exit 1
fi

cp "$VMLINUX" "${WORKDIR}/vmlinux-btf-blob"
KERNEL_VER="$(basename "$(dirname "$VMLINUX")" | sed 's/^linux-//')"
if ! grep -q "BTF" "${WORKDIR}/vmlinux-btf-blob"; then
  echo "⚠️ 该 vmlinux 中未检测到 BTF 段，可能内核未开启 CONFIG_DEBUG_INFO_BTF"
fi
echo "✅ BTF blob: ${WORKDIR}/vmlinux-btf-blob (版本: ${KERNEL_VER})"

# =========================================================
# 10. 全量编译固件
# =========================================================
echo ">>> [10/10] 开始全量编译固件 (-j${JOBS})..."
make \
  VMLINUX_BTF_SRC="${WORKDIR}/vmlinux-btf-blob" \
  VMLINUX_BTF_VERSION="$KERNEL_VER" \
  -j"$JOBS" || \
make \
  VMLINUX_BTF_SRC="${WORKDIR}/vmlinux-btf-blob" \
  VMLINUX_BTF_VERSION="$KERNEL_VER" \
  -j1 V=s

echo "=========================================="
echo "✅ 固件编译完成！"
echo "输出目录: ${OPENWRT_DIR}/bin/targets/"
ls -lh "${OPENWRT_DIR}"/bin/targets/*/* 2>/dev/null || true
echo "=========================================="
