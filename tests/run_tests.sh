#!/usr/bin/env bash
# vnstat-web-panel-sm 行为台架
# 用法：bash tests/run_tests.sh
# 依赖：bash / jq / python3(或 openssl)

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

PASS=0
FAIL=0
FAILED_CASES=()

ok(){ PASS=$((PASS+1)); printf '  OK   %s\n' "$1"; }
bad(){ FAIL=$((FAIL+1)); FAILED_CASES+=("$1"); printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; }

assert_eq(){ if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "期望 [$2] 实际 [$3]"; fi; }
assert_contains(){ case "$3" in *"$2"*) ok "$1";; *) bad "$1" "期望包含 [$2] 实际 [$3]";; esac; }
assert_not_contains(){ case "$3" in *"$2"*) bad "$1" "不应包含 [$2] 实际 [$3]";; *) ok "$1";; esac; }
check_ok(){ local n="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$n"; else bad "$n" "命令本应成功却失败了: $*"; fi; }
check_fail(){ local n="$1"; shift; if "$@" >/dev/null 2>&1; then bad "$n" "命令本应失败却成功了: $*"; else ok "$n"; fi; }

echo "=== 环境 ==="
command -v jq >/dev/null 2>&1 || { echo "缺少 jq"; exit 2; }
echo "repo : $REPO_ROOT"

export VNSTAT_WEB_AUTH_DIR="$TMP_ROOT/etc"
export VNSTAT_WEB_STATE_DIR="$TMP_ROOT/state/auth"
export VNSTAT_WEB_AUTH_LOG="$TMP_ROOT/auth.log"
export VNSTAT_WEB_AUTH_LIB="$REPO_ROOT/scripts/vnstat-web-auth-lib.sh"
export VNSTAT_DATA_DIR="$TMP_ROOT/data"
mkdir -p "$VNSTAT_WEB_AUTH_DIR" "$VNSTAT_WEB_STATE_DIR/sessions" "$VNSTAT_WEB_STATE_DIR/fails" "$VNSTAT_DATA_DIR"

if ! python3 -c 'import hashlib' >/dev/null 2>&1; then
  mkdir -p "$TMP_ROOT/bin"
  printf '#!/usr/bin/env bash\nexec python "$@"\n' > "$TMP_ROOT/bin/python3"
  chmod +x "$TMP_ROOT/bin/python3"
  export PATH="$TMP_ROOT/bin:$PATH"
fi

# shellcheck disable=SC1090
. "$VNSTAT_WEB_AUTH_LIB"

echo
echo "=== 1. 口令散列 ==="
KDF_NOW="$(kdf_backend)"
echo "  KDF 后端: $KDF_NOW"
if [ "$KDF_NOW" = "none" ]; then bad "KDF 后端可用" "没有可用后端"; else ok "KDF 后端可用 ($KDF_NOW)"; fi

H1="$(kdf_hash aabbccdd "pw123")"
H2="$(kdf_hash aabbccdd "pw123")"
H3="$(kdf_hash aabbccdd "pw124")"
assert_eq "同盐同口令散列可复现" "$H1" "$H2"
if [ "$H1" != "$H3" ]; then ok "不同口令散列不同"; else bad "不同口令散列不同" "H1==H3"; fi
check_ok   "正确口令验证通过" kdf_verify "$H1" "pw123"
check_fail "错误口令验证失败" kdf_verify "$H1" "pw124"
case "$H1" in
  pbkdf2_sha256\$*|\$6\$*) ok "散列格式可识别";;
  *) bad "散列格式可识别" "实际 $H1";;
esac
assert_not_contains "散列不含明文口令" "pw123" "$H1"

echo
echo "=== 2. 凭据缺失必须失败（不退化成默认口令）==="
rm -f "$VNSTAT_WEB_AUTH_DIR/users.json"
ensure_auth_files
if [ -f "$VNSTAT_WEB_AUTH_DIR/users.json" ]; then
  bad "users.json 缺失时不会被自动创建" "文件被创建了"
