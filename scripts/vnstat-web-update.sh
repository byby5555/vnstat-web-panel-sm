#!/usr/bin/env bash
set -Eeuo pipefail

WEB_ROOT=/var/www/vnstat-web
DATA_DIR=/var/lib/vnstat-web/data
CFG=/etc/vnstat-web.conf
QUOTA_CONF=/etc/vnstat-web/quota.json

if [[ -f "$CFG" ]]; then
  # shellcheck disable=SC1090
  . "$CFG"
fi

WEB_ROOT="${WEB_ROOT:-/var/www/vnstat-web}"
DATA_DIR="${DATA_DIR:-/var/lib/vnstat-web/data}"
FIVE_MIN_POINTS="${FIVE_MIN_POINTS:-288}"
QUOTA_GB="${QUOTA_GB:-1024}"
ALERT_PCT="${ALERT_PCT:-90}"
DANGER_PCT="${DANGER_PCT:-100}"
AUTO_SHUTDOWN="${AUTO_SHUTDOWN:-0}"
SHUTDOWN_PCT="${SHUTDOWN_PCT:-100}"
MONTH_START_DAY="${MONTH_START_DAY:-1}"
TG_ENABLED="${TG_ENABLED:-0}"
TG_BOT_TOKEN="${TG_BOT_TOKEN:-}"
TG_CHAT_ID="${TG_CHAT_ID:-}"
MAX_WEB_SIZE_MB="${MAX_WEB_SIZE_MB:-100}"

mkdir -p "$WEB_ROOT" "$DATA_DIR"

# Web 运行用户所属组：数据文件只让 web 组可读
detect_web_group(){
  local g
  for g in www-data lighttpd http apache nginx; do
    if getent group "$g" >/dev/null 2>&1; then
      echo "$g"
      return 0
    fi
  done
  echo ""
}
WEB_GROUP="$(detect_web_group)"

harden_data_dir(){
  if [[ -n "$WEB_GROUP" ]]; then
    chgrp "$WEB_GROUP" "$DATA_DIR" 2>/dev/null || true
    chmod 750 "$DATA_DIR" 2>/dev/null || true
  else
    chmod 755 "$DATA_DIR" 2>/dev/null || true
  fi
}

set_data_perms(){
  # 数据文件不通过 HTTP 直出，权限按组可读收紧
  local f
  for f in "$@"; do
    [[ -f "$f" ]] || continue
    if [[ -n "$WEB_GROUP" ]]; then
      chgrp "$WEB_GROUP" "$f" 2>/dev/null || true
      chmod 640 "$f" 2>/dev/null || true
    else
      chmod 644 "$f" 2>/dev/null || true
    fi
  done
}

# 清理旧版遗留在 Web 目录里的数据文件（历史安装会把它们放在可被直取的目录）
remove_legacy_web_data(){
  local f
  for f in vnstat.json vnstat_5min.json summary.txt summary_en.txt server_time.json quota.json hourly.png daily.png monthly.png; do
    rm -f "$WEB_ROOT/$f"
  done
}

cleanup_web_files(){
  local size_mb
  size_mb="$(du -sm "$DATA_DIR" 2>/dev/null | awk '{print $1}')"
  size_mb="${size_mb:-0}"
  if (( size_mb <= MAX_WEB_SIZE_MB )); then
    return 0
  fi
  find "$DATA_DIR" -maxdepth 1 -type f \( -name '*.tmp' -o -name '*.bak' -o -name '*~' \) -delete 2>/dev/null || true
  find "$DATA_DIR" -maxdepth 1 -type f \( -name '*.png' -o -name '*.json' -o -name '*.txt' \) -mtime +14 -delete 2>/dev/null || true
}

remove_legacy_web_data
cleanup_web_files
harden_data_dir

VNSTAT_BIN="${VNSTAT_BIN:-$(command -v vnstat || true)}"
VNSTATI_BIN="${VNSTATI_BIN:-$(command -v vnstati || true)}"

if [[ -z "$VNSTAT_BIN" ]]; then
  echo "ERROR: vnstat not found. Please install vnstat."
  exit 1
fi

detect_iface() {
  # 1) default route interface (most reliable)
  local dev=""
  if command -v ip >/dev/null 2>&1; then
    dev="$(ip -o route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
  fi
  if [[ -n "${dev:-}" && "$dev" != "lo" ]]; then
    echo "$dev"
    return 0
  fi

  # 2) fallback: first non-virtual link
  if command -v ip >/dev/null 2>&1; then
    ip -o link show | awk -F': ' '{print $2}' | grep -vE '^(lo|docker|veth|br-|virbr|wg|tun|tap)' | head -n 1 && return 0
  fi

  return 1
}

IFACE="${IFACE:-}"
if [[ -z "$IFACE" ]]; then
  IFACE="$(detect_iface || true)"
