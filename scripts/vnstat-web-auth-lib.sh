#!/usr/bin/env bash
set -Eeuo pipefail

# 路径可用环境变量覆盖（仅用于测试；CGI 场景下环境由服务器控制，客户端无法影响）
AUTH_DIR="${VNSTAT_WEB_AUTH_DIR:-/etc/vnstat-web}"
USERS_FILE="${AUTH_DIR}/users.json"
AUTH_CFG_FILE="${AUTH_DIR}/auth.json"
QUOTA_FILE="${AUTH_DIR}/quota.json"
API_TOKEN_FILE="${AUTH_DIR}/api_token"
STATE_DIR="${VNSTAT_WEB_STATE_DIR:-/var/lib/vnstat-web/auth}"
SESS_DIR="${STATE_DIR}/sessions"
FAIL_DIR="${STATE_DIR}/fails"
BLOCK_FILE="${STATE_DIR}/blocked_ips.json"
AUTH_LOG="${VNSTAT_WEB_AUTH_LOG:-/var/log/vnstat-web-auth.log}"

# 生成的统计数据目录：刻意放在 Web 目录之外，不经过 HTTP 直接暴露。
# 只有 data.cgi 会从这里读，且需要有效会话。
DATA_DIR="${VNSTAT_DATA_DIR:-/var/lib/vnstat-web/data}"

AUTH_KDF_ITER="${AUTH_KDF_ITER:-200000}"
CLEANUP_INTERVAL=300

mkdir -p "$AUTH_DIR" "$SESS_DIR" "$FAIL_DIR" "$STATE_DIR" 2>/dev/null || true

# ============ 基础工具 ============

log_safe(){
  # 去掉控制字符，避免日志/文件名被注入
  printf '%s' "${1:-}" | tr -d '\000-\037\177' | cut -c1-200
}

