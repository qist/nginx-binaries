#!/usr/bin/env bash
# ci-centos7-env.sh - CentOS 7 docker 容器内的构建环境准备
#
# 从 build-nginx.yml 的内联 docker run 块抽出, 供 CI 的默认布局 (build matrix)
# 与布局变体 (build-layouts job) 共用, 避免两处漂移。
#
# 用法: ci-centos7-env.sh <x86_64|aarch64>
#   可选 VAULT_BASE 覆盖归档源前缀 (GitHub runner 默认官方 vault.centos.org;
#   国内网络自测可用 https://mirrors.aliyun.com/centos-vault)
set -ex

ARCH="${1:?用法: ci-centos7-env.sh <x86_64|aarch64>}"
VAULT_BASE="${VAULT_BASE:-https://vault.centos.org}"
# arm64 源在 altarch 路径下, x86_64 在常规路径
ALT=$([ "$ARCH" = "aarch64" ] && echo /altarch || echo "")

# 安装官方 vault 归档源 + SCL(devtoolset-9)
cat > /etc/yum.repos.d/CentOS-Base.repo <<EOF
[base]
name=CentOS-7.9.2009 - Base
baseurl=${VAULT_BASE}${ALT}/7.9.2009/os/$ARCH/
gpgcheck=0
enabled=1
[updates]
name=CentOS-7.9.2009 - Updates
baseurl=${VAULT_BASE}${ALT}/7.9.2009/updates/$ARCH/
gpgcheck=0
enabled=1
[extras]
name=CentOS-7.9.2009 - Extras
baseurl=${VAULT_BASE}${ALT}/7.9.2009/extras/$ARCH/
gpgcheck=0
enabled=1
[sclo-rh]
name=CentOS-7.9.2009 - SCLo-rh
baseurl=${VAULT_BASE}${ALT}/7.9.2009/sclo/$ARCH/rh/
gpgcheck=0
enabled=1
EOF

yum install -y gcc gcc-c++ make git patch perl perl-IPC-Cmd perl-Time-Piece autoconf automake libtool \
  devtoolset-9-gcc devtoolset-9-gcc-c++ devtoolset-9-binutils \
  xz pkgconfig curl file nasm
# 注: CentOS7 的 nasm 是 2.10, 低于 libjpeg-turbo SIMD 要求的 2.13;
# build-libs.sh 的 ensure_nasm 会自动从源码构建 nasm 2.16.03
# 启用 devtoolset-9 (gcc 9)
source /opt/rh/devtoolset-9/enable

# CentOS 7 官方源无 cmake3(EPEL 已 EOL), 改用 Kitware 预编译 cmake 3.27
# (xz/libxslt/brotli/mimalloc 均要求 >=3.20)。按架构选包, 软链到 /usr/local/bin/cmake。
curl -sL -o /tmp/cmake.tar.gz \
  https://github.com/Kitware/CMake/releases/download/v3.27.9/cmake-3.27.9-linux-$ARCH.tar.gz
tar xzf /tmp/cmake.tar.gz -C /tmp
ln -sf /tmp/cmake-3.27.9-linux-$ARCH/bin/cmake /usr/local/bin/cmake
cmake --version | head -1
