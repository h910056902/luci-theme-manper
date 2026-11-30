#!/bin/sh
# Claude 完整健康/风控检测（只读）
# 参考项目（仅借鉴检测思路，不包含绕过风控/多账号轮换实现）：
#   - yacuo/check-cc: 浏览器时区/语言/Locale/UA/字体等环境一致性信号
#   - cljhadream/GutastAI: 机房/VPN/代理/滥用标记扣分
#   - meliwanx/ccmiss: claude.ai/cdn-cgi/trace 直接观测 Claude 出口
#   - hamed-elfayome/Claude-Usage-Tracker: sessionKey/OAuth 用量与组织接口
#   - AmazingAng/auth2api: auth/forbidden/rate_limit/server/network 状态分类
# 本脚本不读取聊天内容，不创建会话，不发送模型请求，不尝试绕过 Cloudflare。

DIR=${KP_DIR_OVERRIDE:-/tmp/ocspeed}
CFG=${KP_CLAUDE_CFG_OVERRIDE:-/etc/openclash-helper/claude_credentials}
HIST=${KP_CLAUDE_HIST_OVERRIDE:-/etc/openclash-helper/claude_history.jsonl}
LOG=${KP_LOG_OVERRIDE:-/var/log/ocspeed.log}
mkdir -p "$DIR" "$(dirname "$CFG")" "$(dirname "$HIST")"
mkdir "$DIR/claude.lock" 2>/dev/null || { echo '{"ok":false,"busy":true,"msg":"已有 Claude 检测在运行"}'; exit 0; }
trap 'rmdir "$DIR/claude.lock" 2>/dev/null' EXIT HUP INT TERM

json_esc() { printf '%s' "$1" | tr -d '\n\r\t' | sed 's/\\/\\\\/g; s/"/\\"/g'; }
log() { echo "$(date '+%F %T') [claude] $1" >> "$LOG"; }
cfg_get() { [ -f "$CFG" ] && sed -n "s/^$1=//p" "$CFG" | head -1; }
fp() { [ -n "$1" ] && printf '%s' "$1" | sed 's/.*\(....\)$/\1/' || printf ''; }
num_or_dash() { case "$1" in ''|*[!0-9.]*) printf '%s' '-' ;; *) printf '%s' "$1" ;; esac; }

PORT=$(uci -q get openclash.config.http_port 2>/dev/null)
[ -z "$PORT" ] && PORT=7890
PROXY="http://127.0.0.1:$PORT"
UA='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36'

API_KEY=$(cfg_get API_KEY)
SESSION_KEY=$(cfg_get SESSION_KEY)
EXTRA_COOKIES=$(cfg_get EXTRA_COOKIES)
OAUTH_TOKEN=$(cfg_get OAUTH_TOKEN)
TMP="$DIR/claude.$$"
trap 'rm -f "$TMP".* 2>/dev/null; rmdir "$DIR/claude.lock" 2>/dev/null' EXIT HUP INT TERM

# ---------- 网络 / 出口 ----------
GENERIC_IP=''; COUNTRY=''; CC=''; ISP=''; ORG=''; ASN=''
HOSTING=0; PROXYFLAG=0; MOBILE=0
IPJSON=$(curl -s -m 12 -x "$PROXY" \
  'http://ip-api.com/json/?fields=status,country,countryCode,isp,org,as,mobile,proxy,hosting,query' 2>/dev/null)
if [ -n "$IPJSON" ] && printf '%s' "$IPJSON" | grep -q '"status":"success"'; then
  GENERIC_IP=$(printf '%s' "$IPJSON" | grep -o '"query":"[^"]*"' | head -1 | cut -d'"' -f4)
  COUNTRY=$(printf '%s' "$IPJSON" | grep -o '"country":"[^"]*"' | head -1 | cut -d'"' -f4)
  CC=$(printf '%s' "$IPJSON" | grep -o '"countryCode":"[^"]*"' | head -1 | cut -d'"' -f4)
  ISP=$(printf '%s' "$IPJSON" | grep -o '"isp":"[^"]*"' | head -1 | cut -d'"' -f4)
  ORG=$(printf '%s' "$IPJSON" | grep -o '"org":"[^"]*"' | head -1 | cut -d'"' -f4)
  ASN=$(printf '%s' "$IPJSON" | grep -o '"as":"[^"]*"' | head -1 | cut -d'"' -f4)
  printf '%s' "$IPJSON" | grep -q '"hosting":true' && HOSTING=1
  printf '%s' "$IPJSON" | grep -q '"proxy":true' && PROXYFLAG=1
  printf '%s' "$IPJSON" | grep -q '"mobile":true' && MOBILE=1