safe_ip(){
  # 只接受 IPv4/IPv6 字面量，其余一律归为 unknown（防止路径穿越）
  local ip="${1:-}"
  if [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || { [[ "$ip" == *:* ]] && [[ "$ip" =~ ^[0-9A-Fa-f:]{2,45}$ ]]; }; then
    printf '%s' "$ip"
  else
    printf 'unknown'
  fi
}

client_ip(){
  # 只采信 lighttpd 直接给出的 REMOTE_ADDR。
  # 不采信 X-Forwarded-For 等客户端可控的头，否则失败计数/封锁都可被绕过。
  safe_ip "${REMOTE_ADDR:-unknown}"
}

rand_hex(){
  local n="${1:-16}"
  openssl rand -hex "$n" 2>/dev/null || head -c "$n" /dev/urandom | od -An -tx1 | tr -d ' \n'
}

atomic_write(){
  # $1=目标文件 $2=权限(可选)；内容从 stdin 读。同目录临时文件 + rename，避免半截文件
  local target="$1" mode="${2:-}" dir tmp
  dir="$(dirname "$target")"
  tmp="$(mktemp "${dir}/.tmp.XXXXXX" 2>/dev/null || mktemp)" || return 1
  if ! cat > "$tmp"; then rm -f "$tmp"; return 1; fi
  [[ -n "$mode" ]] && { chmod "$mode" "$tmp" 2>/dev/null || true; }
  if ! mv -f "$tmp" "$target"; then rm -f "$tmp"; return 1; fi
  return 0
}

users_json(){
  # 永远返回一个可解析的 JSON 对象；文件缺失/损坏时返回 {}
  [[ -f "$USERS_FILE" ]] || { echo '{}'; return 0; }
  jq '.' "$USERS_FILE" 2>/dev/null || echo '{}'
}

users_file_ready(){
  # 认证库是否可用：users.json 存在、非空、且至少有一个用户。
  # 不再自动创建默认账号——凭据丢失时必须显式失败，不能静默退化成弱口令。
  [[ -s "$USERS_FILE" ]] || return 1
  users_json | jq -e '(.users|type)=="array" and (.users|length)>0' >/dev/null 2>&1
}

users_update(){
  # 原子更新 users.json：$1=jq 过滤器，其余为 jq 参数。
  # 先算后写，jq 失败时保留原文件，绝不写出空文件把认证库写废。
  local filter="$1"; shift
  local out
  out="$(users_json | jq "$@" "$filter" 2>/dev/null)" || return 1
  [[ -n "$out" ]] || return 1
  printf '%s\n' "$out" | atomic_write "$USERS_FILE" 0660
}

# ============ 口令散列 ============
# 首选 PBKDF2-HMAC-SHA256（python3），退化用 openssl sha512-crypt；
# 两者都是慢 KDF。绝不再用单轮 SHA-256。

_KDF_PY='
import os, sys, hashlib, hmac
mode = sys.argv[1]
iters = int(sys.argv[2])
try:
    pw = sys.stdin.buffer.read()
    if pw.endswith(b"\r\n"):
        pw = pw[:-2]
    elif pw.endswith(b"\n") or pw.endswith(b"\r"):
        pw = pw[:-1]
    if mode == "hash":
        # 盐在散列串里存的是 hex，校验时按 hex 解码还原。
        # 两边必须用同一套字节，否则散列与校验对不上。
        salt = bytes.fromhex(sys.argv[3])
        sys.stdout.write(hashlib.pbkdf2_hmac("sha256", pw, salt, iters).hex())
        sys.exit(0)
    if mode == "verify":
        expected = os.environ.get("VNSTAT_WEB_EXPECT", "")
        _, it_s, s_hex, h_hex = expected.split("$", 3)
        got = hashlib.pbkdf2_hmac("sha256", pw, bytes.fromhex(s_hex), int(it_s)).hex()
        sys.exit(0 if hmac.compare_digest(got, h_hex) else 1)
    sys.exit(5)
except SystemExit:
    raise
except Exception:
    sys.exit(4)
'

kdf_backend(){
  # 返回可用的 KDF 后端：pbkdf2 / sha512crypt / none
  if command -v python3 >/dev/null 2>&1 && python3 -c 'import hashlib,hmac' >/dev/null 2>&1; then
    echo pbkdf2
  elif printf 'x' | openssl passwd -6 -stdin >/dev/null 2>&1; then
    echo sha512crypt
  else
    echo none
  fi
}

kdf_hash(){
  # $1=salt_hex $2=password -> 完整 hash 串；失败返回 1
  # 盐走参数、口令走 stdin：盐不经过管道，避免管道换行转换把盐改掉
  local salt="$1" password="$2" digest backend
  backend="$(kdf_backend)"
  case "$backend" in
    pbkdf2)
      digest="$(printf '%s' "$password" | python3 -c "$_KDF_PY" hash "$AUTH_KDF_ITER" "$salt" 2>/dev/null)" || return 1
      [[ -n "$digest" ]] || return 1
      printf 'pbkdf2_sha256$%s$%s$%s' "$AUTH_KDF_ITER" "$salt" "$digest"
      ;;
    sha512crypt)
      digest="$(printf '%s' "$password" | openssl passwd -6 -stdin -salt "${salt:0:16}" 2>/dev/null)" || return 1
      [[ -n "$digest" ]] || return 1
      printf '%s' "$digest"
      ;;
    *)
      return 1
      ;;
  esac
}

sha512_salt_of(){
  # 从 $6$rounds$salt$hash 里取出 salt
  local h="$1"
  if [[ "$h" =~ ^\$6\$([0-9]+\$)?([^$]+)\$ ]]; then
    printf '%s' "${BASH_REMATCH[2]}"
  fi
}

kdf_verify(){
  # $1=完整 hash 串 $2=password；匹配返回 0
  local stored="$1" password="$2" got salt
  case "$stored" in
    pbkdf2_sha256\$*)
      printf '%s' "$password" | VNSTAT_WEB_EXPECT="$stored" python3 -c "$_KDF_PY" verify "$AUTH_KDF_ITER" >/dev/null 2>&1
      ;;
    \$6\$*)
      salt="$(sha512_salt_of "$stored")"
      [[ -n "$salt" ]] || return 1
      got="$(printf '%s' "$password" | openssl passwd -6 -stdin -salt "$salt" 2>/dev/null)" || return 1
      [[ "$got" == "$stored" ]]
      ;;
    *)
      return 1
      ;;
  esac
}

legacy_hash_from_salt(){
  # 旧格式（单轮 SHA-256），仅用于存量账号的验证与一次性升级
  printf '%s%s' "$1" "$2" | sha256sum | awk '{print $1}'
}

