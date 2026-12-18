#!/usr/bin/env bash
#
# ci-prepare.sh - 准备「非 nginx 模块」的核心依赖
#   (OpenSSL 源码 / LuaJIT / mimalloc / image_filter 静态库 libgd+jpeg+png /
#    纯 lua 生态: resty-* + dkjson shim + luasocket shim + qist/nginxguard (WAF 代码与规则, 由 install-lua-ecosystem.sh 拉取)
#
# 第三方 nginx 模块 + 系统依赖库 (pcre2/zlib/xz/libxml2/libxslt) 由 ci-setup-deps.sh 负责。
#
set -e
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
export WORK="${WORK:-$ROOT/work}"
echo "==> [ci-prepare] root=$ROOT work=$WORK"
bash "$SCRIPT_DIR/build-libs.sh" openssl
bash "$SCRIPT_DIR/build-libs.sh" luajit
bash "$SCRIPT_DIR/build-libs.sh" mimalloc
# image_filter 静态依赖 (libgd + libjpeg-turbo + libpng), Windows 不走本脚本
bash "$SCRIPT_DIR/build-libs.sh" gd
bash "$SCRIPT_DIR/build-libs.sh" luavm
echo "==> [ci-prepare] 完成"