else
  WHO=$(curl -s -m 12 -x "$PROXY" 'https://ipwho.is/' 2>/dev/null)
  if [ -n "$WHO" ] && printf '%s' "$WHO" | grep -q '"success": *true'; then
    GENERIC_IP=$(printf '%s' "$WHO" | grep -o '"ip": *"[^"]*"' | head -1 | cut -d'"' -f4)
    COUNTRY=$(printf '%s' "$WHO" | grep -o '"country": *"[^"]*"' | head -1 | cut -d'"' -f4)
    CC=$(printf '%s' "$WHO" | grep -o '"country_code": *"[^"]*"' | head -1 | cut -d'"' -f4)
    ORG=$(printf '%s' "$WHO" | grep -o '"org": *"[^"]*"' | head -1 | cut -d'"' -f4)
    ISP=$(printf '%s' "$WHO" | grep -o '"isp": *"[^"]*"' | head -1 | cut -d'"' -f4)
    ASN=$(printf '%s' "$WHO" | grep -o '"asn": *[0-9]*' | head -1 | grep -o '[0-9]*')
  fi
fi

CLAUDE_IP=''; CLAUDE_LOC=''; CLAUDE_COLO=''; TRACE_CODE='000'
TRACE=$(curl -s -m 12 -x "$PROXY" -H 'Accept: text/plain' \
  -o "$TMP.trace" -w '%{http_code}' "https://claude.ai/cdn-cgi/trace?cc_probe=$(date +%s)" 2>/dev/null)
TRACE_CODE=${TRACE:-000}
if [ "$TRACE_CODE" = "200" ]; then
  CLAUDE_IP=$(sed -n 's/^ip=//p' "$TMP.trace" | head -1)
  CLAUDE_LOC=$(sed -n 's/^loc=//p' "$TMP.trace" | head -1)
  CLAUDE_COLO=$(sed -n 's/^colo=//p' "$TMP.trace" | head -1)
fi
IP_MATCH=0
if [ -n "$GENERIC_IP" ] && [ -n "$CLAUDE_IP" ]; then
  [ "$GENERIC_IP" = "$CLAUDE_IP" ] && IP_MATCH=1
fi

CLAUDE_HTTP='000'; CHALLENGE=0
CLAUDE_HTTP=$(curl -s -m 15 -x "$PROXY" -A "$UA" \
  -H 'Accept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8' \
  -H 'Accept-Language: en-US,en;q=0.9' -D "$TMP.home.hdr" -o "$TMP.home" \
  -w '%{http_code}' 'https://claude.ai/' 2>/dev/null)
CLAUDE_HTTP=${CLAUDE_HTTP:-000}
if grep -qi 'Just a moment\|cf-challenge\|cf-browser-verification' "$TMP.home" 2>/dev/null \
  || grep -qi '^cf-mitigated:' "$TMP.home.hdr" 2>/dev/null; then
  CHALLENGE=1
fi

SERVICE_STATUS='unknown'; SERVICE_DESC=''
STATUSJSON=$(curl -s -m 10 -x "$PROXY" 'https://status.claude.com/api/v2/status.json' 2>/dev/null)
if [ -n "$STATUSJSON" ]; then
  SERVICE_STATUS=$(printf '%s' "$STATUSJSON" | grep -o '"indicator":"[^"]*"' | head -1 | cut -d'"' -f4)
  SERVICE_DESC=$(printf '%s' "$STATUSJSON" | grep -o '"description":"[^"]*"' | head -1 | cut -d'"' -f4)
  [ -z "$SERVICE_STATUS" ] && SERVICE_STATUS='unknown'
