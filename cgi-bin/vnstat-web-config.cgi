#!/usr/bin/env bash
set -Eeuo pipefail

AUTH_LIB="${VNSTAT_WEB_AUTH_LIB:-/usr/local/lib/vnstat-web-auth-lib.sh}"

# 轻量 CGI：读/写 /etc/vnstat-web/quota.json
# - GET:  返回 JSON（需要登录会话）
# - POST: 写入阈值（登录会话 或 API Token 二者之一即可）
#
# API Token 存放在 /etc/vnstat-web/api_token（0640 root:www-data），
# 供脚本化调用使用；登录会话本身已足以写入，Token 是额外的免登录通道。

CONF="${VNSTAT_WEB_QUOTA_FILE:-/etc/vnstat-web/quota.json}"
API_TOKEN_FILE="${VNSTAT_WEB_AUTH_DIR:-/etc/vnstat-web}/api_token"
DEFAULT_JSON='{"quota_gb":1024,"alert_pct":90,"danger_pct":100,"auto_shutdown":0,"shutdown_pct":100,"month_start_day":1,"tg_enabled":0,"tg_bot_token":"","tg_chat_id":""}'

reply(){
  # lighttpd/CGI 要求 \r\n
  printf "Content-Type: application/json\r\nCache-Control: no-store\r\n\r\n%s" "$1"
}
reply_err(){ reply "$(jq -cn --arg e "$1" '{ok:false,err:$e}')"; }
http_400(){ reply_err "bad_request"; exit 0; }

ensure_conf(){
  mkdir -p "$(dirname "$CONF")" 2>/dev/null || true
  if [ ! -f "$CONF" ]; then
    umask 027
    printf "%s" "$DEFAULT_JSON" >"$CONF" || true
  fi
}

read_body(){
  # 有 Content-Length 就按长度读；没有就整段读 stdin
  local len="${CONTENT_LENGTH:-}"
  if [[ -n "$len" && "$len" =~ ^[0-9]+$ && "$len" -gt 0 ]]; then
    head -c "$len"
  elif [[ -z "$len" ]]; then
    cat
  fi
}

# 表单取值（保留原样，不做 printf %b 解码）
parse_form(){
  echo "$1" | awk -v k="$2" -F'&' '{
    for(i=1;i<=NF;i++){
      p=index($i,"=");
      if(p>0 && substr($i,1,p-1)==k){ print substr($i,p+1); exit }
    }
  }'
}

