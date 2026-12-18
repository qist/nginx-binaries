#!/usr/bin/env bash
#
# build-nginx.sh - 完整编译 nginx (整合原 build-nginx.yml 的全部第三方模块 + lua 支持)
#
# 设计:
#   - 原 yml 里分散在各平台 step 的 ./auto/configure 参数, 全部整合到本脚本 (只增不删)
#   - CI 各 step / 本机 统一调用本脚本, 仅通过环境变量传入路径前缀, 不重复写编译参数
#   - 平台差异 (Linux / macOS) 在脚本内处理:
#       * 静态链接: Linux 用 -Wl,-Bstatic ... -Wl,-Bdynamic; macOS 用 -Wl,-force_load /path/lib.a
#       * 并发:     Linux 用 nproc; macOS 用 sysctl -n hw.ncpu
#       * 链接检查: Linux 用 ldd; macOS 用 otool -L
#
# 关键路径约定 (CI 与本机通用):
#   $ROOT            仓库根目录 (脚本上两级)
#   $WORK            = $ROOT/work  (luajit / mimalloc / lua 生态 落在此)
#   $SRC             nginx 源码目录 (CI 内通常为 $ROOT/nginx, 本机为 $WORK/nginx-$VER)
#   第三方模块目录  位于 $ROOT 下 (simplresty/ngx_devel_kit, set-misc, ..., lua-nginx-module, ndk-lua)
#   OpenSSL 源码     $ROOT/openssl-$OPENSSL_VER (nginx 用相对 ../openssl-$OPENSSL_VER)
#
# 用法:
#   ./build-nginx.sh                完整编译 (依赖已就绪)
#   PREFIX=/workspace ./build-nginx.sh   CI docker 内, 把 libs 前缀指向 /workspace
#   CLEAN_ENV=1 ./build-nginx.sh    本机绕过 safe-delete 的 rm 包装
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

# ---------- 路径 ----------
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${WORK:-$ROOT/work}"
NGINX_VER="${NGINX_VER:-1.31.9}"
OPENSSL_VER="${OPENSSL_VER:-3.5.9}"

# 安装布局 (默认空 prefix + nginx 用户, 保持 build-nginx.sh 原有可搬迁 tarball 行为;
# build-nginx-bt.sh 会覆盖成宝塔布局: /www/server/nginx + www 用户)
PREFIX="${PREFIX:-}"
NGINX_USER="${NGINX_USER:-nginx}"
NGINX_GROUP="${NGINX_GROUP:-nginx}"
# 可选模块开关 (sticky / image_filter 默认全局编入)
WITH_STICKY="${WITH_STICKY:-1}"
WITH_IMAGE_FILTER="${WITH_IMAGE_FILTER:-1}"

# 第三方模块源码所在根目录 (CI docker 内为 /workspace, 直编 / macos 为 $GITHUB_WORKSPACE, 本机为 $ROOT)
MODULE_ROOT="${MODULE_ROOT:-$ROOT}"
# 依赖库 (pcre2/zlib/xz/libxml2/libxslt) 安装前缀; CI docker 用 /workspace/libs, 直编用 $GITHUB_WORKSPACE/libs
LIBS_PREFIX="${LIBS_PREFIX:-$WORK/libs}"

LUAJIT_LIB="$WORK/luajit/usr/local/lib"
LUAJIT_INC="$WORK/luajit/usr/local/include/luajit-2.1"
# mimalloc 安装路径在不同平台/版本下可能是 lib/ 或 lib64/, 且带 mimalloc-<ver> 子目录,
# 用 glob 动态定位 libmimalloc.a 所在目录, 避免硬编码 lib/ 导致 -L 找不到 .a
MIMALLOC_LIB="$(ls -d "$WORK"/mimalloc/lib*/mimalloc-2.1 2>/dev/null | head -1)"
if [ -z "$MIMALLOC_LIB" ]; then
  MIMALLOC_LIB="$(dirname "$(ls "$WORK"/mimalloc/lib*/libmimalloc.a 2>/dev/null | head -1)")"
fi
[ -z "$MIMALLOC_LIB" ] && MIMALLOC_LIB="$WORK/mimalloc/lib"
LUA_ROOT="$WORK/lua"

