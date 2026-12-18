#!/usr/bin/env bash
#
# build-libs.sh - 准备 nginx 编译所需的全部依赖 (Linux / macOS 通用)
#
# 产出 (都在 $WORK 下):
#   openssl-<ver>/      官方 OpenSSL 源码  (由 nginx --with-openssl 编译, 静态链入)
#   luajit/             LuaJIT 静态库 + 头文件 (+ 默认 share/lua)
#   mimalloc/           mimalloc 静态库 (override 模式接管 malloc/free)
#   libs/               image_filter 静态依赖: libgd.a + libjpeg.a + libpng.a + gd.h
#   lua/                纯 lua 生态根目录:
#                        cjson.lua  (纯 lua 垫片, 内部用 dkjson, 满足 require("cjson"))
#                        dkjson.lua
#                        socket.lua (纯 lua 占位, 在 nginx 内桥接 ngx.socket)
#                        resty/...  (lua-resty-* 生态全部纯 lua)
#                        nginxguard/...  (qist/nginxguard 纯 lua 防火墙)
#
# 设计要点:
#   * 不编译任何 lua C 扩展 —— lua-cjson / luasocket 都是纯 lua 实现, 跨平台一致
#   * mimalloc 自动 cmake 编译, 不再依赖外部预构建
#   * 平台差异在此脚本内处理, CI 与本机复用同一份逻辑
#
set -e

# ---------- 平台检测 ----------
OS="$(uname -s)"
if [ "$OS" = "Darwin" ]; then
  PLATFORM="macos"
  NPROC="$(sysctl -n hw.ncpu)"
  LDD() { otool -L "$1"; }
else
  PLATFORM="linux"
  NPROC="$(nproc)"
  LDD() { ldd "$1"; }
fi
echo "==> 平台: $PLATFORM | NPROC=$NPROC"

# ---------- 可调参数 ----------
NGINX_VER="${NGINX_VER:-1.31.3}"
# OpenSSL 版本策略: 3.5 LTS 分支最新 patch 自动累加 (LTS 支持到 2030-04; CI 由
# ci-build.sh 动态解析, 此处默认为已知良好版本兜底)。4.x 不跟随: 4.0.x/4.1.0 受
# CVE-2026-121481 (EVP_EncodeBlock 堆溢出); 3.6 系列已 EOL。3.5.10 发布后自动带上
# 2026-11 批次 QUIC CVE-2026-84785/107494/95691/88822 及 Low CVE-2026-107493/124709/35190
OPENSSL_VER="${OPENSSL_VER:-3.5.9}"
OPENSSL_REPO="https://github.com/openssl/openssl.git"
LUAJIT_REPO="https://github.com/openresty/luajit2.git"
MIMALLOC_REPO="https://github.com/microsoft/mimalloc.git"
MIMALLOC_VER="${MIMALLOC_VER:-v2.1.9}"

# image_filter 静态依赖链: libgd -> libjpeg-turbo / libpng -> zlib
# 只启用 JPEG + PNG + GIF, 关闭 tiff/webp/avif/freetype/xpm (减小依赖与 CVE 面)
JPEG_TURBO_VER="${JPEG_TURBO_VER:-3.2.1}"
LIBPNG_VER="${LIBPNG_VER:-1.6.59}"
LIBGD_VER="${LIBGD_VER:-2.3.3}"
# libjpeg-turbo 的 x86 SIMD 需要 nasm >= 2.13 (CentOS7 源只有 2.10, 自动源码构建)
NASM_VER="${NASM_VER:-2.16.03}"
JPEG_TURBO_REPO="https://github.com/libjpeg-turbo/libjpeg-turbo.git"
LIBPNG_REPO="https://github.com/pnggroup/libpng.git"
LIBGD_REPO="https://github.com/libgd/libgd.git"

LNM_REPO="https://github.com/openresty/lua-nginx-module.git"
NDK_REPO="https://github.com/vision5/ngx_devel_kit.git"

# 纯 lua resty 生态清单已抽至 scripts/install-lua-ecosystem.sh (Linux/Windows 共用)

# ---------- 路径 ----------
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORK="${WORK:-$ROOT/work}"
# 依赖库安装前缀, 与 ci-setup-deps.sh / build-nginx.sh 保持一致
LIBS_PREFIX="${LIBS_PREFIX:-$WORK/libs}"

# 代理: 默认 github.com 直连 (CI 假设 github 畅通, git clone 不绕代理)。
# GITHUB_VIA_PROXY=1 时不清理 git 代理配置, clone 走 https_proxy 环境变量
# (本地/国内网络 github 直连不稳定时使用, 如 2.186 docker 实测)。
if [ "${GITHUB_VIA_PROXY:-0}" != "1" ]; then
  git config --global --unset http.proxy 2>/dev/null || true
  git config --global --unset https.proxy 2>/dev/null || true
  git config --global http.https://github.com.proxy "" 2>/dev/null || true
