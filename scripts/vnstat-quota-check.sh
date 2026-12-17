#!/usr/bin/env bash
set -Eeuo pipefail

CONF="/etc/vnstat-web.conf"
QUOTA_CONF="/etc/vnstat-web/quota.json"
STATE_DIR="/var/lib/vnstat-web"
STATE_FILE="${STATE_DIR}/quota-state"
LOG_FILE="/var/log/vnstat-quota.log"

[ -f "$CONF" ] || exit 0
# shellcheck disable=SC1090
. "$CONF" || true

IFACE="${IFACE:-eth0}"

[ -f "$QUOTA_CONF" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0
command -v vnstat >/dev/null 2>&1 || exit 0

quota_gb="$(jq -r '.quota_gb // 0' "$QUOTA_CONF" 2>/dev/null || echo 0)"
alert_pct="$(jq -r '.alert_pct // 90' "$QUOTA_CONF" 2>/dev/null || echo 90)"
danger_pct="$(jq -r '.danger_pct // 100' "$QUOTA_CONF" 2>/dev/null || echo 100)"
auto_shutdown="$(jq -r '.auto_shutdown // 0' "$QUOTA_CONF" 2>/dev/null || echo 0)"
shutdown_pct="$(jq -r '.shutdown_pct // 100' "$QUOTA_CONF" 2>/dev/null || echo 100)"
month_start_day="$(jq -r '.month_start_day // 1' "$QUOTA_CONF" 2>/dev/null || echo 1)"
tg_enabled="$(jq -r '.tg_enabled // 0' "$QUOTA_CONF" 2>/dev/null || echo 0)"
tg_bot_token="$(jq -r '.tg_bot_token // ""' "$QUOTA_CONF" 2>/dev/null || echo "")"
tg_chat_id="$(jq -r '.tg_chat_id // ""' "$QUOTA_CONF" 2>/dev/null || echo "")"

[ "$quota_gb" -gt 0 ] 2>/dev/null || exit 0

month_start_day="${month_start_day:-1}"
if [ "$month_start_day" -lt 1 ] || [ "$month_start_day" -gt 31 ]; then
  month_start_day=1
fi

year="$(date +%Y)"
month="$(date +%m)"
day="$(date +%d)"

if [ "$day" -ge "$month_start_day" ]; then
  start_year="$year"
  start_month="$month"
else
  if [ "$month" -eq 01 ]; then
    start_year="$((year - 1))"
    start_month="12"
  else
    start_year="$year"
    start_month="$(printf "%02d" "$((10#$month - 1))")"
  fi
fi

# 起算日必须落在起算月的有效日期内。
# 例如起算日=31 而起算月是 2 月/4 月，钳到当月最后一天，
# 否则会拼出 20260231 这种不存在的日期，导致当月用量被整月漏算。
days_in_month(){
  local y="$1" m="$2"
  case "$m" in
    01|03|05|07|08|10|12) echo 31 ;;
    04|06|09|11) echo 30 ;;
    02)
      if (( y % 4 == 0 && (y % 100 != 0 || y % 400 == 0) )); then echo 29; else echo 28; fi
      ;;
    *) echo 30 ;;
  esac
}

max_start_day="$(days_in_month "$start_year" "$start_month")"
if [ "$month_start_day" -gt "$max_start_day" ]; then
  effective_start_day="$max_start_day"
else
  effective_start_day="$month_start_day"
fi

start_key="$(printf "%d%02d%02d" "$start_year" "$start_month" "$effective_start_day")"