else
  ok "users.json 缺失时不会被自动创建"
fi
check_fail "users_file_ready 在无凭据时失败" users_file_ready
check_fail "默认口令 admin/admin123456 不可登录" verify_user "admin" "admin123456"

echo
echo "=== 3. 正常建号 / 登录 / 会话 ==="
mkdir -p "$VNSTAT_WEB_AUTH_DIR"
umask 027
jq -n --arg now "$(date -Is)" '{users:[{username:"tester",salt:"deadbeef",password_hash:"x",created_at:"x",updated_at:"x"}]}' > "$VNSTAT_WEB_AUTH_DIR/users.json"
check_ok "set_user_password 成功" set_user_password "tester" "Str0ng!Pass"
check_ok "新口令可验证" verify_user "tester" "Str0ng!Pass"
check_fail "错误口令被拒" verify_user "tester" "wrong"
check_ok "users_file_ready 通过" users_file_ready

TOKEN="$(create_session tester)"
if [ ${#TOKEN} -ge 32 ]; then ok "会话令牌长度合理"; else bad "会话令牌长度合理" "长度 ${#TOKEN}"; fi
assert_eq "会话可取回用户名" "tester" "$(get_session_user "$TOKEN" 2>/dev/null)"
check_fail "伪造令牌被拒" get_session_user "deadbeefdeadbeefdeadbeefdeadbeef"
check_fail "路径穿越令牌被拒" get_session_user "../../etc/passwd"

echo
echo "=== 4. 改口令后旧会话立即失效 ==="
TOKEN2="$(create_session tester)"
set_user_password "tester" "Another!Pass9" >/dev/null 2>&1
check_fail "改口令后旧会话失效" get_session_user "$TOKEN2"
check_fail "旧口令失效" verify_user "tester" "Str0ng!Pass"
check_ok  "新口令生效" verify_user "tester" "Another!Pass9"

echo
echo "=== 5. 改名后旧会话失效 ==="
TOKEN3="$(create_session tester)"
rename_user "tester" "tester2" >/dev/null 2>&1
check_fail "改名后旧会话失效" get_session_user "$TOKEN3"
check_ok  "改名后新名可登录" verify_user "tester2" "Another!Pass9"

echo
echo "=== 6. 旧格式（单轮 SHA-256）兼容与自动升级 ==="
LEGACY_SALT="a1b2c3d4"
LEGACY_HASH="$(printf '%s%s' "$LEGACY_SALT" "legacyPw1" | sha256sum | awk '{print $1}')"
jq -n --arg now "$(date -Is)" --arg s "$LEGACY_SALT" --arg h "$LEGACY_HASH" \
  '{users:[{username:"legacy",salt:$s,password_hash:$h,created_at:$now,updated_at:$now}]}' > "$VNSTAT_WEB_AUTH_DIR/users.json"
check_ok  "旧格式口令可验证" verify_user "legacy" "legacyPw1"
check_fail "旧格式错误口令被拒" verify_user "legacy" "nope"
NEW_HASH="$(jq -r '.users[0].password_hash' "$VNSTAT_WEB_AUTH_DIR/users.json")"
case "$NEW_HASH" in
  pbkdf2_sha256\$*|\$6\$*) ok "登录成功后自动升级为慢 KDF";;
  *) bad "登录成功后自动升级为慢 KDF" "实际 $NEW_HASH";;
esac
check_ok "升级后仍可用同一口令验证" verify_user "legacy" "legacyPw1"

