# Lighttpd notes

`install.sh` 会自动配置 Lighttpd（Debian/Ubuntu）：

- 把 `server.port` 设为面板端口（只改一次，避免重复 `server.port` 报错）。
- 启用 `mod_alias`，并把 `/vnstat/` 指向已安装的 web 路径。
- 启用 `mod_cgi`（Debian 的 `10-cgi.conf`，`cgi.assign` 只允许 `.cgi`）。
- 写入 `50-vnstat-alias.conf`（本项目配置）与 `51-vnstat-root-redirect.conf`（`/` → `/vnstat/`）。

## 数据文件为什么不在 Web 目录里

生成的统计数据（`vnstat.json`、`summary.txt`、各 PNG 等）**不在** `/var/www/vnstat-web/`，
而是放在 `/var/lib/vnstat-web/data/`。该目录不在任何 HTTP alias 下，
只有 `cgi-bin/vnstat-web-data.cgi` 会读取，并且要求有效会话。

`50-vnstat-alias.conf` 里另有一条 `url.access-deny` 兜底规则，
同时覆盖根路径和 `/vnstat/` 两种写法，防止历史遗留文件被直接取到。

## 想手动改

参考 `lighttpd/vnstat-web.conf`。**不要**使用 `cgi.assign = ( "" => "" )`：
那会把 `/cgi-bin/` 下所有请求都当 CGI 执行。

## 关于端口

`install.sh` 会把安装前的 `lighttpd.conf` 备份到
`/etc/lighttpd/lighttpd.conf.vnstat-web-orig`（仅当原配置能通过 `lighttpd -tt` 时才备份），
`uninstall.sh` 会把它还原回去。