fi
mkdir -p "$WORK"
LUA_ROOT="$WORK/lua"
LUAJIT_DIR="$WORK/luajit"

echo "==> 工作目录: $WORK"
echo "==> lua 生态根: $LUA_ROOT"

# ---------- 干净环境 (仅本机 safe-delete 场景需要, CI 不启用) ----------
# 本机 shell 里 `rm` 被 safe-delete 包装会导致 make 删除 .tmp 失败; env -i 可绕过。
# CI (GitHub Actions) 不存在此问题, 设 CLEAN_ENV=1 才启用。
run() {
  if [ "${CLEAN_ENV:-0}" = "1" ]; then
    env -i PATH=/usr/bin:/bin:/usr/local/bin:/usr/sbin:/sbin \
            HOME="$HOME" CC="${CC:-gcc}" CXX="${CXX:-g++}" \
            MAKEFLAGS="-j$NPROC" "$@"
  else
    "$@"
  fi
}

# ---------- 1. 官方 OpenSSL (仅准备源码) ----------
prep_openssl() {
  # OpenSSL 源码放仓库根同级 (与 nginx 源码目录平级), 这样
  # nginx ./configure 用相对路径 --with-openssl=../openssl-<ver> 在本地/CI 都通用
  if [ -d "$ROOT/openssl-$OPENSSL_VER" ]; then
    echo "==> [1] openssl-$OPENSSL_VER 源码已就绪，跳过"
    return
  fi
  echo "==> [1] 克隆官方 OpenSSL $OPENSSL_VER (原生 QUIC + 后量子混合组)"
  # 大仓库直连偶发网络抖动 (Unexpected end of command stream), 自动重试 3 次
  local n=0
  while :; do
    rm -rf "$ROOT/openssl-src"
    if git clone --depth=1 --branch "openssl-$OPENSSL_VER" "$OPENSSL_REPO" "$ROOT/openssl-src"; then
      break
    fi
    n=$((n+1))
    [ "$n" -ge 3 ] && { echo "!! openssl 克隆连续 3 次失败, 中止"; return 1; }
    echo "!! openssl 克隆失败, 重试 $n/3 ..."
    sleep 5
  done
  mv "$ROOT/openssl-src" "$ROOT/openssl-$OPENSSL_VER"
  echo "    版本: $($ROOT/openssl-$OPENSSL_VER/VERSION.dat 2>/dev/null | grep -E '^VERSION=' | cut -d= -f2)"
}

# ---------- 2. LuaJIT (静态) ----------
build_luajit() {
  if [ -f "$LUAJIT_DIR/usr/local/lib/libluajit-5.1.a" ]; then
    echo "==> [2] LuaJIT 已就绪，跳过"
    return
  fi
  echo "==> [2] 构建 LuaJIT (静态 + FFI)"
  rm -rf "$WORK/luajit-src"
  git clone --depth=1 "$LUAJIT_REPO" "$WORK/luajit-src"
  cd "$WORK/luajit-src"
  # macOS: luajit2 在较新 Xcode/SDK 下编译/链接需显式部署目标, 否则默认 15.0
  # 触发 syscall 兼容问题导致 make 立即失败; 旧目标 + amalg 是稳定静态编译做法。
  if [ "$(uname -s)" = "Darwin" ]; then
    export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-11.0}"
    LJ_TARGET_SYS="Darwin"
  else
    LJ_TARGET_SYS="Linux"
  fi
  run make BUILDMODE=static amalg \
    TARGET_SYS="$LJ_TARGET_SYS" \
    XCFLAGS="-DLUAJIT_ENABLE_FFI"
  rm -rf "$LUAJIT_DIR" && mkdir -p "$LUAJIT_DIR"
  run make DESTDIR="$LUAJIT_DIR" install
  echo "    LuaJIT 静态库: $(ls "$LUAJIT_DIR/usr/local/lib/libluajit-5.1.a")"
}

