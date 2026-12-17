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
json_get_str(){ echo "$1" | jq -r --arg k "$2" '.[$k] // empty | if type=="string" then . else "" end' 2>/dev/null || true; }

ensure_auth_files
cleanup_auth_runtime

BODY="$(read_body)"
ACTION="$(json_get_str "$BODY" action)"
TOKEN="$(session_token_from_env)"
SESSION_USER="$(get_session_user "$TOKEN" 2>/dev/null || true)"

if [[ -z "$SESSION_USER" ]]; then
  reply_err "unauthorized"
  exit 0
fi

case "$ACTION" in
  list)
    USERS_JSON="$(jq -c '[.users[] | {username,created_at,updated_at}]' "$USERS_FILE" 2>/dev/null || echo '[]')"
    BLOCK_JSON="$(jq -c 'to_entries|map({ip:.key,blocked_at:(.value.blocked_at // ""),username:(.value.username // "")})' "$BLOCK_FILE" 2>/dev/null || echo '[]')"
    reply "$(jq -cn --arg u "$SESSION_USER" --argjson users "$USERS_JSON" --argjson blocked "$BLOCK_JSON" \
      '{ok:true,current_user:$u,users:$users,blocked_ips:$blocked}')"
    ;;
  unblock_ip)
    IP="$(safe_ip "$(json_get_str "$BODY" ip)")"
    if [[ -z "$IP" || "$IP" == "unknown" ]]; then
      reply_err "bad_ip"
      exit 0
    fi
    jq --arg ip "$IP" 'del(.[$ip])' "$BLOCK_FILE" 2>/dev/null | atomic_write "$BLOCK_FILE" 0660 || true
    rm -f "${FAIL_DIR}/${IP}.count"
    echo "$(date -Is) unblock ip=$IP by=$SESSION_USER" >> "$AUTH_LOG"
    reply '{"ok":true}'
    ;;
  rename_user)
    OLD_USER="$(json_get_str "$BODY" old_username)"
    NEW_USER="$(json_get_str "$BODY" new_username)"
    [[ -n "$OLD_USER" && -n "$NEW_USER" ]] || { reply_err "bad_request"; exit 0; }
    [[ "$NEW_USER" =~ ^[A-Za-z0-9_.-]{1,32}$ ]] || { reply_err "bad_username"; exit 0; }
    if ! users_json | jq -e --arg u "$OLD_USER" '.users[]?|select(.username==$u)' >/dev/null 2>&1; then
      reply_err "user_not_found"
      exit 0
    fi
    if users_json | jq -e --arg u "$NEW_USER" '.users[]?|select(.username==$u)' >/dev/null 2>&1; then
      reply_err "user_exists"
      exit 0
    fi
    rename_user "$OLD_USER" "$NEW_USER" || { reply_err "rename_failed"; exit 0; }
    echo "$(date -Is) rename_user from=$OLD_USER to=$NEW_USER by=$SESSION_USER" >> "$AUTH_LOG"
    reply '{"ok":true}'
    ;;
  reset_password)
    TARGET="$(json_get_str "$BODY" username)"
    NEWPASS="$(json_get_str "$BODY" new_password)"
    [[ -n "$TARGET" && -n "$NEWPASS" ]] || { reply_err "bad_request"; exit 0; }
    if ! users_json | jq -e --arg u "$TARGET" '.users[]?|select(.username==$u)' >/dev/null 2>&1; then
      reply_err "user_not_found"
      exit 0
    fi
    set_user_password "$TARGET" "$NEWPASS" || { reply_err "set_password_failed"; exit 0; }
    echo "$(date -Is) reset_password user=$TARGET by=$SESSION_USER" >> "$AUTH_LOG"
    reply '{"ok":true}'
    ;;
  *)
    reply_err "bad_action"
    ;;
esac
