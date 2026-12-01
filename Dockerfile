# =============================================================================
# OpenWrt/ImmortalWrt mt798x 编译环境 (ubuntu:24.04)
#
# 构建:  docker build -t openwrt-build .
# 使用:  见 docker-compose.yml 或 README 说明
# =============================================================================
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    TZ=Asia/Shanghai

# ---- 编译依赖 (与 CI workflow 对齐, 一次性烘进镜像) ----
RUN apt-get update && apt-get install -y --no-install-recommends \
    clang llvm dwarves build-essential \
    libssl-dev libelf-dev bc flex bison python3 xz-utils tar dos2unix \
    libfuse-dev git curl wget zstd unzip sudo ca-certificates file \
    rsync nano less vim-tiny \
 && bash -c 'bash <(curl -sL https://build-scripts.immortalwrt.org/init_build_environment.sh)' \
 && apt-get clean \
 && rm -rf /var/lib/apt/lists/*

# ---- 非 root 用户 (OpenWrt 拒绝 root 编译; ubuntu:24.04 自带 uid=1000 的 ubuntu) ----
RUN mkdir -p /workdir/dl && chown -R ubuntu:ubuntu /workdir
USER ubuntu
WORKDIR /src

# ---- 容器内环境变量 ----
# SKIP_DEPS: 依赖已烘进镜像, 跳过 apt
# WORKDIR:   编译目录指向挂载卷, 缓存跨容器持久化
ENV SKIP_DEPS=1 \
    WORKDIR=/workdir

# /src 挂载 Actions 仓库 (build-local.sh + diy 脚本 + config)
# /workdir 挂载持久卷 (openwrt 树 + dl 缓存 + 工具链)
ENTRYPOINT ["/bin/bash", "/src/build-local.sh"]
CMD ["latest"]