# nginx 源码目录: 优先用 $ROOT/nginx (CI), 否则本机 $WORK/nginx-$VER
# nginx 源码: 优先 $WORK/nginx-$NGINX_VER (官方 tarball, 自带 ./configure)
# 注: ci-setup-deps.sh 已改用 tarball, 不再创建 $ROOT/nginx
if [ -f "$WORK/nginx-$NGINX_VER/configure" ]; then
  SRC="$WORK/nginx-$NGINX_VER"
elif [ -d "$ROOT/nginx" ]; then
  SRC="$ROOT/nginx"
else
  SRC="$WORK/nginx-$NGINX_VER"
fi
echo "==> ROOT=$ROOT | WORK=$WORK | SRC=$SRC"
echo "==> MODULE_ROOT=$MODULE_ROOT | LIBS_PREFIX=$LIBS_PREFIX"

cd "$SRC"
rm -rf objs auto/autoconf.err 2>/dev/null

# ---------- 导出给 ./configure 子进程继承的环境 ----------
export WORK LUAJIT_LIB LUAJIT_INC LUA_ROOT
export PKG_CONFIG_PATH="$LIBS_PREFIX/lib/pkgconfig:$LIBS_PREFIX/lib64/pkgconfig:$LIBS_PREFIX/lib/x86_64-linux-gnu/pkgconfig:$LIBS_PREFIX/lib/aarch64-linux-gnu/pkgconfig:${PKG_CONFIG_PATH:-}"
export C_INCLUDE_PATH="$LIBS_PREFIX/include"
export LIBRARY_PATH="$LIBS_PREFIX/lib:$LIBS_PREFIX/lib64"
export PATH="$LIBS_PREFIX/bin:$PATH"
XML_LIBS="$(pkg-config --cflags --static libxml-2.0 libxslt libexslt 2>/dev/null)"
XML_LDFLAGS="$(pkg-config --libs --static libxml-2.0 libxslt libexslt 2>/dev/null)"
export CFLAGS="$XML_LIBS"
# 注意: 不能把 $XML_LDFLAGS (-lxml2 -lxslt -lz -llzma ...) 注入 LIBS/LDFLAGS 环境变量,
# 否则 ./configure 会把它们放到 ld 命令行前面且不受 -Bstatic 控制, ld 优先链到系统 /lib64 的 .so,
# 导致 ldd 看到 libxml2.so/libz.so/liblzma.so 等动态依赖.
# XML/XSLT 库只通过下方 LD_OPT 的 -Wl,-Bstatic ... -Wl,-Bdynamic 包裹静态链入.
export LDFLAGS="-L$LIBS_PREFIX/lib"

# ---------- image_filter 静态依赖定位 (libgd + jpeg + png 全部 .a) ----------
IMAGE_FILTER_OPT=""
GD_STATIC_LIBS=""
if [ "$WITH_IMAGE_FILTER" = "1" ]; then
  GD_A="$(ls "$LIBS_PREFIX"/lib*/libgd.a 2>/dev/null | head -1)"
  JPEG_A="$(ls "$LIBS_PREFIX"/lib*/libjpeg.a 2>/dev/null | head -1)"
  PNG_A="$(ls "$LIBS_PREFIX"/lib*/libpng.a 2>/dev/null | head -1)"
  if [ -n "$GD_A" ] && [ -n "$JPEG_A" ] && [ -n "$PNG_A" ] && [ -f "$LIBS_PREFIX/include/gd.h" ]; then
    IMAGE_FILTER_OPT="--with-http_image_filter_module"
    # 顺序: libgd -> libjpeg/libpng, 最后由 libz.a 收尾 (在 -Bstatic 区间内)
    GD_STATIC_LIBS="$GD_A $JPEG_A $PNG_A"
    echo "==> image_filter: 静态 libgd ($GD_A)"
  else
    echo "!! WITH_IMAGE_FILTER=1 但 $LIBS_PREFIX 缺少静态 libgd/libjpeg/libpng 或 gd.h" >&2
    echo "   先执行: LIBS_PREFIX=$LIBS_PREFIX bash scripts/build-libs.sh gd" >&2
    echo "   或设 WITH_IMAGE_FILTER=0 关闭该模块" >&2
    exit 1
  fi
fi