password_hash_from_salt(){
  # 兼容旧调用名：新散列；失败返回 1
  kdf_hash "$@"
}

verify_user(){
  local username="$1" password="$2" stored salt legacy
  users_file_ready || return 1
  stored="$(users_json | jq -r --arg u "$username" '.users[]?|select(.username==$u)|.password_hash // empty' 2>/dev/null || true)"
  [[ -n "$stored" ]] || return 1
  case "$stored" in
    pbkdf2_sha256\$*|\$6\$*)
      kdf_verify "$stored" "$password"
      ;;
    *)
      # 旧格式兼容：salt+password 的单轮 sha256。验证通过后透明升级为慢 KDF。
      salt="$(users_json | jq -r --arg u "$username" '.users[]?|select(.username==$u)|.salt // empty' 2>/dev/null || true)"
      [[ -n "$salt" ]] || return 1
      legacy="$(legacy_hash_from_salt "$salt" "$password")"
      users_json | jq -e --arg u "$username" --arg h "$legacy" '.users[]?|select(.username==$u and .password_hash==$h)' >/dev/null 2>&1 || return 1
      upgrade_password_hash "$username" "$password" || true
      return 0
      ;;
  esac
}

upgrade_password_hash(){
  # 旧格式账号在登录成功后透明升级为慢 KDF；失败不影响登录
  local username="$1" password="$2" salt hash
  salt="$(rand_hex 8)"
  hash="$(kdf_hash "$salt" "$password")" || return 1
  users_update '(.users[]|select(.username==$u)|.salt)=$s | (.users[]|select(.username==$u)|.password_hash)=$h | (.users[]|select(.username==$u)|.updated_at)=$n' \
    --arg u "$username" --arg s "$salt" --arg h "$hash" --arg n "$(date -Is)"
}

# ============ 用户与口令 ============

set_user_password(){
  # $1=username $2=password；成功返回 0
  local username="$1" password="$2" salt hash now
  [[ -n "$username" && -n "$password" ]] || return 1
  salt="$(rand_hex 8)"
  hash="$(kdf_hash "$salt" "$password")" || return 1
  now="$(date -Is)"
  users_update '(.users[]|select(.username==$u)|.salt)=$s | (.users[]|select(.username==$u)|.password_hash)=$h | (.users[]|select(.username==$u)|.updated_at)=$n' \
    --arg u "$username" --arg s "$salt" --arg h "$hash" --arg n "$now" || return 1
  # 口令变更后，所有旧会话立即失效
  destroy_all_sessions
  return 0
}

rename_user(){
  local old_user="$1" new_user="$2" now
  now="$(date -Is)"
  users_update '(.users[]|select(.username==$o)|.username)=$n | (.users[]|select(.username==$n)|.updated_at)=$now' \
    --arg o "$old_user" --arg n "$new_user" --arg now "$now" || return 1
  destroy_all_sessions
  return 0
}

# ============ 配置 ============

get_auth_cfg(){
  local k="$1" def="$2"
  if [[ -f "$AUTH_CFG_FILE" ]]; then
    jq -r --arg k "$k" --arg d "$def" '.[$k] // $d' "$AUTH_CFG_FILE" 2>/dev/null || echo "$def"
  else
    echo "$def"
  fi
}

ensure_auth_files(){
  local ttl maxf
  ttl="$(get_auth_cfg session_ttl_seconds 43200)"
  maxf="$(get_auth_cfg max_login_failures 5)"
  if [[ ! -f "$AUTH_CFG_FILE" ]]; then
    umask 027
    printf '{"session_ttl_seconds":%s,"max_login_failures":%s}\n' "$ttl" "$maxf" | atomic_write "$AUTH_CFG_FILE" 0660 || true
  fi
  if [[ ! -f "$BLOCK_FILE" ]]; then
    echo '{}' | atomic_write "$BLOCK_FILE" 0660 || true
  fi
  # 注意：这里刻意不创建 users.json。
  # 凭据丢失时认证必须失败（auth_not_configured），而不是退化成 admin/admin123456。
}

# ============ 失败计数与封锁 ============

is_ip_blocked(){
  local ip="$1"
  [[ -f "$BLOCK_FILE" ]] || return 1
  jq -e --arg ip "$ip" 'has($ip)' "$BLOCK_FILE" >/dev/null 2>&1
}

