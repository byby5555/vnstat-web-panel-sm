#!/usr/bin/env bash
set -Eeuo pipefail

LIB="${VNSTAT_WEB_AUTH_LIB:-/usr/local/lib/vnstat-web-auth-lib.sh}"

reply_json(){ printf "Content-Type: application/json\r\nCache-Control: no-store\r\n\r\n%s" "$1"; }
reply_text(){ printf "Content-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\n\r\n"; cat "$1"; }
reply_file(){
  local f="$1" ctype="$2"
  printf "Content-Type: %s\r\nCache-Control: no-store\r\n\r\n" "$ctype"
  cat "$f"
}

# 原始查询串取值（不做 printf %b 解码，避免反斜杠转义注入）
query_get_raw(){
  local k="$1"
  printf '%s' "${QUERY_STRING:-}" | awk -v k="$k" -F'&' '{
    for(i=1;i<=NF;i++){
      p=index($i,"=");
      if(p>0 && substr($i,1,p-1)==k){ print substr($i,p+1); exit }
    }
  }'
}

[[ -f "$LIB" ]] || { reply_json '{"ok":false,"err":"auth_lib_missing"}'; exit 0; }
# shellcheck disable=SC1090
. "$LIB"

ensure_auth_files
cleanup_auth_runtime

TOKEN="${HTTP_X_SESSION_TOKEN:-}"
if [[ ! "$TOKEN" =~ ^[0-9a-f]{16,64}$ ]]; then
  # 兼容旧版前端：仍允许从查询串取令牌，但必须是合法十六进制形式
  TOKEN="$(query_get_raw session_token || true)"
  [[ "$TOKEN" =~ ^[0-9a-f]{16,64}$ ]] || TOKEN=""
fi
SESSION_USER="$(get_session_user "$TOKEN" 2>/dev/null || true)"
[[ -n "$SESSION_USER" ]] || { reply_json '{"ok":false,"err":"unauthorized"}'; exit 0; }

# 数据文件一律从 Web 目录之外的 DATA_DIR 读取
NAME="$(query_get_raw name || true)"
case "$NAME" in
  vnstat.json)
    reply_file "$DATA_DIR/vnstat.json" "application/json"
    ;;
  vnstat_5min.json)
    reply_file "$DATA_DIR/vnstat_5min.json" "application/json"
    ;;
  summary.txt)
    reply_text "$DATA_DIR/summary.txt"
    ;;
  server_time.json)
    reply_file "$DATA_DIR/server_time.json" "application/json"
    ;;
  quota.json)
    # 阈值配置只从 /etc 读，绝不复制进 Web 目录（那里可能被匿名直取）
    if [[ -f "$QUOTA_FILE" ]]; then
      reply_file "$QUOTA_FILE" "application/json"
    else
      reply_json '{"quota_gb":1024,"alert_pct":90,"danger_pct":100,"auto_shutdown":0,"shutdown_pct":100,"month_start_day":1,"tg_enabled":0,"tg_bot_token":"","tg_chat_id":""}'
    fi
    ;;
  hourly.png)
    reply_file "$DATA_DIR/hourly.png" "image/png"
    ;;
  daily.png)
    reply_file "$DATA_DIR/daily.png" "image/png"
    ;;
  monthly.png)
    reply_file "$DATA_DIR/monthly.png" "image/png"
    ;;
  *)
    reply_json '{"ok":false,"err":"bad_name"}'
    ;;
esac