# ---------- 平台相关链接参数 (LuaJIT + mimalloc 静态编入) ----------
if [ "$PLATFORM" = "macos" ]; then
  # macOS (ld64): 不用 -Bstatic。
  # 关键坑: configure 阶段会对 --with-ld-opt 做一次"空程序"链接测试。
  #   - mimalloc(MI_OVERRIDE) 定义了强符号 malloc/free/calloc/realloc, 若用
  #     -Wl,-force_load 强塞进测试程序, 会与系统 libc 的 malloc 重定义 -> 链接失败 ->
  #     ./configure 报 "the invalid value in --with-ld-opt"。
  #   - libxml2/libxslt 依赖 iconv, 强塞也会因缺 -liconv 报 undefined。
  # 故 macOS 对 mimalloc/xml 改用"按需"链接 (-lxxx), 仅 luajit 用 -force_load
  # (luajit 不与系统符号冲突, 且 lua 模块需强制纳入其所有符号)。
  LD_OPT="-L$LUAJIT_LIB -L$MIMALLOC_LIB"
  LD_OPT="$LD_OPT -Wl,-force_load,$LUAJIT_LIB/libluajit-5.1.a"
  LD_OPT="$LD_OPT -lmimalloc $GD_STATIC_LIBS -lexslt -lxslt -lxml2 -lz -liconv"
  # macOS 编译额外屏蔽若干告警
  CC_WARN="-Wno-pragma-pack -Wno-unused-but-set-variable -Wno-incompatible-pointer-types -Wno-compare-distinct-pointer-types"
else
  # Linux: -Bstatic 包住静态库, -Bdynamic 收尾
  LD_OPT="-L$LUAJIT_LIB -L$MIMALLOC_LIB -Wl,-Bstatic -lluajit-5.1 -lmimalloc -Wl,-Bdynamic"
  CC_WARN=""
fi
CC_OPT="-g -O2 -fstack-protector-strong -Wformat -Werror=format-security -Wno-deprecated-declarations -fno-strict-aliasing -D_FORTIFY_SOURCE=2 --param=ssp-buffer-size=4 -DTCP_FASTOPEN=23 -fPIC -Wno-cast-function-type $CC_WARN -I$LUAJIT_INC $XML_LIBS"
# 关键: XML/XSLT/zlib 的静态库 (libxml2.a/libxslt.a/libexslt.a/libz.a) 已编入 work/libs,
# 但 pkg-config --static 输出的 -lexslt -lxslt -lxml2 -lz 落在 -Bdynamic 之后会变成动态链接.
# 必须用 -Wl,-Bstatic 包裹, 否则 ldd 会看到 libxml2.so/libz.so 等动态依赖 (与发布版全静态不符).
# 关键: nginx 的 xslt 模块 configure 脚本(auto/lib/libxslt/conf)会用系统 pkg-config 把
#   -lxml2 -lxslt -lexslt 追加到 CORE_LIBS, 且这段在 --with-ld-opt 之后、不受下面的 -Bstatic 控制,
#   导致 ld 默认 -Bdynamic 命中系统 /lib64/libxml2.so.2 (进而拖入 libz.so.1 / liblzma.so.5).
# 修复: 这里用「绝对路径 .a」显式静态链入 xml2/xslt/exslt/z, 并加 --as-needed,
#   使 CORE_LIBS 里重复出现的 -lxml2 因符号已满足且 as-needed 而不再写入系统动态依赖.
XML_LIB_DIR="$LIBS_PREFIX/lib"
if [ "$PLATFORM" = "macos" ]; then
  # macOS: XML 库已在上方 LD_OPT 用 -lexslt -lxslt -lxml2 -lz -liconv 按需静态链入
  # (ld64 对 -lxxx 指向的 .a 默认静态链接), 此处不再重复追加, 以免 configure 空链接
  # 测试因强塞 libxml2.a 缺 -liconv 而失败。
  :
else
  # Linux: 用 -Bstatic 包裹静态库, -Bdynamic 收尾 (避免命中系统 .so)
  LD_OPT="$LD_OPT -Wl,--as-needed -Wl,-z,relro -Wl,-z,now -Wl,-Bstatic"
  LD_OPT="$LD_OPT $GD_STATIC_LIBS $XML_LIB_DIR/libexslt.a $XML_LIB_DIR/libxslt.a $XML_LIB_DIR/libxml2.a $XML_LIB_DIR/libz.a"
  LD_OPT="$LD_OPT -Wl,-Bdynamic -lm"
fi