fi

# ---------- API Key ----------
API_CONF=0; API_STATUS='not_configured'; API_HTTP='000'; API_MODELS=0; API_MSG=''
if [ -n "$API_KEY" ]; then
  API_CONF=1
  API_HTTP=$(curl -s -m 15 -x "$PROXY" -o "$TMP.api" -w '%{http_code}' \
    -H "x-api-key: $API_KEY" -H 'anthropic-version: 2023-06-01' \
    'https://api.anthropic.com/v1/models' 2>/dev/null)
  API_HTTP=${API_HTTP:-000}
  case "$API_HTTP" in
    200) API_STATUS='valid'; API_MODELS=$(grep -o '"id"' "$TMP.api" 2>/dev/null | wc -l) ;;
    401) API_STATUS='invalid'; API_MSG='API Key 无效或已撤销' ;;
    403) API_STATUS='forbidden'; API_MSG='权限/地区/出口被拒绝' ;;
    429) API_STATUS='rate_limited'; API_MSG='请求受到速率限制' ;;
    5*) API_STATUS='server_error'; API_MSG='Anthropic 服务端错误' ;;
    000) API_STATUS='network_error'; API_MSG='无法连接 Anthropic API' ;;
    *) API_STATUS='unknown'; API_MSG="HTTP $API_HTTP" ;;
  esac
fi

# ---------- 网页 sessionKey ----------
WEB_CONF=0; WEB_STATUS='not_configured'; WEB_HTTP='000'; WEB_ORGS=0; WEB_ORG=''; WEB_NAME=''
WEB_5H='-'; WEB_7D='-'; WEB_RESET5=''; WEB_RESET7=''; WEB_MSG=''
if [ -n "$SESSION_KEY" ]; then
  WEB_CONF=1
  COOKIE="sessionKey=$SESSION_KEY"
  [ -n "$EXTRA_COOKIES" ] && COOKIE="$COOKIE; $EXTRA_COOKIES"
  WEB_HTTP=$(curl -s -m 20 -x "$PROXY" -A "$UA" -o "$TMP.orgs" -D "$TMP.orgs.hdr" -w '%{http_code}' \
    -H "Cookie: $COOKIE" -H 'Accept: application/json' \
    -H 'Referer: https://claude.ai/' -H 'Origin: https://claude.ai' \
    'https://claude.ai/api/organizations' 2>/dev/null)
  WEB_HTTP=${WEB_HTTP:-000}
  case "$WEB_HTTP" in
    200)
      WEB_STATUS='valid'
      WEB_ORGS=$(grep -o '"uuid"' "$TMP.orgs" 2>/dev/null | wc -l)
      WEB_ORG=$(grep -o '"uuid":"[^"]*"' "$TMP.orgs" 2>/dev/null | head -1 | cut -d'"' -f4)
      WEB_NAME=$(grep -o '"name":"[^"]*"' "$TMP.orgs" 2>/dev/null | head -1 | cut -d'"' -f4)
      if [ -z "$WEB_ORG" ]; then
        WEB_STATUS='no_organization'; WEB_MSG='登录有效，但未返回组织'
      else
        UHTTP=$(curl -s -m 20 -x "$PROXY" -A "$UA" -o "$TMP.usage" -w '%{http_code}' \
          -H "Cookie: $COOKIE" -H 'Accept: application/json' \
          -H 'Referer: https://claude.ai/' -H 'Origin: https://claude.ai' \
          "https://claude.ai/api/organizations/$WEB_ORG/usage" 2>/dev/null)
        UHTTP=${UHTTP:-000}
        case "$UHTTP" in
          200)
            UJ=$(tr -d ' \n\r\t' < "$TMP.usage")
            FIVE=$(printf '%s' "$UJ" | grep -o '"five_hour":{[^}]*}' | head -1)
            SEVEN=$(printf '%s' "$UJ" | grep -o '"seven_day":{[^}]*}' | head -1)
            WEB_5H=$(printf '%s' "$FIVE" | grep -o '"utilization":[0-9.]*' | head -1 | cut -d: -f2)
            WEB_7D=$(printf '%s' "$SEVEN" | grep -o '"utilization":[0-9.]*' | head -1 | cut -d: -f2)
            WEB_RESET5=$(printf '%s' "$FIVE" | grep -o '"resets_at":"[^"]*"' | head -1 | cut -d'"' -f4)
            WEB_RESET7=$(printf '%s' "$SEVEN" | grep -o '"resets_at":"[^"]*"' | head -1 | cut -d'"' -f4)
            WEB_5H=$(num_or_dash "$WEB_5H"); WEB_7D=$(num_or_dash "$WEB_7D")
            ;;
          401) WEB_STATUS='expired'; WEB_MSG='sessionKey 已失效' ;;
          403)
            if grep -qi 'Just a moment\|cf-mitigated' "$TMP.usage" "$TMP.orgs.hdr" 2>/dev/null; then
              WEB_STATUS='cf_challenge'; WEB_MSG='Cloudflare 挑战，非账号失效结论'
            else
              WEB_STATUS='forbidden'; WEB_MSG='组织/用量接口拒绝访问'
            fi
            ;;
          429) WEB_STATUS='rate_limited'; WEB_MSG='用量接口限流' ;;
          *) WEB_STATUS='usage_unavailable'; WEB_MSG="用量接口 HTTP $UHTTP" ;;
        esac
      fi
      ;;
    401) WEB_STATUS='invalid'; WEB_MSG='sessionKey 无效或已过期' ;;
    403)
      if grep -qi 'Just a moment\|cf-challenge' "$TMP.orgs" 2>/dev/null \
        || grep -qi '^cf-mitigated:' "$TMP.orgs.hdr" 2>/dev/null; then
        WEB_STATUS='cf_challenge'; WEB_MSG='Cloudflare 挑战，不能据此判断账号状态'
      elif grep -qi 'restricted\|account_banned\|disabled' "$TMP.orgs" 2>/dev/null; then
        WEB_STATUS='restricted'; WEB_MSG='账号/组织受到限制'
      else
        WEB_STATUS='forbidden'; WEB_MSG='账号或组织权限被拒绝'
      fi
      ;;
    429) WEB_STATUS='rate_limited'; WEB_MSG='请求受到速率限制' ;;
    000) WEB_STATUS='network_error'; WEB_MSG='无法连接 claude.ai' ;;
    *) WEB_STATUS='unknown'; WEB_MSG="HTTP $WEB_HTTP" ;;
  esac