urldecode(){
  # 标准 %XX 解码 + "+" 还原空格。
  # 逐字节解码，不把整串丢给 printf %b，避免输入里的反斜杠被当成转义（\c 会截断输出）。
  local s="${1//+/ }" out="" i c hex
  for ((i=0; i<${#s}; i++)); do
    c="${s:i:1}"
    if [ "$c" = "%" ] && [ $((i+2)) -lt ${#s} ]; then
      hex="${s:i+1:2}"
      if [[ "$hex" =~ ^[0-9A-Fa-f]{2}$ ]]; then
        printf -v c '%b' "\\x$hex"
        out+="$c"
        i=$((i+2))
        continue
      fi
    fi
    out+="$c"
  done
  printf '%s' "$out"
}

json_get(){
  # 取数字字段
  echo "$1" | jq -r --arg k "$2" '.[$k] // empty | if type=="number" then . else "" end' 2>/dev/null || true
}
json_get_str(){
  # 取字符串字段
  echo "$1" | jq -r --arg k "$2" '.[$k] // empty | if type=="string" then . else "" end' 2>/dev/null || true
}

ensure_conf

# ===== 认证：认证库缺失必须拒绝服务，不能放行 =====
if [ ! -f "$AUTH_LIB" ]; then
  reply_err "auth_lib_missing"
  exit 0
fi
# shellcheck disable=SC1090
. "$AUTH_LIB" || { reply_err "auth_lib_missing"; exit 0; }
ensure_auth_files || true

METHOD="${REQUEST_METHOD:-GET}"
if [ "$METHOD" = "GET" ]; then
  BODY=""
else
  BODY="$(read_body)"
fi

SESSION_TOKEN="${HTTP_X_SESSION_TOKEN:-}"
if ! [[ "$SESSION_TOKEN" =~ ^[0-9a-f]{16,64}$ ]]; then
  SESSION_TOKEN="$(parse_form "${QUERY_STRING:-}" session_token || true)"
  [[ "$SESSION_TOKEN" =~ ^[0-9a-f]{16,64}$ ]] || SESSION_TOKEN=""
fi
SESSION_OK=0
if [ -n "$(get_session_user "$SESSION_TOKEN" 2>/dev/null || true)" ]; then
  SESSION_OK=1
fi

API_TOKEN=""
if [ -f "$API_TOKEN_FILE" ]; then
  API_TOKEN="$(tr -d '\r\n ' < "$API_TOKEN_FILE" 2>/dev/null || true)"
fi
REQ_TOKEN="${HTTP_X_AUTH_TOKEN:-}"
if [ -z "$REQ_TOKEN" ]; then
  REQ_TOKEN="$(parse_form "$BODY" token || true)"
  [ -z "$REQ_TOKEN" ] && REQ_TOKEN="$(parse_form "${QUERY_STRING:-}" token || true)"
  REQ_TOKEN="$(urldecode "${REQ_TOKEN:-}")"
fi
TOKEN_OK=0
if [ -n "$API_TOKEN" ] && [ -n "$REQ_TOKEN" ] && [ "$REQ_TOKEN" = "$API_TOKEN" ]; then
  TOKEN_OK=1
fi

if [ "$METHOD" = "GET" ]; then
  # 读取阈值需要登录会话（阈值里含 TG token，不给 Token 通道读）
  if [ "$SESSION_OK" != "1" ]; then
    reply_err "unauthorized"
    exit 0
  fi
  reply "$(cat "$CONF" 2>/dev/null || echo "$DEFAULT_JSON")"
  exit 0
fi

# 写入：登录会话 或 API Token
if [ "$SESSION_OK" != "1" ] && [ "$TOKEN_OK" != "1" ]; then
  reply_err "unauthorized"
  exit 0
fi

CTYPE="${CONTENT_TYPE:-}"

if echo "$CTYPE" | grep -qi 'application/json'; then
  Q="$(json_get "$BODY" quota_gb)"
  A="$(json_get "$BODY" alert_pct)"
  D="$(json_get "$BODY" danger_pct)"
  AS="$(json_get "$BODY" auto_shutdown)"
  SP="$(json_get "$BODY" shutdown_pct)"
  MSD="$(json_get "$BODY" month_start_day)"
  TG_ON="$(json_get "$BODY" tg_enabled)"
  TG_TOKEN="$(json_get_str "$BODY" tg_bot_token)"
  TG_CHAT="$(json_get_str "$BODY" tg_chat_id)"
else
  Q="$(parse_form "$BODY" quota_gb)"
  A="$(parse_form "$BODY" alert_pct)"
  D="$(parse_form "$BODY" danger_pct)"
  AS="$(parse_form "$BODY" auto_shutdown)"
  SP="$(parse_form "$BODY" shutdown_pct)"
  MSD="$(parse_form "$BODY" month_start_day)"
  TG_ON="$(parse_form "$BODY" tg_enabled)"
  TG_TOKEN="$(parse_form "$BODY" tg_bot_token)"
  TG_CHAT="$(parse_form "$BODY" tg_chat_id)"
  Q="$(urldecode "${Q:-}")"; A="$(urldecode "${A:-}")"; D="$(urldecode "${D:-}")"
  AS="$(urldecode "${AS:-}")"; SP="$(urldecode "${SP:-}")"; MSD="$(urldecode "${MSD:-}")"
  TG_ON="$(urldecode "${TG_ON:-}")"
  TG_TOKEN="$(urldecode "${TG_TOKEN:-}")"; TG_CHAT="$(urldecode "${TG_CHAT:-}")"
fi

[[ "$Q" =~ ^[0-9]+$ ]] && [[ "$A" =~ ^[0-9]+$ ]] && [[ "$D" =~ ^[0-9]+$ ]] || http_400
[[ "$AS" =~ ^[0-9]+$ ]] || AS="0"
[[ "$SP" =~ ^[0-9]+$ ]] || SP="100"
[[ "$MSD" =~ ^[0-9]+$ ]] || MSD="1"
[[ "$TG_ON" =~ ^[0-9]+$ ]] || TG_ON="0"

(( Q >= 1 )) || http_400
(( A >= 1 && A <= 100 )) || http_400
(( D >= 1 && D <= 100 )) || http_400
(( D >= A )) || D="$A"
(( SP >= 1 && SP <= 100 )) || SP="100"
(( MSD >= 1 && MSD <= 31 )) || MSD="1"
[[ "$AS" == "0" || "$AS" == "1" ]] || AS="0"
[[ "$TG_ON" == "0" || "$TG_ON" == "1" ]] || TG_ON="0"

# TG 参数白名单校验：避免把任意内容写进配置文件
if [ -n "$TG_TOKEN" ]; then
  [[ "$TG_TOKEN" =~ ^[0-9]{6,12}:[A-Za-z0-9_-]{20,}$ ]] || { reply_err "bad_tg_bot_token"; exit 0; }
fi
if [ -n "$TG_CHAT" ]; then
  [[ "$TG_CHAT" =~ ^-?[0-9]+$ ]] || [[ "$TG_CHAT" =~ ^@[A-Za-z0-9_]{5,}$ ]] || { reply_err "bad_tg_chat_id"; exit 0; }
fi

umask 027
# 用 jq 生成 JSON，杜绝 printf 拼串导致的 JSON 注入
jq -n \
  --argjson quota_gb "$Q" \
  --argjson alert_pct "$A" \
  --argjson danger_pct "$D" \
  --argjson auto_shutdown "$AS" \
  --argjson shutdown_pct "$SP" \
  --argjson month_start_day "$MSD" \
  --argjson tg_enabled "$TG_ON" \
  --arg tg_bot_token "$TG_TOKEN" \
  --arg tg_chat_id "$TG_CHAT" \
  '{quota_gb:$quota_gb,alert_pct:$alert_pct,danger_pct:$danger_pct,auto_shutdown:$auto_shutdown,shutdown_pct:$shutdown_pct,month_start_day:$month_start_day,tg_enabled:$tg_enabled,tg_bot_token:$tg_bot_token,tg_chat_id:$tg_chat_id}' \
  | atomic_write "$CONF" 0640 || { reply_err "write_failed"; exit 0; }
reply '{"ok":true}'
