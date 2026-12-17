#!/usr/bin/env bash
set -Eeuo pipefail

log(){ echo -e "[*] $*"; }
ok(){  echo -e "✅ $*"; }
err(){ echo -e "❌ $*" >&2; }

[[ "${EUID:-$(id -u)}" -eq 0 ]] || { err "请用 root 运行：sudo bash uninstall.sh"; exit 1; }

# 可选：PURGE_PACKAGES=1 会额外 purge vnstat/lighttpd（谨慎）
PURGE_PACKAGES="${PURGE_PACKAGES:-0}"

LIGHTTPD_CONF="/etc/lighttpd/lighttpd.conf"
LIGHTTPD_CONF_BACKUP="/etc/lighttpd/lighttpd.conf.vnstat-web-orig"

log "停止并禁用 vnstat-web 的定时器与服务（如果存在）..."
# 配额检查单元也要停：否则会一直去执行已被删除的脚本
systemctl disable --now vnstat-web-update.timer >/dev/null 2>&1 || true
systemctl disable --now vnstat-web-update.service >/dev/null 2>&1 || true
systemctl disable --now vnstat-quota-check.timer >/dev/null 2>&1 || true
systemctl disable --now vnstat-quota-check.service >/dev/null 2>&1 || true

log "移除 systemd 单元（如果存在）..."
rm -f /etc/systemd/system/vnstat-web-update.timer
rm -f /etc/systemd/system/vnstat-web-update.service
rm -f /etc/systemd/system/vnstat-quota-check.timer
rm -f /etc/systemd/system/vnstat-quota-check.service
systemctl daemon-reload >/dev/null 2>&1 || true

log "移除 lighttpd 面板相关配置（仅删除本项目文件）..."
# 主面板 conf
rm -f /etc/lighttpd/conf-enabled/99-vnstat-web.conf
rm -f /etc/lighttpd/conf-available/99-vnstat-web.conf

# /vnstat/ alias（你现在的标准方案）
rm -f /etc/lighttpd/conf-enabled/50-vnstat-alias.conf
rm -f /etc/lighttpd/conf-available/50-vnstat-alias.conf
rm -f /etc/lighttpd/conf-enabled/51-vnstat-root-redirect.conf
rm -f /etc/lighttpd/conf-available/51-vnstat-root-redirect.conf

# nocache（如果你项目安装过）
rm -f /etc/lighttpd/conf-enabled/98-vnstat-web-nocache.conf
rm -f /etc/lighttpd/conf-available/98-vnstat-web-nocache.conf

# 你之前遇到过 legacy/冲突文件，这里也顺便清理（不影响系统 cgi 模块）
rm -f /etc/lighttpd/conf-enabled/10-cgi-vnstat.conf /etc/lighttpd/conf-available/10-cgi-vnstat.conf || true

# 还原安装前备份的 lighttpd 主配置（装了面板时改过端口/模块）
if [ -f "$LIGHTTPD_CONF_BACKUP" ]; then
  if [ -f "$LIGHTTPD_CONF" ]; then
    cp -a "$LIGHTTPD_CONF" "${LIGHTTPD_CONF}.bak.uninstall.$(date +%Y%m%d%H%M%S)"
  fi
  mv -f "$LIGHTTPD_CONF_BACKUP" "$LIGHTTPD_CONF"
  ok "已还原安装前的 lighttpd 主配置"
else
  log "未找到主配置备份，保留当前 $LIGHTTPD_CONF（如需还原端口请手动检查 server.port）"
fi

log "移除 CGI 与更新脚本..."
rm -f /usr/lib/cgi-bin/vnstat-web-config.cgi
rm -f /usr/lib/cgi-bin/vnstat-web-auth.cgi
rm -f /usr/lib/cgi-bin/vnstat-web-admin.cgi
rm -f /usr/lib/cgi-bin/vnstat-web-data.cgi
rm -f /usr/local/bin/vnstat-web-update.sh
rm -f /usr/local/bin/vnstat-quota-check.sh
rm -f /usr/local/bin/vnstat-web-admin.sh
rm -f /usr/local/bin/vnstat-web-uninstall.sh
rm -f /usr/local/bin/vn
rm -f /usr/local/lib/vnstat-web-auth-lib.sh

log "移除 web 目录与配置..."
rm -rf /var/www/vnstat-web
rm -f /etc/vnstat-web.conf
rm -rf /etc/vnstat-web
rm -rf /var/lib/vnstat-web
rm -f /var/log/vnstat-web-auth.log
rm -f /var/log/vnstat-quota.log
rm -f /root/vnstat-web-login.txt
rm -f /root/vnstat-web-token.txt
rm -f /etc/logrotate.d/vnstat-web

log "重启 lighttpd（如果已安装）..."
if command -v lighttpd >/dev/null 2>&1; then
  systemctl restart lighttpd >/dev/null 2>&1 || true
  ok "lighttpd 已重启"
else
  ok "lighttpd 未安装，跳过重启"
fi

if [[ "$PURGE_PACKAGES" == "1" ]]; then
  log "PURGE_PACKAGES=1：将 purge vnstat 与 lighttpd（谨慎）..."
  apt-get purge -y vnstat lighttpd || true
  apt-get autoremove -y || true
  ok "vnstat/lighttpd 已 purge（如有安装）"
fi

ok "卸载完成"
echo "如需连包一起卸载：PURGE_PACKAGES=1 bash uninstall.sh"