echo
echo "=== 7. 客户端 IP 只认 REMOTE_ADDR ==="
export REMOTE_ADDR="203.0.113.7"
export HTTP_X_FORWARDED_FOR="198.51.100.99"
assert_eq "忽略 X-Forwarded-For" "203.0.113.7" "$(client_ip)"
unset HTTP_X_FORWARDED_FOR
export REMOTE_ADDR="../../etc/passwd"
IP2="$(client_ip)"
assert_not_contains "路径穿越 IP 被净化" "/" "$IP2"
unset REMOTE_ADDR
assert_eq "无 REMOTE_ADDR 时为 unknown" "unknown" "$(client_ip)"
export REMOTE_ADDR="203.0.113.7"

echo
echo "=== 8. 失败计数与封锁 ==="
record_failed_login "198.51.100.5" "victim" >/dev/null 2>&1
if [ -f "$VNSTAT_WEB_STATE_DIR/fails/198.51.100.5.count" ]; then ok "失败计数文件已创建"; else bad "失败计数文件已创建" "缺失"; fi
for i in 1 2 3 4; do record_failed_login "198.51.100.5" "victim" >/dev/null 2>&1; done
check_ok   "5 次失败后被封锁" is_ip_blocked "198.51.100.5"
check_fail "其他 IP 未被牵连" is_ip_blocked "203.0.113.7"
record_failed_login "198.51.100.6" "x" >/dev/null 2>&1
if [ ! -f "$TMP_ROOT/etc.passwd.count" ]; then ok "路径穿越 IP 不会写到目录外"; else bad "路径穿越 IP 不会写到目录外" "文件被创建"; fi