# ---------- 补丁 (nginx_upstream_check_module 对 nginx 1.20.1+ 的 patch) ----------
# 注意:
#   1) patch 会给 nginx 核心注入 upsync 依赖的
#      ngx_http_upstream_check_add/delete_dynamic_peer 符号, 以及给
#      ngx_http_upstream_rr_peer_s 增加 check_index 字段; 必须成功打上,
#      否则 upsync 编译报 "no member named 'check_index'"。
#   2) 幂等判据改为: 直接检查 patch 注入的标志 (header 里是否存在 check_index 字段),
#      而不是用 "patch -R --dry-run" 探测 —— 因为 --fuzz=5 在 nginx 1.31.x 上对
#      干净源码做 reverse dry-run 也会"成功"匹配, 导致误判为"已应用"而跳过 patch。
RR_H="$SRC/src/http/ngx_http_upstream_round_robin.h"
if [ -d "$MODULE_ROOT/nginx_upstream_check_module" ]; then
  PATCH_FILE="$MODULE_ROOT/nginx_upstream_check_module/check_1.20.1+.patch"
  if [ -f "$PATCH_FILE" ]; then
    if grep -q "check_index" "$RR_H" 2>/dev/null; then
      echo "==> nginx_upstream_check patch 已应用 (header 含 check_index), 跳过"
    else
      echo "==> 应用 nginx_upstream_check patch"
      # 优先按仓库 README 的干净打法 (patch -p1); 仅当冲突时回退到 --fuzz=5。
      if patch -p1 < "$PATCH_FILE" 2>/dev/null; then
        :
      else
        echo "    干净打失败, 回退 --fuzz=5"
        patch -p1 --fuzz=5 < "$PATCH_FILE"
      fi
      # 校验: patch 必须成功注入 check_index, 否则 upsync 编译会报
      # "no member named 'check_index'"。未注入则明确失败, 不再静默跳过。
      if ! grep -q "check_index" "$RR_H" 2>/dev/null; then
        echo "!! nginx_upstream_check patch 未能注入 check_index 字段, 中止" >&2
        exit 1
      fi
      echo "==> check_index 注入成功"
    fi
  fi
fi

# ---------- 补丁 (stream proxy_protocol 支持变量：按 SNI 选择 v1/v2/off) ----------
# 逻辑与 apps/fhs 变体共用 scripts/apply-nginx-patches.sh：
#   - 已应用则跳过；< 1.31.4 默认报错（ALLOW_UNPATCHED=1 才跳过）；
#   - 必须 --fuzz=0 干净应用，失败立即中止构建。
bash "$ROOT/scripts/apply-nginx-patches.sh" "$SRC" "$NGINX_VER"
if grep -q "proxy_protocol_var" "$SRC/src/stream/ngx_stream_proxy_module.c" 2>/dev/null; then
  # 能力标记：面板/运维可用 `nginx -V 2>&1 | grep NGX_STREAM_PP_VAR` 判断是否支持
  CC_OPT="$CC_OPT -DNGX_STREAM_PP_VAR"
fi

# ---------- 可选模块 (宝塔布局补齐, 默认不启用) ----------
EXTRA_MODULE_OPT=""
if [ "$WITH_STICKY" = "1" ]; then
  STICKY_DIR="$MODULE_ROOT/nginx-sticky-module-ng"
  if [ ! -d "$STICKY_DIR" ]; then
    echo "==> 拉取 nginx-sticky-module-ng"
    git clone --depth=1 https://github.com/Refinitiv/nginx-sticky-module-ng.git "$STICKY_DIR"
  fi
  # nginx >= 1.29 重构了 cookie 头解析 (headers_in.cookie / 多一个 request 参数),
  # 上游 sticky 模块仍用旧 API; 打兼容补丁后再编译 (幂等: 只在旧 API 存在时打)
  if grep -q 'headers_in\.cookies' "$STICKY_DIR/ngx_http_sticky_module.c" 2>/dev/null; then
    echo "==> 应用 nginx-sticky-module-ng 兼容补丁 (nginx 1.29+ cookie API)"
    patch -p1 -d "$STICKY_DIR" < "$ROOT/patches/nginx-sticky-module-ng.patch"
  fi
  EXTRA_MODULE_OPT="--add-module=$STICKY_DIR"
fi