fi

# ---------- Claude Code OAuth ----------
OA_CONF=0; OA_STATUS='not_configured'; OA_HTTP='000'; OA_5H='-'; OA_7D='-'; OA_RESET5=''; OA_RESET7=''; OA_MSG=''
if [ -n "$OAUTH_TOKEN" ]; then
  OA_CONF=1
  OA_HTTP=$(curl -s -m 20 -x "$PROXY" -o "$TMP.oauth" -w '%{http_code}' \
    -H "Authorization: Bearer $OAUTH_TOKEN" -H 'anthropic-beta: oauth-2025-04-20' \
    -H 'Content-Type: application/json' -A 'claude-code/2.1.5' \
    'https://api.anthropic.com/api/oauth/usage' 2>/dev/null)
  OA_HTTP=${OA_HTTP:-000}
  case "$OA_HTTP" in
    200)
      OA_STATUS='valid'
      OJ=$(tr -d ' \n\r\t' < "$TMP.oauth")
      FIVE=$(printf '%s' "$OJ" | grep -o '"five_hour":{[^}]*}' | head -1)
      SEVEN=$(printf '%s' "$OJ" | grep -o '"seven_day":{[^}]*}' | head -1)
      OA_5H=$(printf '%s' "$FIVE" | grep -o '"utilization":[0-9.]*' | head -1 | cut -d: -f2)
      OA_7D=$(printf '%s' "$SEVEN" | grep -o '"utilization":[0-9.]*' | head -1 | cut -d: -f2)
      OA_RESET5=$(printf '%s' "$FIVE" | grep -o '"resets_at":"[^"]*"' | head -1 | cut -d'"' -f4)
      OA_RESET7=$(printf '%s' "$SEVEN" | grep -o '"resets_at":"[^"]*"' | head -1 | cut -d'"' -f4)
      OA_5H=$(num_or_dash "$OA_5H"); OA_7D=$(num_or_dash "$OA_7D")
      ;;
    401) OA_STATUS='expired'; OA_MSG='OAuth token 无效或已过期' ;;
    403)
      if grep -qi 'organization has disabled\|not authorized\|restricted' "$TMP.oauth" 2>/dev/null; then
        OA_STATUS='restricted'; OA_MSG='组织禁止 Claude Code 订阅访问或账号受限'
      else
        OA_STATUS='forbidden'; OA_MSG='OAuth 凭据被拒绝'
      fi
      ;;
    429) OA_STATUS='rate_limited'; OA_MSG='请求受到速率限制' ;;
    000) OA_STATUS='network_error'; OA_MSG='无法连接 Anthropic API' ;;
    *) OA_STATUS='unknown'; OA_MSG="HTTP $OA_HTTP" ;;
  esac