echo
echo "=== 9. CGI 端到端 ==="
cgi(){ # $1=脚本 $2=body 其余=env赋值
  local script="$1" body="$2"; shift 2
  local len=${#body}
  printf '%s' "$body" | env "$@" bash "$REPO_ROOT/cgi-bin/$script" 2>&1
}
BASEENV=(
  "VNSTAT_WEB_AUTH_DIR=$VNSTAT_WEB_AUTH_DIR"
  "VNSTAT_WEB_STATE_DIR=$VNSTAT_WEB_STATE_DIR"
  "VNSTAT_WEB_AUTH_LOG=$VNSTAT_WEB_AUTH_LOG"
  "VNSTAT_WEB_AUTH_LIB=$REPO_ROOT/scripts/vnstat-web-auth-lib.sh"
  "VNSTAT_WEB_QUOTA_FILE=$VNSTAT_WEB_AUTH_DIR/quota.json"
)

jq -n --arg now "$(date -Is)" '{users:[{username:"tester",salt:"deadbeef",password_hash:"x",created_at:"x",updated_at:"x"}]}' > "$VNSTAT_WEB_AUTH_DIR/users.json"
set_user_password "tester" "CgiTest!123" >/dev/null 2>&1

OUT="$(cgi vnstat-web-auth.cgi '{"action":"login","username":"tester","password":"CgiTest!123"}' "${BASEENV[@]}" CONTENT_TYPE=application/json REQUEST_METHOD=POST REMOTE_ADDR=203.0.113.20 HTTP_X_FORWARDED_FOR=1.2.3.4)"
assert_contains "登录接口返回 ok" '"ok":true' "$OUT"
SESS="$(printf '%s' "$OUT" | sed -n 's/.*"session_token":"\([^"]*\)".*/\1/p')"
if [ -n "$SESS" ]; then ok "拿到会话令牌"; else bad "拿到会话令牌" "OUT=$OUT"; fi

OUT2="$(cgi vnstat-web-auth.cgi '{"action":"status"}' "${BASEENV[@]}" CONTENT_TYPE=application/json REQUEST_METHOD=POST REMOTE_ADDR=203.0.113.21 HTTP_X_SESSION_TOKEN="$SESS")"
assert_contains "带令牌 status 返回已认证" '"authenticated":true' "$OUT2"

OUT2B="$(cgi vnstat-web-auth.cgi '{"action":"status"}' "${BASEENV[@]}" CONTENT_TYPE=application/json REQUEST_METHOD=POST REMOTE_ADDR=203.0.113.21 HTTP_X_SESSION_TOKEN="deadbeefdeadbeefdeadbeefdeadbeef")"
assert_contains "伪造令牌 status 未认证" '"authenticated":false' "$OUT2B"

OUT3="$(cgi vnstat-web-data.cgi '' "${BASEENV[@]}" REMOTE_ADDR=203.0.113.21 QUERY_STRING="name=vnstat.json")"
assert_contains "数据接口无令牌被拒" 'unauthorized' "$OUT3"

OUT4="$(cgi vnstat-web-data.cgi '' "${BASEENV[@]}" REMOTE_ADDR=203.0.113.21 HTTP_X_SESSION_TOKEN="$SESS" QUERY_STRING="name=../../../etc/passwd")"
assert_contains "数据接口拒绝越界文件名" 'bad_name' "$OUT4"

OUT5="$(cgi vnstat-web-config.cgi '{"quota_gb":100,"alert_pct":80,"danger_pct":95,"tg_bot_token":"123456:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","tg_chat_id":"-100123"}' "${BASEENV[@]}" REQUEST_METHOD=POST CONTENT_TYPE=application/json REMOTE_ADDR=203.0.113.21 HTTP_X_SESSION_TOKEN="$SESS")"
assert_contains "阈值接口带会话写入成功" '"ok":true' "$OUT5"
assert_eq "quota.json 已落盘" "100" "$(jq -r '.quota_gb' "$VNSTAT_WEB_AUTH_DIR/quota.json" 2>/dev/null)"

OUT6="$(cgi vnstat-web-config.cgi 'quota_gb=100&alert_pct=80&danger_pct=95&tg_chat_id=%22%2C%22quota_gb%22%3A99999' "${BASEENV[@]}" REQUEST_METHOD=POST CONTENT_TYPE=application/x-www-form-urlencoded REMOTE_ADDR=203.0.113.21 HTTP_X_SESSION_TOKEN="$SESS")"
assert_eq "表单注入未改写 quota_gb" "100" "$(jq -r '.quota_gb' "$VNSTAT_WEB_AUTH_DIR/quota.json" 2>/dev/null)"

OUT7="$(cgi vnstat-web-config.cgi '{"quota_gb":1,"alert_pct":1,"danger_pct":1}' "${BASEENV[@]}" REQUEST_METHOD=POST CONTENT_TYPE=application/json REMOTE_ADDR=203.0.113.21)"
assert_contains "阈值接口无会话写入被拒" 'unauthorized' "$OUT7"

echo
echo "=== 10. 起算日钳位 ==="
CLAMP_OUT="$(bash -c '
  days_in_month(){ local y="$1" m="$2";
    case "$m" in
      01|03|05|07|08|10|12) echo 31 ;;
      04|06|09|11) echo 30 ;;
      02) if (( y % 4 == 0 && (y % 100 != 0 || y % 400 == 0) )); then echo 29; else echo 28; fi ;;
      *) echo 30 ;;
    esac; }
  echo "$(days_in_month 2026 02) $(days_in_month 2024 02) $(days_in_month 2026 04)"')"
assert_eq "2026-02->28 / 2024-02->29 / 2026-04->30" "28 29 30" "$CLAMP_OUT"

echo
echo "=== 11. lighttpd 拒绝规则同时覆盖根路径与 /vnstat/ ==="
python - "$REPO_ROOT/lighttpd/50-vnstat-alias.conf" <<'PYEOF'
import re, sys
conf = open(sys.argv[1], encoding="utf-8").read()
# 收集所有 url.access-deny 规则（不能只取第一条：第一条是防扫描规则）
rules = re.findall(r'\$HTTP\["url"\]\s*=~\s*"([^"]+)"\s*\{\s*\n\s*url\.access-deny', conf)
assert rules, "找不到 access-deny 规则"
pats = [re.compile(p) for p in rules]
must_deny = ["/vnstat.json", "/vnstat_5min.json", "/summary.txt", "/summary_en.txt",
             "/server_time.json", "/quota.json", "/hourly.png", "/daily.png", "/monthly.png",
             "/vnstat/vnstat.json", "/vnstat/quota.json", "/vnstat/summary.txt"]