# ---------- configure (整合 yml 全部模块, 只增不删) ----------
# file AIO 仅在 Linux/FreeBSD 可用; macOS 无 AIO 支持, configure 会直接报
# "no supported file AIO was found" 并退出, 故 macOS 不传 --with-file-aio。
if [ "$PLATFORM" = "macos" ]; then
  FILE_AIO_OPT=""
else
  FILE_AIO_OPT="--with-file-aio"
fi
echo "==> configure nginx ($PLATFORM)"
# 空 prefix 时生成 --prefix= (可搬迁 tarball 行为); 指定后按绝对路径安装
if [ -n "$PREFIX" ]; then PREFIX_OPT="--prefix=$PREFIX"; SBIN_OPT="--sbin-path=sbin/nginx"; else PREFIX_OPT="--prefix="; SBIN_OPT="--sbin-path=nginx"; fi
./configure \
  $PREFIX_OPT \
  --conf-path=conf/nginx.conf \
  --pid-path=logs/nginx.pid \
  --http-log-path=logs/access.log \
  --error-log-path=logs/error.log \
  $SBIN_OPT \
  --http-client-body-temp-path=temp/client_body_temp \
  --http-proxy-temp-path=temp/proxy_temp \
  --http-fastcgi-temp-path=temp/fastcgi_temp \
  --http-scgi-temp-path=temp/scgi_temp \
  --http-uwsgi-temp-path=temp/uwsgi_temp \
  --user="$NGINX_USER" \
  --group="$NGINX_GROUP" \
  --with-compat \
  --with-pcre="$MODULE_ROOT/pcre2" \
  --with-zlib="$MODULE_ROOT/zlib" \
  --with-pcre-jit \
  --with-http_ssl_module \
  --with-http_stub_status_module \
  --with-http_realip_module \
  --with-http_auth_request_module \
  --with-http_addition_module \
  --with-http_gzip_static_module \
  --with-http_sub_module \
  --with-http_v2_module \
  --with-stream \
  --with-debug \
  --with-stream_ssl_module \
  --with-stream_realip_module \
  --with-stream_ssl_preread_module \
  --with-threads \
  --with-http_secure_link_module \
  --with-http_gunzip_module \
  --with-http_dav_module \
  --with-http_flv_module \
  --with-http_mp4_module \
  --with-http_random_index_module \
  --with-http_slice_module \
  --with-mail \
  --with-mail_ssl_module \
  $FILE_AIO_OPT \
  --with-http_v3_module \
  --with-http_xslt_module \
  --with-openssl-opt=enable-tls1_3 \
  --with-openssl="$MODULE_ROOT/openssl-$OPENSSL_VER" \
  --add-module="$MODULE_ROOT/ngx_devel_kit" \
  --add-module="$MODULE_ROOT/set-misc-nginx-module" \
  --add-module="$MODULE_ROOT/ngx_http_substitutions_filter_module" \
  --add-module="$MODULE_ROOT/nginx-http-auth-digest" \
  --add-module="$MODULE_ROOT/nginx_upstream_check_module" \
  --add-module="$MODULE_ROOT/ngx_cache_purge" \
  --add-module="$MODULE_ROOT/nginx-upsync-module" \
  --add-module="$MODULE_ROOT/echo-nginx-module" \
  --add-module="$MODULE_ROOT/mod_zip" \
  --add-module="$MODULE_ROOT/nginx-upstream-dynamic-servers" \
  --add-module="$MODULE_ROOT/headers-more-nginx-module" \
  --add-module="$MODULE_ROOT/nginx-module-vts" \
  --add-module="$MODULE_ROOT/nginx-dav-ext-module" \
  --add-module="$MODULE_ROOT/ngx_brotli" \
  --add-module="$MODULE_ROOT/ngx-fancyindex" \
  --add-module="$MODULE_ROOT/nginx-module-sts" \
  --add-module="$MODULE_ROOT/nginx-module-stream-sts" \
  --add-module="$MODULE_ROOT/lua-nginx-module" \
  --add-module="$MODULE_ROOT/stream-lua-nginx-module" \
  --add-module="$MODULE_ROOT/lua-upstream-nginx-module" \
  $IMAGE_FILTER_OPT \
  $EXTRA_MODULE_OPT \
  --with-cc-opt="$CC_OPT" \
  --with-ld-opt="$LD_OPT"