# ---------- 3. mimalloc (静态, override 接管 malloc) ----------
build_mimalloc() {
  # mimalloc 在 64 位系统上可能装到 lib/ 或 lib64/, 用 glob 兼容两种路径
  if ls "$WORK"/mimalloc/lib*/libmimalloc.a >/dev/null 2>&1; then
    echo "==> [3] mimalloc 已就绪，跳过"
    return
  fi
  echo "==> [3] 构建 mimalloc $MIMALLOC_VER (静态 + MI_OVERRIDE)"
  rm -rf "$WORK/mimalloc-src"
  git clone --depth=1 --branch "$MIMALLOC_VER" "$MIMALLOC_REPO" "$WORK/mimalloc-src"
  cd "$WORK/mimalloc-src"
  cmake -S . -B build \
    -DCMAKE_BUILD_TYPE=Release \
    -DMI_BUILD_STATIC=ON \
    -DMI_BUILD_SHARED=OFF \
    -DMI_BUILD_OBJECT=OFF \
    -DMI_OVERRIDE=ON \
    -DMI_BUILD_TESTS=OFF \
    -DMI_INSTALL_LIBDIR=lib \
    -DCMAKE_INSTALL_PREFIX="$WORK/mimalloc"
  cmake --build build --target mimalloc-static -j"$NPROC"
  cmake --install build
  MIMALLOC_A="$(ls "$WORK"/mimalloc/lib*/libmimalloc.a 2>/dev/null | head -1)"
  echo "    mimalloc 静态库: $MIMALLOC_A"
}

# ---------- 4. image_filter 静态依赖 (libgd + libjpeg-turbo + libpng) ----------
# nginx --with-http_image_filter_module 只需要 libgd; 这里把 libgd 及其图像解码库
# 全部编成 .a 装进 $LIBS_PREFIX, build-nginx.sh 用绝对路径静态链入, 产物不依赖
# 系统 libgd.so。只启用 JPEG + PNG + GIF (gd 内置 GIF), 关闭 tiff/webp/avif/
# freetype/fontconfig/xpm, 减少体积和 CVE 面。
ver_ge() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$1" ]; }

# 保证 x86 上有 nasm >= 2.13 (libjpeg-turbo SIMD); 不够则源码构建到 $WORK/nasm。
# arm64 用 NEON intrinsics, 不需要 nasm。失败时返回 1, 调用方关闭 SIMD 降级。
ensure_nasm() {
  case "$(uname -m)" in
    x86_64|amd64) ;;
    *) return 0 ;;
  esac
  if command -v nasm >/dev/null 2>&1; then
    local v
    v="$(nasm -v 2>/dev/null | awk '{print $3}')"
    if ver_ge "${v:-0}" "2.13"; then
      echo "    nasm $v 可用 (SIMD 开启)"
      return 0
    fi
    echo "    nasm ${v:-?} 低于 2.13, 将从源码构建 $NASM_VER"
  fi
  if [ -x "$WORK/nasm/bin/nasm" ]; then
    export PATH="$WORK/nasm/bin:$PATH"
    return 0
  fi
  echo "==> 构建 nasm $NASM_VER (libjpeg-turbo SIMD 需要 >= 2.13)"
  rm -rf "$WORK/nasm-src" "$WORK/nasm-$NASM_VER" "$WORK/nasm"
  if ! curl -fsSL --retry 3 --connect-timeout 20 -o "$WORK/nasm.tar.xz" \
       "https://www.nasm.us/pub/nasm/releasebuilds/$NASM_VER/nasm-$NASM_VER.tar.xz"; then
    echo "    !! nasm 下载失败, 关闭 SIMD"
    return 1
  fi
  if ! tar xJf "$WORK/nasm.tar.xz" -C "$WORK" \
     || ! ( cd "$WORK/nasm-$NASM_VER" && ./configure --prefix="$WORK/nasm" \
            && make -j"$NPROC" && make install ); then
    echo "    !! nasm 构建失败, 关闭 SIMD"
    return 1
  fi
  export PATH="$WORK/nasm/bin:$PATH"
}

