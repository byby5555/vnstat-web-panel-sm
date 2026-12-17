# vnstat-web-panel

简陋单机 vnstat + Web 流量监控。

A lightweight VNStat web panel for Debian/Ubuntu using Lighttpd + CGI.

## 安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/byby5555/vnstat-web-panel-sm/main/install.sh)
```

卸载：

```bash
sudo bash uninstall.sh
```

安装过程中可输入面板端口（默认 `8888`）。

## 安装后

| 入口 | 地址 |
| --- | --- |
| Web 面板 | `http://<服务器IP>:<端口>/`（自动跳转到 `/vnstat/`） |
| 登录页 | `http://<服务器IP>:<端口>/vnstat/login.html` |
| 认证接口 | `http://<服务器IP>:<端口>/cgi-bin/vnstat-web-auth.cgi` |
| 数据接口 | `http://<服务器IP>:<端口>/cgi-bin/vnstat-web-data.cgi` |

安装结束会打印：服务器 IP、端口、随机登录账号、随机密码、脚本调用 Token。

## 常用命令

```bash
# 手动刷新面板数据
sudo /usr/local/bin/vnstat-web-update.sh

# 安全管理一级菜单（改用户名/密码、重置账号、解封 IP、更新、清理、卸载）
vn

# lighttpd 状态与日志
systemctl status lighttpd --no-pager
journalctl -u lighttpd -n 80 --no-pager

# 配额检查（告警 / TG 通知 / 自动关机），手动跑一次
sudo /usr/local/bin/vnstat-quota-check.sh
sudo /usr/local/bin/vnstat-quota-check.sh --test-tg
```

## 认证

- 安装时自动生成随机强用户名与强密码，并显示在安装输出里。
- 密码散列使用 **PBKDF2-HMAC-SHA256（20 万轮）**；没有 python3 时退化为 `openssl` 的 sha512-crypt。
  早期版本用的单轮 SHA-256 会在下次登录时自动升级。
- 安装与更新流程都会安装 python3；更新结束时还会自检当前散列后端，退化到 sha512-crypt 时会告警。
- 口令哈希保存在 `/etc/vnstat-web/users.json`（`0660 root:www-data`），会话在
  `/var/lib/vnstat-web/auth/sessions/`。
- 同一 IP 连续 5 次登录失败会被封锁，记录在 `/var/log/vnstat-web-auth.log`（已配 logrotate）。
  **失败计数只认 `REMOTE_ADDR`**，不采信 `X-Forwarded-For` 之类可伪造的头。
- **改密码 / 改用户名 / 重置账号之后，所有旧会话立即失效。**
- 认证库文件丢失时面板会明确报 `auth_not_configured` 并拒绝服务，不会退回任何默认口令。

## 数据与访问控制

- 生成的统计数据放在 `/var/lib/vnstat-web/data/`，**不在 Web 目录里**，
  该目录不经 HTTP 暴露；只有 `vnstat-web-data.cgi` 会读，且要求有效会话。
- 阈值配置 `/etc/vnstat-web/quota.json`（含 TG bot token）同样只在认证通过后由 CGI 返回，
  不再复制进 Web 目录。
- 会话令牌只通过 `X-Session-Token` 请求头传递，不进 URL（避免落进访问日志与浏览器历史）。

## 阈值 / 告警 / TG 通知 / 自动关机

- 面板里勾选「保存到服务器」即可写入 `/etc/vnstat-web/quota.json`，
  `vnstat-quota-check.timer`（每 5 分钟）按这里的阈值判定告警、危险与自动关机。
- `auto_shutdown=1` 且超过 `shutdown_pct` 时会直接 `shutdown -h now`，
  这是从 Web 面板就能触发的关机动作，请自行评估。
- 起算日（`month_start_day`）会被钳到起算月的最后一天，
  所以设成 31 号在 2 月也不会漏算整月。
- TG 通知可带 VPS 标识，在 `/etc/vnstat-web.conf` 里配 `VPS_LABEL` / `VPS_COUNTRY` /
  `VPS_REGION` / `VPS_IP`。

## 脚本化调用

写入阈值支持免登录调用（用安装时打印的 Token）：

```bash
curl -X POST http://<服务器IP>:<端口>/cgi-bin/vnstat-web-config.cgi \
  -H 'Content-Type: application/json' \
  -H "X-Auth-Token: <TOKEN>" \
  -d '{"quota_gb":1024,"alert_pct":90,"danger_pct":100}'
```

Token 同时保存在 `/root/vnstat-web-token.txt` 与 `/etc/vnstat-web/api_token`。
读取阈值（会返回 TG token）仍然需要登录会话。

## ⚠️ 目前是明文 HTTP

面板本身不带 TLS。口令与会话令牌在网络链路上是明文可见的，
只适合放在 VPS 本机、内网，或已有反代 + TLS 的环境。
**对公网直接暴露端口之前，请先自行加一层 TLS。**

## 目录结构

| 路径 | 内容 |
| --- | --- |
| `/var/www/vnstat-web/` | 静态前端（只有 HTML/CSS/JS） |
| `/var/lib/vnstat-web/data/` | 生成的统计数据（不由 HTTP 直接访问） |
| `/var/lib/vnstat-web/auth/` | 会话、失败计数、封锁名单 |
| `/etc/vnstat-web/` | `users.json`、`auth.json`、`quota.json`、`api_token` |
| `/etc/vnstat-web.conf` | 接口、端口、TG 与 VPS 标识等运行配置 |
| `/usr/lib/cgi-bin/vnstat-web-*.cgi` | 认证 / 管理 / 数据 / 阈值接口 |

## Repo layout

- `install.sh` / `uninstall.sh`：安装与卸载
- `web/`：静态前端
- `cgi-bin/`：认证、管理、数据、阈值接口
- `scripts/`：数据刷新、配额检查、认证库、管理菜单
- `systemd/`：定时器与服务单元
- `lighttpd/`：Lighttpd 配置
- `config/`：配置示例
- `tests/`：行为台架与前端静态检查

## 自测

```bash
# 行为台架（口令散列、会话、失败封锁、CGI 端到端、注入尝试等 50 项）
sudo bash tests/run_tests.sh

# 前端静态检查（内联 JS 语法 + 关键安全约定；装了 node 会一并检查 JS 语法）
python3 tests/check_frontend.py
```

台架全部在临时目录里跑，不会碰真实安装。

## License

MIT