# ---------- 确保 NDK 的 ndk_config.h 已生成 ----------
# 现象: vision5/ngx_devel_kit 的 config 脚本仅定义 ndk_generate_files() 却偶发不调用,
#       导致 ./configure 阶段可能不生成 ndk_config.h, make 时 ndk.h 报 "No such file or directory"。
# 这里在 configure 结束后强制用 NDK 自带的 auto/build 生成, 输出到 nginx objs 的 addon/ndk
# (ndk.h 的 #include <ndk_config.h> 搜索路径之一), 同时复制到 NDK 自己的 objs 作为兜底。
if [ -d "$MODULE_ROOT/ngx_devel_kit" ] && [ -f "$MODULE_ROOT/ngx_devel_kit/auto/build" ]; then
  echo "==> 预生成 NDK ndk_config.h"
  NDK_OUT="$SRC/objs/addon/ndk"
  mkdir -p "$NDK_OUT" "$MODULE_ROOT/ngx_devel_kit/objs"
  # auto/build 第1个参数必须是 nginx 源码根目录 ($SRC), 第2个为输出目录 (绝对路径)
  bash "$MODULE_ROOT/ngx_devel_kit/auto/build" "$SRC" "$NDK_OUT" \
    || { echo "    [!] ndk_config.h 生成失败"; exit 1; }
  cp -f "$NDK_OUT/ndk_config.h" "$MODULE_ROOT/ngx_devel_kit/objs/ndk_config.h" 2>/dev/null || true
  echo "    ndk_config.h: $(ls "$NDK_OUT/ndk_config.h")"
else
  echo "    [!] 未找到 ngx_devel_kit/auto/build, 跳过 ndk_config.h 预生成"
fi

# ---------- 编译 ----------
echo "==> make -j$NPROC"
if [ "${CLEAN_ENV:-0}" = "1" ]; then
  env -i PATH=/usr/bin:/bin:/usr/local/bin:/usr/sbin:/sbin \
          HOME="$HOME" CC="${CC:-gcc}" CXX="${CXX:-g++}" \
          PKG_CONFIG_PATH="$PKG_CONFIG_PATH" C_INCLUDE_PATH="$C_INCLUDE_PATH" \
          LIBRARY_PATH="$LIBRARY_PATH" LDFLAGS="$LDFLAGS" CFLAGS="$CFLAGS" LIBS="$LIBS" \
          MAKEFLAGS="-j$NPROC" make
else
  make -j"$NPROC"
fi

echo "==> 二进制: $SRC/objs/nginx"
echo "==> 链接检查:"
LDD objs/nginx | grep -E "ssl|crypto|luajit|mimalloc" && echo "    ⚠️ 仍有动态依赖" || echo "    ✅ 全部静态编入"

# 提示 lua_package_path 配置
echo
echo "==> nginx.conf 需包含:"
echo "   lua_package_path \"$LUA_ROOT/?.lua;$LUA_ROOT/?/init.lua;$LUA_ROOT/nginxguard/?.lua;$LUAJIT_LIB/../share/lua/5.1/?.lua;;\";"
echo "   # WAF 挂载示例:"
echo "   #   init_by_lua_file $LUA_ROOT/nginxguard/init.lua;"
echo "   #   access_by_lua_file $LUA_ROOT/nginxguard/access.lua;"

# ---------- 功能冒烟 (stream pp-var) ----------
# 只做“编译过”不够：补丁打歪时 nginx -t 仍可能通过，必须抓后端首包验证。
# 但打包产物的 nginx 带 lua/mimalloc 等一大堆模块，在 CI runner 上未必能启动
# （与补丁无关），所以默认不在打包流程里跑；改由 build-nginx.yml 的
# smoke-patch 任务用最小构建（仅 stream）跑同一套断言。
# 需要本地对产物做冒烟时显式 RUN_SMOKE_TESTS=1。
if [ "${RUN_SMOKE_TESTS:-0}" = "1" ] && [ -x "$ROOT/tests/stream_pp_var.sh" ]; then
  if command -v python3 >/dev/null 2>&1; then
    echo "==> 冒烟测试: stream proxy_protocol 变量"
    "$ROOT/tests/stream_pp_var.sh" "$SRC/objs/nginx"
  else
    echo "==> 跳过冒烟测试 (无 python3，请在 CI runner 上单独执行 tests/stream_pp_var.sh)"
  fi
fi