build_image_libs() {
  if ls "$LIBS_PREFIX"/lib*/libgd.a >/dev/null 2>&1; then
    echo "==> [4] libgd 静态库已就绪，跳过"
    return
  fi
  echo "==> [4] 构建 image_filter 静态依赖 (jpeg-turbo $JPEG_TURBO_VER / libpng $LIBPNG_VER / libgd $LIBGD_VER)"
  mkdir -p "$LIBS_PREFIX"
  export PKG_CONFIG_PATH="$LIBS_PREFIX/lib/pkgconfig:$LIBS_PREFIX/lib64/pkgconfig:${PKG_CONFIG_PATH:-}"
  export C_INCLUDE_PATH="$LIBS_PREFIX/include:${C_INCLUDE_PATH:-}"
  export LIBRARY_PATH="$LIBS_PREFIX/lib:$LIBS_PREFIX/lib64:${LIBRARY_PATH:-}"
  export CPPFLAGS="-I$LIBS_PREFIX/include ${CPPFLAGS:-}"
  export LDFLAGS="-L$LIBS_PREFIX/lib -L$LIBS_PREFIX/lib64 ${LDFLAGS:-}"

  # 4.1 libjpeg-turbo (x86 无 nasm 时关 SIMD, 纯 C 也能编, 只是略慢)
  if ls "$LIBS_PREFIX"/lib*/libjpeg.a >/dev/null 2>&1; then
    echo "    libjpeg 已就绪, 跳过"
  else
  rm -rf "$WORK/jpeg-turbo-src"
  git clone --depth=1 --branch "$JPEG_TURBO_VER" "$JPEG_TURBO_REPO" "$WORK/jpeg-turbo-src"
  cd "$WORK/jpeg-turbo-src"
  JPEG_SIMD_OPT=""
  if ! ensure_nasm; then
    JPEG_SIMD_OPT="-DWITH_SIMD=0"
  elif [ "$(uname -m)" = "x86_64" ] && ! command -v nasm >/dev/null 2>&1; then
    JPEG_SIMD_OPT="-DWITH_SIMD=0"
  fi
  cmake -S . -B build -G "Unix Makefiles" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$LIBS_PREFIX" \
    -DCMAKE_INSTALL_LIBDIR=lib \
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DENABLE_SHARED=OFF -DENABLE_STATIC=ON \
    -DWITH_TURBOJPEG=OFF -DWITH_TOOLS=OFF -DWITH_TESTS=OFF \
    $JPEG_SIMD_OPT
  cmake --build build -j"$NPROC"
  cmake --install build
  fi

  # 4.2 libpng (静态, 依赖 zlib)
  if ls "$LIBS_PREFIX"/lib*/libpng.a >/dev/null 2>&1; then
    echo "    libpng 已就绪, 跳过"
  else
  rm -rf "$WORK/libpng-src"
  git clone --depth=1 --branch "v$LIBPNG_VER" "$LIBPNG_REPO" "$WORK/libpng-src"
  cd "$WORK/libpng-src"
  # git 版不带 configure; 新版 autogen.sh 只提示改用 autoreconf
  [ -x ./configure ] || autoreconf -fi
  ./configure --prefix="$LIBS_PREFIX" --disable-shared --enable-static \
    --with-zlib-prefix="$LIBS_PREFIX" CFLAGS="-O2 -fPIC"
  make -j"$NPROC" install
  fi

  # 4.3 libgd (静态; 只开 jpeg/png, gif 为内置)
  rm -rf "$WORK/libgd-src"
  git clone --depth=1 --branch "gd-$LIBGD_VER" "$LIBGD_REPO" "$WORK/libgd-src"
  cd "$WORK/libgd-src"
  cmake -S . -B build -G "Unix Makefiles" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$LIBS_PREFIX" \
    -DCMAKE_INSTALL_LIBDIR=lib \
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DCMAKE_PREFIX_PATH="$LIBS_PREFIX" \
    -DBUILD_SHARED_LIBS=OFF \
    -DBUILD_STATIC_LIBS=ON \
    -DBUILD_TESTING=OFF \
    -DENABLE_JPEG=ON -DENABLE_PNG=ON \
    -DENABLE_TIFF=OFF -DENABLE_WEBP=OFF -DENABLE_AVIF=OFF \
    -DENABLE_FREETYPE=OFF -DENABLE_FONTCONFIG=OFF -DENABLE_XPM=OFF -DENABLE_LIQ=OFF
  cmake --build build -j"$NPROC"
  cmake --install build
  echo "    libgd 静态库: $(ls "$LIBS_PREFIX"/lib*/libgd.a 2>/dev/null | head -1)"
}

# ---------- 第三方 nginx 模块 ----------
fetch_nginx_modules() {
  cd "$WORK"
  echo "==> 拉取 nginx 第三方模块"
  [ -d lua-nginx-module ] || git clone --depth=1 "$LNM_REPO" lua-nginx-module
  [ -d ngx_devel_kit ]    || git clone --depth=1 "$NDK_REPO" ngx_devel_kit
}

# ---------- 入口 ----------
case "${1:-all}" in
  clean)
    rm -rf "$WORK"
    echo "==> 已清理 $WORK"
    ;;
  all)
    prep_openssl
    build_luajit
    build_mimalloc
    build_image_libs
    bash "$SCRIPT_DIR/install-lua-ecosystem.sh" "$LUA_ROOT"
    fetch_nginx_modules
    echo "==> 依赖全部就绪"
    ;;
  openssl)   prep_openssl ;;
  luajit)    build_luajit ;;
  mimalloc)  build_mimalloc ;;
  gd|image)  build_image_libs ;;
  luavm)     bash "$SCRIPT_DIR/install-lua-ecosystem.sh" "$LUA_ROOT" ;;
  modules)   fetch_nginx_modules ;;
  *)
    echo "用法: $0 [all|openssl|luajit|mimalloc|gd|luavm|modules|clean]"
    exit 1
    ;;
esac