fi

# ---------- 汇总评分 ----------
SCORE=-1; VERDICT='unknown'; ADVICE='无法判定，请稍后重试'
if [ -n "$GENERIC_IP" ] || [ -n "$CLAUDE_IP" ] || [ "$API_CONF$WEB_CONF$OA_CONF" != "000" ]; then
  SCORE=100
  [ "$HOSTING" = "1" ] && SCORE=$((SCORE - 30))
  [ "$PROXYFLAG" = "1" ] && SCORE=$((SCORE - 15))
  [ "$CHALLENGE" = "1" ] && SCORE=$((SCORE - 30))
  [ "$IP_MATCH" = "0" ] && [ -n "$GENERIC_IP" ] && [ -n "$CLAUDE_IP" ] && SCORE=$((SCORE - 10))
  [ "$SERVICE_STATUS" != "none" ] && [ "$SERVICE_STATUS" != "unknown" ] && SCORE=$((SCORE - 5))
  [ "$SCORE" -lt 0 ] && SCORE=0
  if [ "$SCORE" -ge 75 ]; then
    VERDICT='low'; ADVICE='出口与服务状态较正常，账号状态需结合下方认证检测判断'
  elif [ "$SCORE" -ge 45 ]; then
    VERDICT='medium'; ADVICE='存在机房/代理/IP 不一致或挑战页信号，建议保持稳定出口并复查'
  else
    VERDICT='high'; ADVICE='出口环境风险较高，建议更换稳定住宅 IP；这不代表账号一定被封'
  fi
fi

# 账号状态优先级高于 IP 评分；只读检测无法覆盖所有封禁原因。
ACCOUNT_STATE='unknown'
if [ "$WEB_STATUS" = 'restricted' ] || [ "$OA_STATUS" = 'restricted' ]; then
  ACCOUNT_STATE='restricted'; VERDICT='restricted'; SCORE=0; ADVICE='检测到账号/组织限制信号，请以 Claude 官方页面与通知为准'
elif [ "$WEB_STATUS" = 'invalid' ] || [ "$API_STATUS" = 'invalid' ] || [ "$OA_STATUS" = 'expired' ]; then
  ACCOUNT_STATE='auth_issue'; VERDICT='auth_issue'; [ "$SCORE" -gt 30 ] && SCORE=30; ADVICE='凭据无效或过期，请重新登录/更新凭据；这不是封号结论'
elif [ "$WEB_STATUS" = 'valid' ] || [ "$API_STATUS" = 'valid' ] || [ "$OA_STATUS" = 'valid' ]; then
  ACCOUNT_STATE='healthy'
elif [ "$WEB_STATUS" = 'cf_challenge' ] || [ "$API_STATUS" = 'forbidden' ] || [ "$OA_STATUS" = 'forbidden' ]; then
  ACCOUNT_STATE='blocked_or_forbidden'
fi

TS=$(date +%s)
OUT="$DIR/claude_check.json"
printf '{"ok":true,"checked":1,"mode":"full","score":%s,"verdict":"%s","account_state":"%s","advice":"%s","ts":%s,' \
  "$SCORE" "$VERDICT" "$ACCOUNT_STATE" "$(json_esc "$ADVICE")" "$TS" > "$OUT"