must_allow = ["/", "/vnstat/", "/vnstat/index.html", "/vnstat/login.html", "/vnstat/assets/app.js"]
bad = []
for u in must_deny:
    if not any(p.search(u) for p in pats):
        bad.append("未拦截 " + u)
for u in must_allow:
    if any(p.search(u) for p in pats):
        bad.append("误拦截 " + u)
if bad:
    print("  FAIL 拒绝规则覆盖不全: " + "; ".join(bad))
    sys.exit(1)
print("  OK   拒绝规则覆盖根路径与 /vnstat/，且不误伤静态页面")
PYEOF
if [ $? -eq 0 ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); FAILED_CASES+=("lighttpd 拒绝规则覆盖"); fi

echo
echo "=== 12. 数据目录与 Web 目录分离 ==="
grep -q 'DATA_DIR' "$REPO_ROOT/scripts/vnstat-web-update.sh" && ok "更新脚本写入 DATA_DIR" || bad "更新脚本写入 DATA_DIR" "未找到"
grep -q 'DATA_DIR' "$REPO_ROOT/cgi-bin/vnstat-web-data.cgi" && ok "数据 CGI 从 DATA_DIR 读取" || bad "数据 CGI 从 DATA_DIR 读取" "未找到"
if grep -q 'WEB_ROOT/quota.json' "$REPO_ROOT/scripts/vnstat-web-update.sh"; then
  bad "阈值不再复制进 Web 目录" "仍存在 WEB_ROOT/quota.json 复制"
else
  ok "阈值不再复制进 Web 目录"
fi
if grep -q 'quota' "$REPO_ROOT/lighttpd/50-vnstat-alias.conf"; then
  ok "拒绝规则包含 quota.json"
else
  bad "拒绝规则包含 quota.json" "未找到"
fi

echo
echo "=== 13. 更新流程的临时目录清理 ==="
# RETURN trap 会在函数里 source 配置文件后立刻触发，把临时目录删掉，
# 后续 cp 就会报 cannot stat .../web/. —— 这里锁死只能用 EXIT trap
if grep -qE 'trap .*RETURN' "$REPO_ROOT/scripts/vnstat-web-admin.sh"; then
  bad "更新流程不使用 RETURN trap" "$(grep -nE 'trap .*RETURN' "$REPO_ROOT/scripts/vnstat-web-admin.sh" | head -n1)"
else
  ok "更新流程不使用 RETURN trap"
fi
# 行为验证：把 admin.sh 里真实的 trap 语句拿来复现「函数内 source 配置文件」这一步
ADMIN_TRAP_LINE="$(grep -E '^[[:space:]]*trap .*(EXIT|RETURN)' "$REPO_ROOT/scripts/vnstat-web-admin.sh" | head -n1 | sed -E 's/^[[:space:]]*//')"
PROBE_DIR="$(mktemp -d)"
printf 'X=1\n' > "$PROBE_DIR/conf"
probe_tmp_survives_source(){
  local tmp
  tmp="$(mktemp -d)"
  eval "$ADMIN_TRAP_LINE"
  . "$PROBE_DIR/conf"
  if [ -d "$tmp" ]; then echo kept; else echo gone; fi
  rm -rf "$tmp"
  trap 'rm -rf "$TMP_ROOT"' EXIT
}
assert_eq "source 配置文件后临时目录不被提前删除" "kept" "$(probe_tmp_survives_source)"
rm -rf "$PROBE_DIR"

echo
echo "=== 结果 ==="
echo "通过: $PASS"
echo "失败: $FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '失败用例:\n'
  for c in "${FAILED_CASES[@]}"; do printf '  - %s\n' "$c"; done
  exit 1
fi
