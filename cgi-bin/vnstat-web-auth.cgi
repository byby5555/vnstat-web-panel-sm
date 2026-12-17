#!/usr/bin/env bash
set -Eeuo pipefail

LIB="${VNSTAT_WEB_AUTH_LIB:-/usr/local/lib/vnstat-web-auth-lib.sh}"
if [[ ! -f "$LIB" ]]; then
  printf "Content-Type: application/json\r\nCache-Control: no-store\r\n\r\n{\"ok\":false,\"err\":\"auth_lib_missing\"}"
  exit 0
fi
# shellcheck disable=SC1090
. "$LIB"

reply(){ printf "Content-Type: application/json\r\nCache-Control: no-store\r\n\r\n%s" "$1"; }
reply_err(){ reply "$(jq -cn --arg e "$1" '{ok:false,err:$e}')"; }

read_body(){
  # 有 Content-Length 就按长度读；没有就整段读 stdin；
  # Content-Length: 0 视为空正文（GET 不阻塞）
  local len="${CONTENT_LENGTH:-}"
  if [[ -n "$len" && "$len" =~ ^[0-9]+$ && "$len" -gt 0 ]]; then
    head -c "$len"
  elif [[ -z "$len" && "${REQUEST_METHOD:-GET}" != "GET" ]]; then
    cat
  fi
}
json_get_str(){
  local body="$1" key="$2"
  jq -r --arg k "$key" '.[$k] // empty | if type=="string" then . else "" end' <<<"$body" 2>/dev/null || true
}

ensure_auth_files
cleanup_auth_runtime

BODY="$(read_body)"
ACTION="$(json_get_str "$BODY" action)"
TOKEN="$(session_token_from_env)"
IP="$(client_ip)"

case "$ACTION" in
  login)
    if ! users_file_ready; then
      # 认证库缺失/损坏：明确失败，绝不退回默认弱口令
      echo "$(date -Is) auth_not_configured ip=$IP" >> "$AUTH_LOG"
      reply_err "auth_not_configured"
      exit 0
    fi
    if is_ip_blocked "$IP"; then
      echo "$(date -Is) blocked-login ip=$IP" >> "$AUTH_LOG"
      reply_err "ip_blocked"
      exit 0
    fi
    USERNAME="$(json_get_str "$BODY" username)"
    PASSWORD="$(json_get_str "$BODY" password)"
    if verify_user "$USERNAME" "$PASSWORD"; then
      clear_failed_login "$IP"
      TOKEN_NEW="$(create_session "$USERNAME")"
      echo "$(date -Is) login ok ip=$IP user=$(log_safe "$USERNAME")" >> "$AUTH_LOG"
      reply "$(jq -cn --arg t "$TOKEN_NEW" --arg u "$USERNAME" '{ok:true,session_token:$t,username:$u}')"
    else
      record_failed_login "$IP" "$USERNAME"
      reply_err "invalid_credentials"
    fi
    ;;
  status)
    if USER="$(get_session_user "$TOKEN" 2>/dev/null)"; then
      reply "$(jq -cn --arg u "$USER" '{ok:true,authenticated:true,username:$u}')"
    else
      reply '{"ok":true,"authenticated":false}'
    fi
    ;;
  logout)
    destroy_session "$TOKEN"
    reply '{"ok":true}'
    ;;
  *)
    reply_err "bad_action"
    ;;
esac
