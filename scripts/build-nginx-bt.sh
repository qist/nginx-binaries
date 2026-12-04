#!/usr/bin/env bash
#
# build-nginx-bt.sh - 宝塔(BT)目录布局的 nginx 构建入口
#
# 目标 configure 布局 (来自 BT 现有安装):
#   --prefix=/www/server/nginx --user=www --group=www
#
# 模块仍完全沿用 build-nginx.sh 的模板 (Linux 全部外部模块 + Lua/stream-lua +
# brotli + vts + sts + cache_purge + echo + mod_zip + dav-ext + fancyindex +
# http_v3/xslt/QUIC 等), 只补上 BT 有而模板没有的两个模块:
#   - nginx-sticky-module-ng    会话保持 (上游默认分支, 构建时自动打 nginx 1.29+ 兼容补丁)
#   - http_image_filter_module  图片裁剪 (静态链入 libgd + libjpeg-turbo + libpng,
#                               依赖由 `build-libs.sh gd` 预先编到 $LIBS_PREFIX)
#
# 与 BT configure 参数的差异 (有意, 不照搬):
#   --with-ipv6                nginx 1.11 起已移除该选项, 传入会直接报 invalid option
#   --with-pcre=pcre-8.43      模板统一用 PCRE2 (--with-pcre-jit), 性能与维护性更好
#   --with-openssl=.../openssl 模板统一用 openssl-<OPENSSL_VER>, 启用 TLS1.3 + 原生 QUIC
#   --with-ld-opt=-ljemalloc   模板统一静态链接 mimalloc (与其它平台产物一致)
#   --with-ld-opt=-Wl,-E       模板已按平台自动处理静态链接参数
#
# 用法:
#   ./scripts/build-nginx-bt.sh                    # 默认 BT 布局
#   PREFIX=/www/server/nginx NGINX_USER=www NGINX_GROUP=www ./scripts/build-nginx-bt.sh
#   WITH_STICKY=0 ./scripts/build-nginx-bt.sh      # 临时不带 sticky
#   WITH_IMAGE_FILTER=0 ./scripts/build-nginx-bt.sh # 临时不带 image_filter
#
# image_filter 为全静态编入: 首次构建前先准备静态依赖
#   bash scripts/build-libs.sh gd
# (CI 的 ci-prepare.sh 已自动执行; 本机需手动跑一次)
#
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

export PREFIX="${PREFIX:-/www/server/nginx}"
export NGINX_USER="${NGINX_USER:-www}"
export NGINX_GROUP="${NGINX_GROUP:-www}"
export WITH_STICKY="${WITH_STICKY:-1}"
export WITH_IMAGE_FILTER="${WITH_IMAGE_FILTER:-1}"

echo "==> 宝塔布局: prefix=$PREFIX user=$NGINX_USER group=$NGINX_GROUP"
echo "==> 可选模块: sticky=$WITH_STICKY image_filter=$WITH_IMAGE_FILTER"
exec bash "$SCRIPT_DIR/build-nginx.sh" "$@"