record_failed_login(){
  local ip="$1" username="$2"
  local maxf failfile count now
  ip="$(safe_ip "$ip")"
  maxf="$(get_auth_cfg max_login_failures 5)"
  failfile="${FAIL_DIR}/${ip}.count"
  count=0
  [[ -f "$failfile" ]] && count="$(cat "$failfile" 2>/dev/null || echo 0)"
  [[ "$count" =~ ^[0-9]+$ ]] || count=0
  count=$((count + 1))
  printf '%s\n' "$count" > "$failfile"
  now="$(date -Is)"
  if (( count >= maxf )); then
    jq --arg ip "$ip" --arg now "$now" --arg user "$(log_safe "$username")" '.[$ip]={blocked_at:$now,reason:"too_many_failures",username:$user}' "$BLOCK_FILE" 2>/dev/null \
      | atomic_write "$BLOCK_FILE" 0660 || true
    echo "$now block ip=$ip user=$(log_safe "$username") reason=too_many_failures" >> "$AUTH_LOG"
  else
    echo "$now failed ip=$ip user=$(log_safe "$username") count=$count" >> "$AUTH_LOG"
  fi
}

clear_failed_login(){
  local ip
  ip="$(safe_ip "$1")"
  rm -f "${FAIL_DIR}/${ip}.count"
}

# ============ 会话 ============

create_session(){
  local username="$1" token now ttl expire
  now="$(date +%s)"
  ttl="$(get_auth_cfg session_ttl_seconds 43200)"
  expire=$((now + ttl))
  token="$(openssl rand -hex 24 2>/dev/null || head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  jq -n --arg u "$username" --argjson e "$expire" --arg c "$(date -Is)" '{username:$u,expire_at:$e,created_at:$c}' \
    | atomic_write "${SESS_DIR}/${token}.json" 0640 || return 1
  printf '%s' "$token"
}

get_session_user(){
  # 校验会话有效期，并且用户名必须仍然存在于用户库中
  local token="$1" f now exp user
  [[ -n "$token" ]] || return 1
  [[ "$token" =~ ^[0-9a-f]{16,64}$ ]] || return 1
  f="${SESS_DIR}/${token}.json"
  [[ -f "$f" ]] || return 1
  now="$(date +%s)"
  exp="$(jq -r '.expire_at // 0' "$f" 2>/dev/null || echo 0)"
  if (( now > exp )); then
    rm -f "$f"
    return 1
  fi
  user="$(jq -r '.username // empty' "$f" 2>/dev/null || true)"
  [[ -n "$user" ]] || return 1
  users_file_ready || return 1
  users_json | jq -e --arg u "$user" '.users[]?|select(.username==$u)' >/dev/null 2>&1 || return 1
  printf '%s' "$user"
}

destroy_session(){
  local token="$1"
  [[ -n "$token" && "$token" =~ ^[0-9a-f]{16,64}$ ]] && rm -f "${SESS_DIR}/${token}.json"
  return 0
}

destroy_all_sessions(){
  # 口令/账号变更后调用，使所有旧会话立即失效
  rm -f "${SESS_DIR}"/*.json 2>/dev/null || true
  return 0
}

session_token_from_env(){
  # 会话令牌只从请求头读取，不从 URL/正文取，避免令牌落进访问日志与浏览器历史
  local token="${HTTP_X_SESSION_TOKEN:-}"
  [[ "$token" =~ ^[0-9a-f]{16,64}$ ]] || token=""
  printf '%s' "$token"
}

cleanup_auth_runtime(){
  # 清理过期会话；限频到每 5 分钟一次，避免每次请求都全量扫描
  local now last stamp
  now="$(date +%s)"
  stamp="${STATE_DIR}/.cleanup_stamp"
  last=0
  [[ -f "$stamp" ]] && last="$(cat "$stamp" 2>/dev/null || echo 0)"
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  if (( now - last < CLEANUP_INTERVAL )); then
    return 0
  fi
  printf '%s\n' "$now" > "$stamp" 2>/dev/null || true
  while read -r f; do
    local old
    old="$(jq -r '.expire_at // 0' "$f" 2>/dev/null || echo 0)"
    (( old > 0 && now > old )) && rm -f "$f"
  done < <(find "$SESS_DIR" -type f -name '*.json' 2>/dev/null)
  return 0
}