used_bytes="$(vnstat --json -i "$IFACE" | jq -r --argjson start "$start_key" '
  (.interfaces[0].traffic.day // .interfaces[0].traffic.days // []) as $days
  | if ($days | length) > 0 then
      ($days
        | map(select((.date.year*10000)+(.date.month*100)+(.date.day) >= $start)
            | ((.rx // .rx_bytes // 0) + (.tx // .tx_bytes // 0)))
        | add // 0)
    else
      (.interfaces[0].traffic.month // .interfaces[0].traffic.months // [] | last | ((.rx // .rx_bytes // 0) + (.tx // .tx_bytes // 0)))
    end' 2>/dev/null || echo 0)"

used_gb="$(awk -v b="$used_bytes" 'BEGIN{printf "%.2f", b/1024/1024/1024}')"
pct="$(awk -v u="$used_gb" -v q="$quota_gb" 'BEGIN{ if(q>0) printf "%.2f",(u/q)*100; else print "0.00"}')"

mkdir -p "$STATE_DIR" 2>/dev/null || true
touch "$STATE_FILE" 2>/dev/null || true

last_level="$(grep -E '^level=' "$STATE_FILE" | tail -n1 | cut -d= -f2- || true)"
last_date="$(grep -E '^date=' "$STATE_FILE" | tail -n1 | cut -d= -f2- || true)"
today="$(date +%F)"

send_telegram(){
  local text="$1"
  if [ "$tg_enabled" != "1" ] || [ -z "$tg_bot_token" ] || [ -z "$tg_chat_id" ]; then
    return 0
  fi
  local resp http_code
  resp=$(curl -sS -m 10 -w '\n%{http_code}' -X POST \
    "https://api.telegram.org/bot${tg_bot_token}/sendMessage" \
    -d "chat_id=${tg_chat_id}" \
    --data-urlencode "text=${text}" 2>&1) || {
    log "TG: curl 调用失败（网络或 token 无效）"
    return 1
  }
  http_code="$(printf '%s' "$resp" | tail -n1)"
  local body; body="$(printf '%s' "$resp" | sed '$d')"
  if [ "$http_code" = "200" ]; then
    log "TG: 通知已发送 (chat_id=${tg_chat_id})"
    return 0
  fi
  log "TG: 通知失败 HTTP=${http_code} body=${body}"
  return 1
}

# 内部日志（写到 LOG_FILE）
log(){ printf '%s %s\n' "$(date -Is)" "$*" >> "$LOG_FILE" 2>/dev/null || true; }

# 构造机器标识块（用于 TG 通知里说明哪台机器）
vps_info(){
  local out=""
  [ -n "${VPS_LABEL:-}" ]   && out+="机器: ${VPS_LABEL}\n"
  [ -n "${VPS_COUNTRY:-}" ] && out+="地区: ${VPS_COUNTRY}"
  if [ -n "${VPS_REGION:-}" ]; then
    [ -n "$out" ] && out+=" / "
    out+="${VPS_REGION}"
  fi
  [ -n "$out" ] && out+="\n"
  if [ -n "${VPS_IP:-}" ]; then
    out+="IP: ${VPS_IP}\n"
  else
    # 实时探测作为后备
    local ip
    ip="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.' | head -n1)"
    [ -n "$ip" ] && out+="IP: ${ip}\n"
  fi
  printf '%b' "$out"
}

# 手动测试 TG：直接传 --test-tg 参数即可触发一次
if [ "${1:-}" = "--test-tg" ]; then
  if [ "$tg_enabled" != "1" ] || [ -z "$tg_bot_token" ] || [ -z "$tg_chat_id" ]; then
    echo "TG 未配置：tg_enabled=${tg_enabled:-0}, token=${tg_bot_token:+set}, chat_id=${tg_chat_id:-empty}" >&2
    exit 2
  fi
  text="🧪 *vnStat-quota-check TG 测试消息*

$(vps_info)时间: $(date '+%F %T')"
  send_telegram "$text" && echo "TG 测试成功" || echo "TG 测试失败（看日志）"
  exit $?
fi

# ---------- 入口 ----------

record_state(){
  local level="$1"
  printf "level=%s\ndate=%s\n" "$level" "$today" > "$STATE_FILE" 2>/dev/null || true
}

if awk -v p="$pct" -v c="$shutdown_pct" 'BEGIN{exit !(p>=c)}'; then
  echo "$(date -Is) SHUTDOWN pct=$pct used_gb=$used_gb quota_gb=$quota_gb start_day=$effective_start_day" >> "$LOG_FILE" 2>/dev/null || true
  if [ "$last_level" != "shutdown" ] || [ "$last_date" != "$today" ]; then
    info="$(vps_info)"
    send_telegram "🚨 *vnStat 流量超限自动关机*

${info}已用: ${used_gb}GB / ${quota_gb}GB（${pct}%）
起算日: ${effective_start_day} 号
时间: $(date '+%F %T')"
    record_state "shutdown"
  fi
  if [ "$auto_shutdown" = "1" ]; then
    shutdown -h now "vnstat quota reached: ${pct}%"
  fi
  exit 0
fi

if awk -v p="$pct" -v d="$danger_pct" 'BEGIN{exit !(p>=d)}'; then
  echo "$(date -Is) DANGER pct=$pct used_gb=$used_gb quota_gb=$quota_gb start_day=$effective_start_day" >> "$LOG_FILE" 2>/dev/null || true
  if [ "$last_level" != "danger" ] || [ "$last_date" != "$today" ]; then
    info="$(vps_info)"
    send_telegram "⚠️ *vnStat 流量危险*

${info}已用: ${used_gb}GB / ${quota_gb}GB（${pct}%）
起算日: ${effective_start_day} 号
时间: $(date '+%F %T')"
    record_state "danger"
  fi
  exit 0
fi

if awk -v p="$pct" -v a="$alert_pct" 'BEGIN{exit !(p>=a)}'; then
  echo "$(date -Is) ALERT pct=$pct used_gb=$used_gb quota_gb=$quota_gb start_day=$effective_start_day" >> "$LOG_FILE" 2>/dev/null || true
  if [ "$last_level" != "alert" ] || [ "$last_date" != "$today" ]; then
    info="$(vps_info)"
    send_telegram "🔔 *vnStat 流量告警*

${info}已用: ${used_gb}GB / ${quota_gb}GB（${pct}%）
起算日: ${effective_start_day} 号
时间: $(date '+%F %T')"
    record_state "alert"
  fi
  exit 0
fi

record_state "ok"
