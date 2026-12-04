# 宝塔 nginx 平滑升级步骤（手动）

适用：把宝塔自带的 nginx 替换为 `nginx_1.31.10_bt_glibc_amd64.tar.gz`（qist/nginx-binaries BT 版），**全程不停机**。

新二进制编译参数：`--prefix=/www/server/nginx --user=www --group=www`，模块是宝塔原版
的超集（原版有的 sub/gunzip/realip/mp4/auth_request/dav/v3 全保留，额外带 lua 全家桶、
brotli、sticky、image_filter、vts、cache_purge、echo、mod_zip、dav-ext、sts 等）。
现有 conf 不用改，升级后原站照常跑。

> glibc 兼容性见 COMPATIBILITY.md（CentOS7 编译，glibc ≥ 2.17 可运行）。

---

## 0. 前置检查（1 分钟）

```bash
# 旧版本与编译参数 (留个底)
/www/server/nginx/sbin/nginx -V 2>&1 | tee /root/nginx-V-old.txt

# 旧 master pid (后面要反复用)
cat /www/server/nginx/logs/nginx.pid

# 关键: 确认旧 conf 没有动态模块加载 (我们不带 .so 动态模块)
grep -rn "load_module" /www/server/nginx/conf/ /www/server/panel/vhost/nginx/ 2>/dev/null
# 若有输出且对应 .so 是宝塔原版编译的动态模块, 先注释该行再评估, 否则升级后 reload 会失败
```

## 1. 上传解压新包 + 备份配置

```bash
# 备份 conf (里面可能有自己改过的 lua/WAF 路径, 平滑升级不动 conf, 但先留底)
cp -a /www/server/nginx/conf /root/nginx-conf-bak.$(date +%Y%m%d)
cp -a /www/server/panel/vhost/nginx /root/nginx-vhost-bak.$(date +%Y%m%d)

# 记录 conf 里实际使用的 lua 路径 (升级后核对)
grep -rnE 'lua_package_path|init_by_lua|access_by_lua|content_by_lua|lua_shared_dict' \
  /www/server/nginx/conf/nginx.conf /www/server/panel/vhost/nginx/ 2>/dev/null | head -20

# 上传解压
mkdir -p /root/nginx-up
tar xzf nginx_1.31.10_bt_glibc_amd64.tar.gz -C /root/nginx-up
# 新二进制: /root/nginx-up/nginx/nginx (包内根目录就叫 nginx, 宝塔在 sbin/ 下, 见第 3 步)
```

> 注意: 包内 `lua/` 是我们自带的 lua 生态 + WAF。conf 里已有自定义 lua 路径时，
> 不要盲目把它拷到 `<prefix>/lua` 覆盖同名文件，先对照上面 grep 出的路径。

## 2. 用新二进制验证现有配置（不影响运行中的服务）

```bash
/root/nginx-up/nginx/nginx -t -c /www/server/nginx/conf/nginx.conf
```

- `syntax is ok / test is successful` → 继续
- 报 `unknown directive` → 说明站点 conf 用了新包没有的模块，**先停下**反馈，不要硬升
- 报 `mkdir() ".../temp/xxx_temp" failed (2: No such file or directory)` → 机器上
  缺 temp 目录（mkdir 非递归），补齐后重测:
  ```bash
  grep -n 'temp_path' /www/server/nginx/conf/nginx.conf     # 看 conf 实际用了哪些
  mkdir -p /www/server/nginx/temp/{client_body_temp,proxy_temp,fastcgi_temp,uwsgi_temp,scgi_temp}
  chown -R www:www /www/server/nginx/temp
  ```

## 3. 备份旧二进制，替换为新二进制

```bash
# 注意: 旧二进制正在被运行中的进程执行, 直接 cp 覆盖会报 "Text file busy";
# 必须先用 mv 改名腾出路径 (rename 不动 inode, 旧进程继续用旧文件跑, 不受影响)
mv /www/server/nginx/sbin/nginx /www/server/nginx/sbin/nginx.$(date +%Y%m%d)
cp /tmp/nginx/nginx /www/server/nginx/sbin/nginx
chown root:root /www/server/nginx/sbin/nginx && chmod 755 /www/server/nginx/sbin/nginx

# 确认路径上的二进制已是新版 (此时运行中的还是旧进程, 内存里跑着旧代码)
# mv 出来的 nginx.日期 就是回滚备份, 无需再单独 cp 一份
/www/server/nginx/sbin/nginx -v
```

## 4. USR2：拉起新 master（新旧并存）

```bash
OLD=$(cat /www/server/nginx/logs/nginx.pid)
kill -USR2 $OLD
sleep 2

# 确认双 master 并存:
ps -ef | grep '[n]ginx: master'          # 应看到两个 master
ls -l /www/server/nginx/logs/nginx.pid*  # nginx.pid(新) + nginx.pid.oldbin(旧)
tail -3 /www/server/nginx/logs/error.log # "start new worker process..." 持续输出
```

## 5. WINCH：让旧 worker 优雅退出

```bash
kill -WINCH $OLD
# 旧 worker 处理完手头连接后逐个退出; 有长连接/WebSocket 挂着会等它们自然结束
watch -n1 'ps -ef | grep "[n]ginx: worker" | wc -l'
```

## 6. 验证新进程服务正常

```bash
curl -sI http://127.0.0.1/ | head -3     # 各站点域名也各打一下
tail -f /www/server/nginx/logs/error.log # 无新报错
ps -ef | grep '[n]ginx: worker'          # worker 都是 pid.oldbin 那个新 master 的子进程
```

## 7. QUIT：旧 master 退出，升级完成

```bash
kill -QUIT $OLD
sleep 1
ps -ef | grep '[n]ginx: master'          # 只剩一个 master
ls /www/server/nginx/logs/ | grep oldbin # .oldbin pid 文件自动消失
/www/server/nginx/sbin/nginx -V          # 确认已是 1.31.10
```

宝塔面板里 nginx 状态照常显示（面板读 pid 文件，此时已指向新 master），
面板的「重载/平滑重启」以后照常用。

---

## 回滚（升级后发现问题时）

```bash
# 1. 先把旧二进制还原到路径上 (HUP 时旧 master 会按路径重新拉 worker)
#    新 master 可能还在执行新二进制, 直接 cp 覆盖同样会 "Text file busy",
#    先把新二进制 mv 走再放回旧版:
mv /www/server/nginx/sbin/nginx /www/server/nginx/sbin/nginx.new.broken
cp /www/server/nginx/sbin/nginx.20261204 /www/server/nginx/sbin/nginx

# 2. 结束新 master, 旧 master 重新拉起 worker
kill -QUIT $(cat /www/server/nginx/logs/nginx.pid)
kill -HUP  $(cat /www/server/nginx/logs/nginx.pid.oldbin)
```

## 注意事项

- **不要跳过第 2 步**：`-t` 是唯一能在不影响线上时发现 conf 兼容问题的手段
- 长连接较多的站点，第 5 步旧 worker 退出会慢，属正常；实在有僵死连接最后可
  `kill -TERM $OLD` 强收（会断掉还挂在旧 worker 上的连接）
- 升级完成后想启用 WAF / lua / sticky / image_filter：参考包内
  `conf/nginx.bt.lua.conf`（lua 按 `<prefix>/lua/waf` 布局，规则目录自适配已内置）
- WAF 日志目录权限：`logs/` 需 www 可写（`chown www:www /www/server/nginx/logs`）
- 整个过程 BT 面板无需操作；面板里的「nginx 重启」随时可用（会走 stop/start）