fi
# final fallback: vnstat --iflist first entry
if [[ -z "$IFACE" ]]; then
  IFACE="$("$VNSTAT_BIN" --iflist | head -n1 | sed 's/^Available interfaces: //' | awk '{print $1}')"
fi
if [[ -z "$IFACE" ]]; then
  echo "ERROR: cannot detect interface"
  exit 1
fi


"$VNSTAT_BIN" -u -i "$IFACE" || true

# 所有生成文件都先写临时文件再 rename，避免失败时留下截断内容
if "$VNSTAT_BIN" --json -i "$IFACE" > "$DATA_DIR/vnstat.json.tmp"; then
  mv -f "$DATA_DIR/vnstat.json.tmp" "$DATA_DIR/vnstat.json"
else
  rm -f "$DATA_DIR/vnstat.json.tmp"
  echo "ERROR: vnstat --json failed" >&2
  exit 1
fi
if "$VNSTAT_BIN" --json f "$FIVE_MIN_POINTS" -i "$IFACE" > "$DATA_DIR/vnstat_5min.json.tmp"; then
  mv -f "$DATA_DIR/vnstat_5min.json.tmp" "$DATA_DIR/vnstat_5min.json"
else
  rm -f "$DATA_DIR/vnstat_5min.json.tmp"
  cp -f "$DATA_DIR/vnstat.json" "$DATA_DIR/vnstat_5min.json"
fi

{
  echo "Interface: $IFACE"
  echo "UpdatedUTC: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
  echo
  "$VNSTAT_BIN" -i "$IFACE" || true
} > "$DATA_DIR/summary_en.txt"

if [[ -f "$DATA_DIR/summary_en.txt" ]]; then
  sed -e 's/^Interface:/网卡:/g' \
      -e 's/^UpdatedUTC:/更新时间(UTC):/g' \
      -e 's/Database updated/数据库更新时间/g' \
      -e 's/selected interface/当前网卡/g' \
      -e 's/ since / 自 /g' \
      -e 's/ avg\. rate/ 平均速率/g' \
      -e 's/ average rate/ 平均速率/g' \
      -e 's/ rx:/ 下行:/g' \
      -e 's/ tx:/ 上行:/g' \
      -e 's/ total:/ 合计:/g' \
      -e 's/ estimated/ 预估/g' \
      -e 's/ daily/ 每日/g' \
      -e 's/ monthly/ 每月/g' \
      -e 's/ yearly/ 每年/g' \
      -e 's/ last 7 days/ 最近7天/g' \
      "$DATA_DIR/summary_en.txt" > "$DATA_DIR/summary.txt"
else
  cp -f "$DATA_DIR/summary_en.txt" "$DATA_DIR/summary.txt"
fi

SERVER_TZ="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
SERVER_TIME_ISO="$(date +%Y-%m-%dT%H:%M:%S)"
SERVER_UTC_OFFSET="$(date +%z)"
jq -n --arg iso "$SERVER_TIME_ISO" --arg tz "${SERVER_TZ:-}" --arg off "$SERVER_UTC_OFFSET" \
  '{server_time_iso:$iso,server_tz:$tz,server_utc_offset:$off}' > "$DATA_DIR/server_time.json.tmp" \
  && mv -f "$DATA_DIR/server_time.json.tmp" "$DATA_DIR/server_time.json"

set_data_perms "$DATA_DIR/vnstat.json" "$DATA_DIR/vnstat_5min.json" "$DATA_DIR/summary.txt" \
  "$DATA_DIR/summary_en.txt" "$DATA_DIR/server_time.json"

# 注意：阈值配置（含 TG bot token）不再复制到 Web 目录。
# 只有 data.cgi 会读 /etc/vnstat-web/quota.json，且需要有效会话。

if [[ -n "$VNSTATI_BIN" ]]; then
  # vnstati 依据扩展名决定输出格式，临时文件必须保留 .png 后缀
  "$VNSTATI_BIN" -h -i "$IFACE" -o "$DATA_DIR/hourly.tmp.png" && mv -f "$DATA_DIR/hourly.tmp.png" "$DATA_DIR/hourly.png"
  "$VNSTATI_BIN" -d -i "$IFACE" -o "$DATA_DIR/daily.tmp.png" && mv -f "$DATA_DIR/daily.tmp.png" "$DATA_DIR/daily.png"
  "$VNSTATI_BIN" -m -i "$IFACE" -o "$DATA_DIR/monthly.tmp.png" && mv -f "$DATA_DIR/monthly.tmp.png" "$DATA_DIR/monthly.png"
  rm -f "$DATA_DIR/hourly.tmp.png" "$DATA_DIR/daily.tmp.png" "$DATA_DIR/monthly.tmp.png"
  set_data_perms "$DATA_DIR/hourly.png" "$DATA_DIR/daily.png" "$DATA_DIR/monthly.png"
else
  echo "WARN: vnstati not found; skip png generation"
fi