printf '"network":{"generic_ip":"%s","claude_ip":"%s","ip_match":%s,"country":"%s","country_code":"%s","isp":"%s","org":"%s","asn":"%s","hosting":%s,"proxy":%s,"mobile":%s,"trace_http":"%s","claude_http":"%s","claude_challenge":%s,"colo":"%s","service_status":"%s","service_desc":"%s"},' \
  "$(json_esc "$GENERIC_IP")" "$(json_esc "$CLAUDE_IP")" "$IP_MATCH" "$(json_esc "$COUNTRY")" "$(json_esc "$CC")" \
  "$(json_esc "$ISP")" "$(json_esc "$ORG")" "$(json_esc "$ASN")" "$HOSTING" "$PROXYFLAG" "$MOBILE" \
  "$TRACE_CODE" "$CLAUDE_HTTP" "$CHALLENGE" "$(json_esc "$CLAUDE_COLO")" "$(json_esc "$SERVICE_STATUS")" "$(json_esc "$SERVICE_DESC")" >> "$OUT"
printf '"accounts":{"api":{"configured":%s,"status":"%s","http":"%s","models":%s,"fingerprint":"%s","msg":"%s"},' \
  "$API_CONF" "$API_STATUS" "$API_HTTP" "$API_MODELS" "$(json_esc "$(fp "$API_KEY")")" "$(json_esc "$API_MSG")" >> "$OUT"
printf '"web":{"configured":%s,"status":"%s","http":"%s","org_count":%s,"org_id":"%s","org_name":"%s","usage_5h":"%s","usage_7d":"%s","reset_5h":"%s","reset_7d":"%s","fingerprint":"%s","msg":"%s"},' \
  "$WEB_CONF" "$WEB_STATUS" "$WEB_HTTP" "$WEB_ORGS" "$(json_esc "$WEB_ORG")" "$(json_esc "$WEB_NAME")" \
  "$WEB_5H" "$WEB_7D" "$(json_esc "$WEB_RESET5")" "$(json_esc "$WEB_RESET7")" "$(json_esc "$(fp "$SESSION_KEY")")" "$(json_esc "$WEB_MSG")" >> "$OUT"
printf '"oauth":{"configured":%s,"status":"%s","http":"%s","usage_5h":"%s","usage_7d":"%s","reset_5h":"%s","reset_7d":"%s","fingerprint":"%s","msg":"%s"}},' \
  "$OA_CONF" "$OA_STATUS" "$OA_HTTP" "$OA_5H" "$OA_7D" "$(json_esc "$OA_RESET5")" "$(json_esc "$OA_RESET7")" \
  "$(json_esc "$(fp "$OAUTH_TOKEN")")" "$(json_esc "$OA_MSG")" >> "$OUT"
printf '"sources":["ip-api.com","ipwho.is","claude.ai/cdn-cgi/trace","status.claude.com","api.anthropic.com","claude.ai/api/organizations","Claude Usage Tracker"]}\n' >> "$OUT"

printf '{"ts":%s,"ip":"%s","claude_ip":"%s","country":"%s","score":%s,"verdict":"%s","account_state":"%s","api":"%s","web":"%s","oauth":"%s","challenge":%s}\n' \
  "$TS" "$(json_esc "$GENERIC_IP")" "$(json_esc "$CLAUDE_IP")" "$(json_esc "$CC")" "$SCORE" "$VERDICT" "$ACCOUNT_STATE" \
  "$API_STATUS" "$WEB_STATUS" "$OA_STATUS" "$CHALLENGE" >> "$HIST"
tail -n 50 "$HIST" > "$HIST.tmp" 2>/dev/null && mv "$HIST.tmp" "$HIST"

log "完整检测: IP=$GENERIC_IP ClaudeIP=$CLAUDE_IP match=$IP_MATCH hosting=$HOSTING proxy=$PROXYFLAG challenge=$CHALLENGE score=$SCORE verdict=$VERDICT api=$API_STATUS web=$WEB_STATUS oauth=$OA_STATUS"
cat "$OUT"
