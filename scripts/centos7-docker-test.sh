#!/usr/bin/env bash
# 本地测试用:在 centos:7.9.2009 容器内,用官方 vault 源 + 代理拉取依赖,跑通完整静态构建。
# 仅用于 192.168.2.186 上的 docker 实测,不进入正式 CI。
set -e

# 代理: 不在脚本写死。如需访问外网官方源/源码包, 自行在容器里 export 代理环境变量,
# 例如: export https_proxy=http://<host>:<port> http_proxy=http://<host>:<port>
# 注意: github.com 始终直连(脚本内已清空 git 代理), 不要为 github 设代理。

# 1) 替换 yum 源为阿里云 centos-vault 归档镜像 (x86_64)
#    注: vault.centos.org 从国内网络直连会 403, 实测 yum 也未命中代理环境变量;
#        阿里云归档镜像国内直连全部 200, 不依赖代理。
#    阿里云镜像同步了 vault 的 os/updates/extras/sclo/sclo-rh 全部目录 (2026-10 实测)。
VAULT_MIRROR="${VAULT_MIRROR:-https://mirrors.aliyun.com/centos-vault}"
cat > /etc/yum.repos.d/CentOS-Base.repo <<EOF
[base]
name=CentOS-7.9.2009 - Base
baseurl=${VAULT_MIRROR}/7.9.2009/os/\$basearch/
gpgcheck=0
enabled=1
[updates]
name=CentOS-7.9.2009 - Updates
baseurl=${VAULT_MIRROR}/7.9.2009/updates/\$basearch/
gpgcheck=0
enabled=1
[extras]
name=CentOS-7.9.2009 - Extras
baseurl=${VAULT_MIRROR}/7.9.2009/extras/\$basearch/
gpgcheck=0
enabled=1
[sclo]
name=CentOS-7.9.2009 - SCLo
baseurl=${VAULT_MIRROR}/7.9.2009/sclo/\$basearch/sclo/
gpgcheck=0
enabled=1
[sclo-rh]
name=CentOS-7.9.2009 - SCLo-rh
baseurl=${VAULT_MIRROR}/7.9.2009/sclo/\$basearch/rh/
gpgcheck=0
enabled=1
EOF
rm -f /etc/yum.repos.d/CentOS-SCLo*.repo /etc/yum.repos.d/CentOS-Extras.repo /etc/yum.repos.d/CentOS-*.repo.rpmsave 2>/dev/null || true

yum clean all
yum makecache

# 2) 基础工具 + 编译依赖
yum install -y git curl wget tar pkgconfig autoconf automake libtool \
  make perl perl-Time-Piece perl-IPC-Cmd patch file
# devtoolset-9 提供 gcc 9(老 gcc 4.8.5 编不了 mimalloc 2.1.9)
yum install -y devtoolset-9-gcc devtoolset-9-gcc-c++
# 注: 不装 yum 里的 nasm — CentOS7 源只有 2.10, 低于 libjpeg-turbo SIMD 要求的
# 2.13, 装了也会被拒。build-libs.sh 的 ensure_nasm 检测到无/版本不足时,
# 会自动从源码构建 nasm 2.16.03 供本次构建使用 (与 CI 行为一致)。

# 3) cmake 3.27(Kitware 预编译 x86_64;xz 要求 >=3.20)
# 优先使用挂载目录里预下载的 tarball (宿主网络更稳, 避免容器内代理卡死);
# 否则带连接/总超时与重试, 防止 curl 无限挂起。
CMAKE_TAR=/workspace/cmake-3.27.9-linux-x86_64.tar.gz
if [ -f "$CMAKE_TAR" ]; then
  cp "$CMAKE_TAR" /tmp/cmake.tar.gz
  echo "cmake tarball 使用本地预下载: $CMAKE_TAR"
else
  n=0
  while :; do
    if curl -fsSL --connect-timeout 20 --max-time 300 -o /tmp/cmake.tar.gz \
      https://github.com/Kitware/CMake/releases/download/v3.27.9/cmake-3.27.9-linux-x86_64.tar.gz; then
      break
    fi
    n=$((n+1))
    [ "$n" -ge 3 ] && { echo "!! cmake 下载连续 3 次失败, 中止"; exit 1; }
    echo "!! cmake 下载失败, 重试 $n/3 ..."
    sleep 5
  done
fi
tar xzf /tmp/cmake.tar.gz -C /tmp
ln -sf /tmp/cmake-3.27.9-linux-x86_64/bin/cmake /usr/local/bin/cmake
cmake --version | head -1

# 4) 进入工作区,清理裸机残留,启用新 gcc,跑完整构建链
cd /workspace
source /opt/rh/devtoolset-9/enable
export CC=gcc CXX=g++
export MODULE_ROOT=/workspace LIBS_PREFIX=/workspace/libs WORK=/workspace/work
# 默认 latest: ci-build.sh 会解析 GitHub releases/latest 的真实版本 (nginx + openssl 各自最新)
NGINX_VER="${NGINX_VER:-latest}"
OPENSSL_VER="${OPENSSL_VER:-latest}"
export NGINX_VER OPENSSL_VER

# 清理宿主挂载目录里残留的裸机构建产物(含写死旧绝对路径的 Makefile/configdata)
# 避免 docker 内复用导致 cmake/nginx configure 路径冲突。幂等,首次运行无害。
# openssl-/nginx- 用通配: latest 模式下版本号在 ci-build.sh 里才解析出来
echo "==> 清理可能污染构建的残留产物"
rm -rf "$MODULE_ROOT"/openssl-* "$MODULE_ROOT"/nginx-1.* "$WORK" 2>/dev/null || true
for m in "$MODULE_ROOT"/{ngx_devel_kit,set-misc-nginx-module,ngx_http_substitutions_filter_module,nginx-http-auth-digest,ngx_cache_purge,nginx-upsync-module,echo-nginx-module,mod_zip,nginx-upstream-dynamic-servers,headers-more-nginx-module,nginx-module-vts,nginx-dav-ext-module,ngx_brotli,ngx-fancyindex,nginx-module-sts,nginx-module-stream-sts,lua-nginx-module,stream-lua-nginx-module,lua-upstream-nginx-module}; do
  [ -d "$m" ] && rm -rf "$m/objs" "$m/Makefile" 2>/dev/null || true
done

bash scripts/ci-build.sh /workspace "$NGINX_VER" "${SUFFIX:-glibc_amd64}" tar.gz
