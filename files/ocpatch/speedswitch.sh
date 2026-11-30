#!/bin/sh
# OpenClash 自动测速切换 v3.5 — 组延迟快筛 + Top N 复测 + 防抖动切换 + Claude 完整检测 + WebUI
#
# v3.2 新增: 故障切换备用节点
#   - 每 backup_interval 分钟主动探测一批候选节点, 把最快的若干个写入 $DATA/backup.json
#   - failover_check 故障时优先逐个验证这张短名单, 命中即切, 省掉当场串行探测 Top5 的十几秒
#   - 所有状态一律放 $DATA (overlay, 跨每天 02:00 自动重启保留);
#     /tmp 是 tmpfs, 重启即清空, 只放临时中间文件
#
# v3.3 修复 (全部是「功能静默失效」类缺陷):
#   1. [P0] $DATA/running 残留会让备用预选与故障转移双双永久停摆, 且不写任何日志。
#      改为写入时间戳 + 超时自愈, trap 同步清理。
#   2. [P0] 节点属性错位: name/type 各 62 条而 alive 有 245 条(每个节点的 history 数组里
#      也有 alive), 按行号配对整体错位约 26%, 健康的当前节点被记成 a:false 而永久进不了
#      备用池。改为按花括号深度解析 JSON。
#   3. [P0] 决赛(gemini)延迟抖动达 2.3 倍却用它排名 -> 50% 的切换是劣化。
#      改为: 排名一律用初赛(gstatic, 稳定), 决赛只当可用性闸门且失败重试一次。
#   4. [P1] 备用候选池 head -N 取的是订阅书写顺序而非最快 -> 改成按上次延迟升序取。
#   5. [P1] testnode 的 printf 多传一个参数, POSIX printf 复用格式串吐出多余对象,
#      只要有一个站点超时, 整次返回非法 JSON。
#   6. [P1] 历史记录取的是最旧 10 条(head -10) -> 改 tail -10。
# 端口与密钥从 OpenClash 配置动态读取（重置/改密后不会静默失效），原值兜底
_OC_PORT=$(uci -q get openclash.config.cn_port 2>/dev/null)
[ -z "$_OC_PORT" ] && _OC_PORT=9090
_OC_SECRET=$(uci -q get openclash.config.dashboard_password 2>/dev/null)
# 兼容 nradio-genshin（原神启动，OpenClash 修改版）
[ -z "$_OC_SECRET" ] && _OC_SECRET=$(uci -q get nradio-genshin.config.panel_secret 2>/dev/null)
# provider 模式（nradio-genshin / 原神启动）：真实节点不在 /proxies，
# 单节点 delay 接口会返回 404，必须改走 /group/<组>/delay 一次拿全组延迟。
PROVIDER_MODE=0
[ -n "$(uci -q get nradio-genshin.config.panel_secret 2>/dev/null)" ] && PROVIDER_MODE=1
# 未设置 dashboard_password 时按无密钥访问；切勿把真实密钥写死进仓库
# 验收/测试隔离覆盖点（默认全部关闭，不影响线上行为）：
#   KP_API_OVERRIDE  把 OpenClash API 指向本地 stub，用于端到端自动切换测试
#   KP_DATA_OVERRIDE 把状态文件隔离到临时目录，避免污染真实 backup.json
#   KP_TEST_CONFIG   key=value 文件覆盖 get() 读取的 UCI 配置
#   KP_LOG_OVERRIDE  测试日志单独落盘
#   KP_DIR_OVERRIDE  中间文件隔离到临时目录，避免污染真实 /tmp/ocspeed
#   KP_DRY_RUN       非空时只记录「将切换」而不发 PUT
API=${KP_API_OVERRIDE:-http://127.0.0.1:$_OC_PORT}
SECRET=$_OC_SECRET
DIR=${KP_DIR_OVERRIDE:-/tmp/ocspeed}
DATA=${KP_DATA_OVERRIDE:-/etc/openclash-helper}
LOG=${KP_LOG_OVERRIDE:-/var/log/ocspeed.log}
# running 标记的最大存活秒数。一轮全量测速实测约 2 分钟, 给 15 分钟做兜底。
RUNNING_MAX=900

mkdir -p $DIR $DATA

# ---- 本地屏蔽名单 ----
# 页面写入 /etc/openclash-helper/node_marks.json。全量测速的候选池已经过滤过，
# 但备用预选、故障转移和 Gemini 切换还会从 nodes.json / backup.json 重新取节点，
# 如果不在这些入口再过滤一次，被屏蔽的节点会从备用名单里「复活」。
load_blocked() {
  : > $DIR/blocked.txt
  [ -f "$DATA/node_marks.json" ] || return 0
  MARK_FILE="$DATA/node_marks.json" lua -e '
    local ok,j=pcall(require,"luci.jsonc")
    if not ok then return end
    local f=io.open(os.getenv("MARK_FILE") or ""); if not f then return end
    local ok2,d=pcall(j.parse, f:read("*a") or ""); f:close()
    if ok2 and type(d)=="table" and type(d.block)=="table" then
      for _,n in ipairs(d.block) do print(tostring(n)) end
    end
  ' >> $DIR/blocked.txt 2>/dev/null
}
# 纯名字列表（每行一个节点名）
filter_blocked_names() {
  load_blocked
  if [ -s $DIR/blocked.txt ]; then grep -vFxf $DIR/blocked.txt; else cat; fi
}
# 「延迟<TAB>节点名」或「节点名<TAB>延迟」：按字段过滤，避免整行匹配失败
filter_blocked_field() { # $1 = 节点名所在字段号
  load_blocked
  if [ -s $DIR/blocked.txt ]; then
    awk -F "$(printf '\t')" -v f="${1:-2}" 'NR==FNR{b[$0]=1;next} !b[$f]' $DIR/blocked.txt -
  else
    cat
  fi
}

log() { echo "$(date '+%F %T') [$1] $2" >> $LOG; }

# JSON 字符串转义。
# 节点名 / 策略组名 / 站点 URL 都是外部数据，直接拼进 JSON 正文时，一个 " 或 \
# 就能让整个文件解析失败 —— 页面退化成「暂无数据」，切换到 mihomo 的请求也会
# 被当成非法 JSON 拒绝。URL 场景早就有 urlenc()，JSON 正文却一直没有对应处理。
# 实测本机场的节点名是 "L1|新加坡05|中转|流媒体|4x" 这种不含引号的格式，所以
# 至今没爆过；换一个用引号/反斜杠命名的机场就会立刻出问题。
#   · \ 与 " 必须转义（改成 \\ 和 \"），否则 JSON 结构被破坏
#   · TAB / 换行 / 回车直接删除：它们是 JSON 字符串里不允许的裸控制字符。
#     代价是名字会被改动 —— 但本套件全流程用 TAB 作字段分隔符，含 TAB 的名字
#     在上游 collect_all_nodes 解析 TSV 时就已经表达不了了，这一层不必再兜。
json_esc() { printf '%s' "$1" | tr -d '\n\r\t' | sed 's/\\/\\\\/g; s/"/\\"/g'; }

# ---- $DATA/running 生命周期 ----
# 背景: running 放在 overlay 上, 被 kill / 掉电后不会消失, 而互斥用的 $DIR/lock 在
# tmpfs 上、重启即清。二者不一致 -> 一次异常退出就会让 backup_select 和 failover_check
# 永远 return 0(静默停摆)。写入时间戳 + 超时自愈即可根治。
run_mark_set()   { date +%s > $DATA/running; }
run_mark_clear() { rm -f $DATA/running 2>/dev/null; }
# 返回 0 = 忙(有实例在跑), 1 = 空闲
run_busy() {
  [ -f $DATA/running ] || return 1
  local ts=$(cat $DATA/running 2>/dev/null)
  case "$ts" in
    ''|*[!0-9]*) run_mark_clear; return 1 ;;
  esac
  local now=$(date +%s)
  if [ $((now - ts)) -gt ${RUNNING_MAX:-900} ]; then
    log lock "清除残留 running 标记 (已存在 $((now - ts))s > ${RUNNING_MAX:-900}s)"
    run_mark_clear
    return 1
  fi
  return 0
}
get() {
  local k="$1" v=""
  if [ -n "$KP_TEST_CONFIG" ] && [ -f "$KP_TEST_CONFIG" ]; then
    v=$(grep "^$k=" "$KP_TEST_CONFIG" 2>/dev/null | head -1 | cut -d= -f2-)
    [ -n "$v" ] && { printf '%s' "$v"; return 0; }
  fi
  uci -q get ocspeed.main.$k 2>/dev/null
}
api_get() { curl -s -m 10 -H "Authorization: Bearer $SECRET" "$API$1" 2>/dev/null; }
urlenc() {
  printf '%s' "$1" | hexdump -v -e '1/1 "%02X"' | awk '{
    out = ""
    for (i = 1; i <= length($0); i += 2) {
      h = substr($0, i, 2)
      v = (index("0123456789ABCDEF", substr(h, 1, 1)) - 1) * 16 + index("0123456789ABCDEF", substr(h, 2, 1)) - 1
      if ((v >= 65 && v <= 90) || (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || v == 45 || v == 46 || v == 95 || v == 126)
        out = out sprintf("%c", v)
      else
        out = out "%" h
    }
    printf "%s", out
  }'
}
set_progress() { # phase msg pct
  printf '{"phase":"%s","msg":"%s","pct":%s}' "$1" "$2" "$3" > $DIR/progress.json 2>/dev/null
}

# provider 模式下的「单节点延迟」：组测速一次覆盖全组，按 URL 缓存 90 秒，
# 避免备用预选/故障转移/Gemini 每个节点都触发一次全组测试。
provider_group_delay() { # name url timeout -> ms or empty
  local n="$1" u="$2" t="$3" g enc ck cache stamp now last
  g=$(get group); [ -z "$g" ] && return 0
  enc=$(urlenc "$g")
  # 不依赖 cksum/md5sum（部分老固件没装）：直接把 URL 规整成文件名
  ck=$(printf '%s' "$u" | tr -c 'A-Za-z0-9' '_' | cut -c1-80)
  [ -z "$ck" ] && ck=default
  cache="$DIR/pdelay_$ck.json"; stamp="$DIR/pdelay_$ck.ts"
  now=$(date +%s); last=$(cat "$stamp" 2>/dev/null || echo 0)
  if [ ! -s "$cache" ] || [ $((now - last)) -ge 90 ]; then
    curl -s -m $((t/1000+5)) -H "Authorization: Bearer $SECRET"       "$API/group/$enc/delay?timeout=$t&url=$(urlenc "$u")" > "$cache" 2>/dev/null
    date +%s > "$stamp"
  fi
  [ -s "$cache" ] || return 0
  # 注意: lua -e 后面的参数会被当成脚本文件名，不能用来传节点名；
  # 用环境变量传参（os.getenv），否则节点名会被当作文件打开导致永远取不到值。
  NODE_NAME="$n" lua -e 'local ok,j=pcall(require,"luci.jsonc"); if not ok then os.exit(0) end
    local d=j.parse(io.read("*a") or ""); if type(d)~="table" then os.exit(0) end
    local v=d[os.getenv("NODE_NAME")]; if type(v)=="number" then print(v) end' < "$cache" 2>/dev/null
}

# 通用组延迟快照：一次请求拿到全组对某个 URL 的可用节点延迟。
# 正常模式与 provider 模式都可用；缓存 90 秒，避免备用预选/故障转移重复打全组。
# 返回 0=拿到有效 JSON（可能为空，表示全组都不可达），1=接口失败，应回退逐节点。
group_delay_snapshot() { # url timeout -> delay<TAB>name
  local u="$1" t="$2" g enc ck cache stamp now last code
  g=$(get group); [ -z "$g" ] && g='宝贝云'
  enc=$(urlenc "$g")
  ck=$(printf '%s|%s' "$g" "$u" | tr -c 'A-Za-z0-9' '_' | cut -c1-90)
  [ -z "$ck" ] && ck=default
  cache="$DIR/gdelay_$ck.json"; stamp="$DIR/gdelay_$ck.ts"
  now=$(date +%s); last=$(cat "$stamp" 2>/dev/null || echo 0)
  if [ ! -s "$cache" ] || [ $((now - last)) -ge 90 ]; then
    code=$(curl -s -m $((t/1000+5)) -o "$cache.tmp" -w '%{http_code}' \
      -H "Authorization: Bearer $SECRET" \
      "$API/group/$enc/delay?timeout=$t&url=$(urlenc "$u")" 2>/dev/null)
    # OpenClash 用 504 + all proxies timeout 表示「全组都不可达」，
    # 这是有效空结果，不该再逐节点重跑一遍。
    if [ "$code" = "504" ] && grep -qi 'all proxies timeout' "$cache.tmp" 2>/dev/null; then
      printf '{}' > "$cache.tmp"
      code=200
    fi
    if [ "$code" != "200" ] || [ ! -s "$cache.tmp" ]; then
      rm -f "$cache.tmp" 2>/dev/null
      return 1
    fi
    mv "$cache.tmp" "$cache"
    date +%s > "$stamp"
  fi
  [ -s "$cache" ] || return 1
  NODE_LIST="$DIR/allnodes.list" lua -e 'local ok,j=pcall(require,"luci.jsonc"); if not ok then os.exit(1) end
    local d=j.parse(io.read("*a") or ""); if type(d)~="table" then os.exit(1) end
    local names={}; local f=io.open(os.getenv("NODE_LIST") or ""); if f then for n in f:lines() do names[n]=true end; f:close() end
    for k,v in pairs(d) do if names[k] and type(v)=="number" then print(v.."\t"..k) end end' \
    < "$cache" 2>/dev/null | sort -n
}

# 初赛组测速多探测点：主 URL 无结果时最多再试两个备用站点。
# 返回 0=拿到有效组响应（可能为空），1=组接口本身不可用。
group_delay_initial() { # timeout outfile
  local t="$1" out="$2" primary alt tried=0
  primary=$(get test_url); [ -z "$primary" ] && primary='https://www.gstatic.com/generate_204'
  : > "$out"
  if group_delay_snapshot "$primary" "$t" > "$out"; then
    tried=1
    if [ -s "$out" ]; then return 0; fi
  fi
  local n=0
  for alt in $(get testsites | tr '|' ' '); do
    [ -z "$alt" ] && continue
    [ "$alt" = "$primary" ] && continue
    [ "$n" -ge 2 ] && break
    n=$((n+1))
    if group_delay_snapshot "$alt" "$t" > "$out"; then
      tried=1
      if [ -s "$out" ]; then
        log run "初赛探测点回退: $primary -> $alt ($(wc -l < "$out") 个可用节点)"
        return 0
      fi
    fi
  done
  [ "$tried" = "1" ] && return 0
  return 1
}

node_delay() { # name url timeout -> ms or empty
  local n="$1" u="$2" t="$3" r d
  r=$(curl -s -m $((t/1000+3)) -H "Authorization: Bearer $SECRET" "$API/proxies/$(urlenc "$n")/delay?url=$(urlenc "$u")&timeout=$t" 2>/dev/null)
  d=$(echo "$r" | grep -o '"delay":[0-9]*' | head -1 | cut -d: -f2)
  # provider 模式兜底: /proxies 里没有该节点(返回 Resource not found)
  if [ -z "$d" ] && [ "$PROVIDER_MODE" = "1" ]; then
    d=$(provider_group_delay "$n" "$u" "$t")
  fi
  [ -n "$d" ] && echo "$d"
}

# 多探测点回退: 主 test_url 拿不到延迟时, 依次换 testsites 里的备用站点重试。
# 原逻辑只用单一探测点(gstatic generate_204), 该 URL 一旦被干扰或短暂不可达,
# 全部节点都会返回空 -> 被统一判定成「所有节点都挂了」, 而实际上是探测点本身的问题。
# max_alt 限制回退次数, 避免把 11 个站点全试一遍拖垮每分钟一次的 failover。
probe_delay_multi() { # name timeout [max_alt]
  local n="$1" t="$2" maxalt="${3:-3}" d alt i=0
  local tu=$(get test_url); [ -z "$tu" ] && tu='https://www.gstatic.com/generate_204'
  d=$(node_delay "$n" "$tu" "$t")
  if [ -n "$d" ]; then echo "$d"; return 0; fi
  for alt in $(get testsites | tr '|' ' '); do
    [ -z "$alt" ] && continue
    [ "$alt" = "$tu" ] && continue
    [ "$i" -ge "$maxalt" ] && break
    i=$((i+1))
    d=$(node_delay "$n" "$alt" "$t")
    if [ -n "$d" ]; then
      log failover "探测点回退: $n 改经 $alt 得到 ${d}ms (主探测点 $tu 无响应)"
      echo "$d"
      return 0
    fi
  done
  return 1
}

# 按花括号深度解析 /proxies: 只在 depth==3(某个 proxy 对象内部) 取 name/type/alive。
# 不能用「三次 grep -o 再按行号配对」——每个节点的 history 数组里也有 alive 字段,
# 实测 name/type 各 62 条而 alive 有 245 条, 按下标配对会整体错位约 26%。
# 决定性对照: 台湾01 的 alive 原文是 false, 旧方法把它记成 true;
# 而当前节点(139ms, 全场最快)真实 alive=true 却被记成 false, 于是永远当不了备用节点。
json_nodes_tsv() {
  # v3.5: 用 LuCI 自带 JSON 解析器一次遍历，替代逐字符 AWK。
  # 旧实现为避免 history[].alive 错位而逐字符扫描，66KB JSON 在路由器上要几十秒。
  local mode="${2:-3}"
  JSON_MODE="$mode" lua -e '
    local ok,j=pcall(require,"luci.jsonc"); if not ok then os.exit(1) end
    local d=j.parse(io.read("*a") or ""); if type(d)~="table" then os.exit(1) end
    local function emit(p)
      if type(p)=="table" and type(p.name)=="string" then
        print(p.name.."\t"..(p.alive==true and "true" or "false").."\t"..tostring(p.type or ""))
      end
    end
    if os.getenv("JSON_MODE")=="4" then
      local providers=d.providers or d
      for _,provider in pairs(providers) do
        if type(provider)=="table" and type(provider.proxies)=="table" then
          for _,p in ipairs(provider.proxies) do emit(p) end
        end
      end
    else
      local proxies=d.proxies or d
      for _,p in pairs(proxies) do emit(p) end
    end
  ' < "$1" 2>/dev/null
}

collect_all_nodes() {
  api_get /proxies > $DIR/proxies.json
  json_nodes_tsv $DIR/proxies.json > $DIR/nt.tsv
  # provider 模式（如 nradio-genshin / 原神启动）：真实节点只出现在
  # /providers/proxies，/proxies 里只有策略组与内置出站。此时补抓并合并。
  real=$(awk -F'	' 'tolower($3) ~ /^(vless|vmess|trojan|hysteria|hysteria2|tuic|wireguard|snell|shadowsocks|ss|ssr|socks5|http|mieru|ssh|anytls|shadowtls)$/ {c++} END{print c+0}' $DIR/nt.tsv 2>/dev/null)
  if [ "$real" -eq 0 ]; then
    api_get /providers/proxies > $DIR/providers.json
    json_nodes_tsv $DIR/providers.json 4 >> $DIR/nt.tsv
    log collect "provider 模式: 从 /providers/proxies 合并节点"
  fi
  # 兜底: 万一深度解析零输出(上游结构变了), 退回旧的 grep 配对,
  # 宁可拿到错位的数据, 也不能一个节点都收集不到导致整轮空跑。
  if [ ! -s $DIR/nt.tsv ]; then
    log collect "深度解析无输出, 退回 grep 配对(结果可能错位)"
    grep -o '"name":"[^"]*"' $DIR/proxies.json | sed 's/"name":"//;s/"$//' > $DIR/names.txt
    grep -o '"alive":[a-z]*' $DIR/proxies.json | sed 's/"alive"://' > $DIR/alive.txt
    grep -o '"type":"[^"]*"' $DIR/proxies.json | sed 's/"type":"//;s/"$//' > $DIR/types.txt
    awk 'FILENAME==ARGV[1]{n[FNR]=$0;next} FILENAME==ARGV[2]{a[FNR]=$0;next} {print n[FNR]"\t"a[FNR]"\t"$0}' $DIR/names.txt $DIR/alive.txt $DIR/types.txt > $DIR/nt.tsv
  fi
  # names.txt 后面还要用来判断策略组是否存在, 从解析结果里保持一致地生成
  cut -f1 $DIR/nt.tsv > $DIR/names.txt
  : > $DIR/allnodes.txt
  TAB=$(printf '\t')
  # 真实出站节点类型（小写，供上面循环归一后比对）
  NODE_TYPES="vless vmess trojan hysteria hysteria2 tuic wireguard snell shadowsocks ss ssr socks5 http mieru ssh anytls shadowtls"
  while IFS="$TAB" read -r name alive type; do
    # 只收「真实出站节点」类型，策略组（Selector/URLTest/Fallback/LoadBalance/
    # Relay/Direct/Reject…）必须排除，否则会拿组名去测延迟。
    # 这份名单要跟着 mihomo 走：漏掉新协议 = 该类节点一个都进不了候选池，
    # 表现为"机场明明有 60 个节点，测速只认 44 个"，且日志里毫无线索。
    # mihomo 的 type 是 Go 常量，大小写拼法不统一、还随版本变过（Tuic / ShadowTLS /
    # AnyTLS / Mieru / SSH…），而 ash 的 case 区分大小写 —— 写死一种拼法就整类漏光。
    # 所以统一转小写再比：只会多命中，不会少命中。
    # 已核对：策略组类型（Selector / URLTest / Fallback / LoadBalance / Relay / Direct /
    # Reject / Compatible / Pass / Dns）小写后与下面任何一项都不重合，不会误收组名。
    low=$(printf '%s' "$type" | tr 'A-Z' 'a-z') || low=""
    case " $NODE_TYPES " in
      *" $low "*) ;;
      *) continue ;;
    esac
    printf '%s\t%s\t%s\n' "$name" "$type" "$alive" >> $DIR/allnodes.txt
  done < $DIR/nt.tsv
  # 线路1/线路2 两个 provider 常有同名节点，按名字去重，避免页面出现重复行
  awk -F "$(printf '	')" '!seen[$1]++' $DIR/allnodes.txt > $DIR/allnodes.dedup 2>/dev/null && mv $DIR/allnodes.dedup $DIR/allnodes.txt
}

is_fake() {
  local name="$1" kw
  local exc=$(get exclude)
  for kw in $exc; do
    [ -z "$kw" ] && continue
    case "$name" in *"$kw"*) return 0 ;; esac
  done
  return 1
}

build_candidates() {
  : > $DIR/candidates.txt
  NODE_FILE="$DIR/allnodes.txt" MARK_FILE="$DATA/node_marks.json" EXCLUDE_WORDS="$(get exclude)" lua -e '
    local function lines(p) local f=io.open(p or ""); if not f then return {} end; local t={}; for l in f:lines() do t[#t+1]=l end; f:close(); return t end
    local blocked={}
    local ok,j=pcall(require,"luci.jsonc")
    if ok then
      local f=io.open(os.getenv("MARK_FILE") or ""); if f then
        local ok2,d=pcall(j.parse, f:read("*a") or ""); f:close()
        if ok2 and type(d)=="table" and type(d.block)=="table" then
          for _,n in ipairs(d.block) do blocked[tostring(n)]=true end
        end
      end
    end
    local words={}; for w in tostring(os.getenv("EXCLUDE_WORDS") or ""):gmatch("%S+") do words[#words+1]=w end
    for _,line in ipairs(lines(os.getenv("NODE_FILE"))) do
      local name=line:match("^([^\t]+)")
      if name and not blocked[name] then
        local fake=false
        for _,w in ipairs(words) do if name:find(w,1,true) then fake=true; break end end
        if not fake then io.write(name,"\n") end
      end
    end
  ' > $DIR/candidates.txt 2>/dev/null
  # 持久化一份到 overlay: /tmp 是 tmpfs, 每天 02:00 自动重启后候选池会被清空,
  # 故障转移的兜底路径原本会因为这个拿不到任何节点
  cp $DIR/candidates.txt $DATA/candidates.txt 2>/dev/null
}

speedtest() { # url timeout outfile [total]
  local u="$1" t="$2" out="$3" total="$4" i=0 d cnt parallel
  parallel=$(get parallel); [ -z "$parallel" ] && parallel=6
  case "$parallel" in ''|*[!0-9]*) parallel=6 ;; esac
  [ "$parallel" -lt 2 ] && parallel=2
  [ "$parallel" -gt 12 ] && parallel=12
  [ -z "$total" ] && total=0
  : > $out
  : > $DIR/par_$$.out
  while read -r name; do
    [ -z "$name" ] && continue
    ( d=$(node_delay "$name" "$u" "$t"); [ -n "$d" ] && printf '%s\t%s\n' "$d" "$name" >> $DIR/par_$$.out ) &
    i=$((i+1))
    if [ $i -ge "$parallel" ]; then
      wait; i=0
      if [ "$total" -gt 0 ] 2>/dev/null; then
        cnt=$(wc -l < $DIR/par_$$.out)
        set_progress "testing" "全量测速中 ($cnt/$total)" $((40 + cnt*35/total))
      fi
    fi
  done < $DIR/allnodes.list
  wait
  cat $DIR/par_$$.out >> $out 2>/dev/null
  rm -f $DIR/par_$$.out
  sort -n $out > $out.tmp 2>/dev/null && mv $out.tmp $out
}

# provider 模式（nradio-genshin / 原神启动）的组测速:
# 节点不在 /proxies, 单节点 delay 会 404; 但 /group/<组>/delay 能一次返回
# 全组成员(含 provider 节点)的延迟映射 {"节点名":毫秒}。
speedtest_group() { # group timeout outfile
  local g="$1" t="$2" out="$3"
  local tu=$(get test_url); [ -z "$tu" ] && tu='https://www.gstatic.com/generate_204'
  local enc=$(urlenc "$g")
  set_progress "testing" "组测速中 ($g)" 50
  api_get "/group/$enc/delay?timeout=$t&url=$(urlenc "$tu")" > $DIR/groupdelay.json
  : > "$out"
  if [ -s $DIR/groupdelay.json ] && command -v lua >/dev/null 2>&1; then
    lua -e 'local ok,j=pcall(require,"luci.jsonc"); if not ok then os.exit(1) end
      local d=j.parse(io.read("*a") or ""); if type(d)~="table" then os.exit(1) end
      for k,v in pairs(d) do if type(v)=="number" then print(v.."	"..k) end end'       < $DIR/groupdelay.json 2>/dev/null | sort -n > "$out"
  fi
  [ -s "$out" ] && log run "组测速完成: $(wc -l < "$out") 个节点有结果" || log run "组测速无结果 (group=$g)"
}

# 注意: trap 必须同时清 running —— 只清 lock 的话, lock 在 tmpfs 上重启即没,
# 而 running 在 overlay 上会一直留着, 下一次 backup_select / failover_check 就永远跳过。
lock_acquire() {
  mkdir $DIR/lock 2>/dev/null || { log lock "已有实例运行, 跳过"; exit 0; }
  trap 'rmdir $DIR/lock 2>/dev/null; rm -f $DATA/running 2>/dev/null' EXIT INT TERM
}

latency_quality() { # delay -> 0..100, 越高越好
  local d="$1"
  case "$d" in ''|*[!0-9]*) echo 0; return ;; esac
  if [ "$d" -le 150 ]; then echo 100
  elif [ "$d" -le 400 ]; then echo $((100 - (d - 150) * 30 / 250))
  elif [ "$d" -le 1000 ]; then echo $((70 - (d - 400) * 40 / 600))
  else echo $((30 - (d - 1000) * 30 / 2000)); fi
}

node_quality() { # delay gemini_delay name -> 0..100
  local d="$1" fd="$2" name="$3" q pass=0 total k
  q=$(latency_quality "$d")
  if [ -n "$fd" ]; then q=$((q + 5)); else q=$((q - 15)); fi
  total=$(wc -l < $DIR/sites.list 2>/dev/null || echo 0)
  k=0
  while [ "$k" -lt "$total" ]; do
    k=$((k+1))
    if awk -F '\t' -v n="$name" '$2==n{ok=1} END{exit !ok}' $DIR/site_$k.txt 2>/dev/null; then
      pass=$((pass+1))
    fi
  done
  [ "$total" -gt 0 ] && q=$((q + pass * 10 / total))
  [ "$q" -gt 100 ] && q=100
  [ "$q" -lt 0 ] && q=0
  echo "$q"
}

build_nodes_json() {
  # v3.5: 一次 Lua 批量生成，避免 70+ 个 awk 子进程拖慢低性能路由器。
  # 仍使用 tmp+mv，页面实时读取不会看到半截 JSON。
  local NJ=$DATA/nodes.json.tmp
  NODE_FILE="$DIR/allnodes.txt" RESULT_FILE="$DIR/allresults.txt" \
  EXCLUDE_WORDS="$(get exclude)" NOW_TS="$(date +%s)" lua -e '
    local function lines(path)
      local f=io.open(path or ""); if not f then return {} end
      local t={}; for line in f:lines() do t[#t+1]=line end; f:close(); return t
    end
    local function esc(s)
      return tostring(s or ""):gsub("\\","\\\\"):gsub("\"","\\\""):gsub("[\r\n\t]","")
    end
    local function quality(d)
      d=tonumber(d); if not d then return 0 end
      if d<=150 then return 100 elseif d<=400 then return math.floor(100-(d-150)*30/250)
      elseif d<=1000 then return math.floor(70-(d-400)*40/600)
      else return math.max(0,math.floor(30-(d-1000)*30/2000)) end
    end
    local delays={}
    for _,line in ipairs(lines(os.getenv("RESULT_FILE"))) do
      local d,n=line:match("^(%d+)\t(.*)$"); if d and n then delays[n]=d end
    end
    local words={}; for w in tostring(os.getenv("EXCLUDE_WORDS") or ""):gmatch("%S+") do words[#words+1]=w end
    local function fake(name)
      for _,w in ipairs(words) do if name:find(w,1,true) then return true end end
      return false
    end
    local nodes=lines(os.getenv("NODE_FILE"))
    io.write("{\"ts\":",os.getenv("NOW_TS") or os.time(),",\"total\":",#nodes,",\"nodes\":[")
    for i,line in ipairs(nodes) do
      local name,typ,alive=line:match("^(.-)\t(.-)\t(.*)$")
      if name then
        local d=delays[name]; local s=fake(name) and "fake" or (d and "ok" or "dead")
        local q=d and quality(d) or 0
        if i>1 then io.write(",") end
        io.write("{\"n\":\"",esc(name),"\",\"t\":\"",esc(typ),"\",\"a\":",alive=="true" and "true" or "false",
          ",\"d\":",d or "null",",\"q\":",q,",\"s\":\"",s,"\"}")
      end
    end
    io.write("]}")
  ' > "$NJ" 2>/dev/null
  mv "$NJ" "$DATA/nodes.json"
}

# 站点 → 「分类 + 显示名」。分类只影响展示（视频/流媒体/AI 分组带），不参与任何判定。
# 匹配的是域名子串，所以词要收窄：*max.com* 会把一堆无关域名吃进「流媒体」，
# *amazon* 同理（amazonaws 也是 amazon）。宁可落到「其他」，也别错归。
site_meta() { # url -> "分类<TAB>显示名"
  local d
  d=$(printf '%s' "$1" | sed 's|^https://||; s|^http://||; s|/.*||; s|^www\.||')
  local cat="其他" disp="$d"
  case "$d" in
    *youtube*|*youtu.be*)    cat="视频";   disp="YouTube" ;;
    *bilibili*)              cat="视频";   disp="Bilibili" ;;
    *iqiyi*)                 cat="视频";   disp="爱奇艺" ;;
    *youku*)                 cat="视频";   disp="优酷" ;;
    *v.qq.com*)              cat="视频";   disp="腾讯视频" ;;
    *netflix*)               cat="流媒体"; disp="Netflix" ;;
    *disney*)                cat="流媒体"; disp="Disney+" ;;
    *hbomax*)                cat="流媒体"; disp="HBO Max" ;;
    *primevideo*)            cat="流媒体"; disp="Prime Video" ;;
    *hulu*)                  cat="流媒体"; disp="Hulu" ;;
    *spotify*)               cat="流媒体"; disp="Spotify" ;;
    *gemini*|*bard*)         cat="AI";     disp="Gemini" ;;
    *openai*|*chatgpt*)      cat="AI";     disp="ChatGPT" ;;
    *claude*|*anthropic*)    cat="AI";     disp="Claude" ;;
    *copilot*)               cat="AI";     disp="Copilot" ;;
    *perplexity*)            cat="AI";     disp="Perplexity" ;;
    *grok*)                  cat="AI";     disp="Grok" ;;
  esac
  printf '%s\t%s\n' "$cat" "$disp"
}

# 文件 → JSON 字符串数组。站点名可能带引号/反斜杠（用户手填的 URL），先剔掉再入 JSON，
# 否则一个带 " 的 URL 就能让整个 sites.json 解析失败、页面退化成「暂无数据」。
json_strarray() { # file
  local first=1 l
  printf '['
  while IFS= read -r l; do
    [ -z "$l" ] && continue
    l=$(printf '%s' "$l" | tr -d '"\\')
    [ -z "$l" ] && continue
    [ $first -eq 0 ] && printf ','
    first=0
    printf '"%s"' "$l"
  done < "$1"
  printf ']'
}

build_sites_json() {
  local sites=$(get sites)
  [ -z "$sites" ] && sites='https://www.youtube.com|https://www.netflix.com|https://www.disneyplus.com|https://gemini.google.com|https://chatgpt.com|https://claude.ai'
  printf '%s' "$sites" | tr '|' '\n' | grep . > $DIR/sites.list
  local site_nodes=$(get site_nodes); [ -z "$site_nodes" ] && site_nodes=3
  head -n "$site_nodes" $DIR/stage1.txt | cut -f2 > $DIR/top5nodes.txt

  # 域名→分类的映射只在这里维护一份，写进 sites.json 让页面直接照着渲染。
  # 两侧各存一份必然漂移（改了一边忘了另一边，分组带就和实际站点对不上）。
  : > $DIR/site_cats.txt
  : > $DIR/site_disp.txt
  while IFS= read -r s; do
    [ -z "$s" ] && continue
    site_meta "$s" | cut -f1 >> $DIR/site_cats.txt
    site_meta "$s" | cut -f2 >> $DIR/site_disp.txt
  done < $DIR/sites.list

  local idx=0 active=0
  while read -r s; do
    [ -z "$s" ] && continue
    idx=$((idx+1))
    (
      : > $DIR/site_$idx.txt
      if group_delay_snapshot "$s" 5000 > $DIR/site_$idx.txt; then
        :
      else
        # 分类站点只补测第一名，避免组接口异常时把 Top N 全部串行跑一遍。
        head -1 $DIR/top5nodes.txt > $DIR/site_fallback_nodes.txt
        while read -r name; do
          [ -z "$name" ] && continue
          d=$(node_delay "$name" "$s" 5000)
          [ -n "$d" ] && printf '%s\t%s\n' "$d" "$name" >> $DIR/site_$idx.txt
        done < $DIR/site_fallback_nodes.txt
      fi
    ) &
    active=$((active+1))
    if [ "$active" -ge 3 ]; then wait; active=0; fi
  done < $DIR/sites.list
  wait

  local grp=$(get group); [ -z "$grp" ] && grp='宝贝云'
  local d
  # 先写临时文件再 mv: 页面直接读这个文件, 中途崩溃留下的半截 JSON
  # 会让分类表整块退化成「暂无数据」, 而 mv 是原子的。
  {
    printf '{"ts":%s,"group":"%s","cats":' "$(date +%s)" "$(json_esc "$grp")"
    json_strarray $DIR/site_cats.txt
    printf ',"sites":'
    json_strarray $DIR/site_disp.txt
    printf ',"urls":'
    json_strarray $DIR/sites.list
    printf ',"data":['
    local j=0
    while read -r name; do
      [ -z "$name" ] && continue
      [ $j -gt 0 ] && printf ','
      printf '{"n":"%s","d":[' "$(json_esc "$name")"
      local k=0
      while read -r s; do
        k=$((k+1))
        [ $k -gt 1 ] && printf ','
        d=$(awk -F '\t' -v n="$name" '$2==n{print $1; exit}' $DIR/site_$k.txt 2>/dev/null)
        if [ -n "$d" ]; then printf '%s' "$d"; else printf 'null'; fi
      done < $DIR/sites.list
      printf ']}'
      j=$((j+1))
    done < $DIR/top5nodes.txt
    printf ']}'
  } > $DATA/sites.json.tmp
  mv $DATA/sites.json.tmp $DATA/sites.json
}

speedtest_full() {
  local do_switch_allowed="$1"
  lock_acquire
  run_mark_set
  run_start=$(date +%s)
  t_initial=$run_start; t_gemini=$run_start; t_sites=$run_start
  set_progress "start" "开始测速" 3
  v=$(api_get /version)
  if ! echo "$v" | grep -q version; then
    run_mark_clear
    log run "OpenClash API 不可达, 中止"
    exit 1
  fi

  group=$(get group);       [ -z "$group" ] && group='宝贝云'
  test_url=$(get test_url); [ -z "$test_url" ] && test_url='https://www.gstatic.com/generate_204'
  gemini_url=$(get gemini_url); [ -z "$gemini_url" ] && gemini_url='https://gemini.google.com'
  timeout=$(get timeout);   [ -z "$timeout" ] && timeout=4000
  threshold=$(get threshold); [ -z "$threshold" ] && threshold=50
  finalists=$(get finalists); [ -z "$finalists" ] && finalists=6
  site_nodes=$(get site_nodes); [ -z "$site_nodes" ] && site_nodes=3
  min_gain_pct=$(get min_gain_pct); [ -z "$min_gain_pct" ] && min_gain_pct=10
  hysteresis=$(get hysteresis); [ -z "$hysteresis" ] && hysteresis=2
  switch_cooldown=$(get switch_cooldown); [ -z "$switch_cooldown" ] && switch_cooldown=300
  # 粘性切换：最短保持时间 + 更高提升门槛，减少出口 IP 变化频率。
  sticky_enable=$(get sticky_enable); [ -z "$sticky_enable" ] && sticky_enable=1
  sticky_min_interval=$(get sticky_min_interval); [ -z "$sticky_min_interval" ] && sticky_min_interval=1800
  sticky_gain_pct=$(get sticky_gain_pct); [ -z "$sticky_gain_pct" ] && sticky_gain_pct=20
  case "$sticky_min_interval" in ''|*[!0-9]*) sticky_min_interval=1800 ;; esac
  case "$sticky_gain_pct" in ''|*[!0-9]*) sticky_gain_pct=20 ;; esac
  need_gain_pct=$min_gain_pct
  need_cooldown=$switch_cooldown
  if [ "$sticky_enable" = "1" ]; then
    [ "$sticky_gain_pct" -gt "$need_gain_pct" ] && need_gain_pct=$sticky_gain_pct
    [ "$sticky_min_interval" -gt "$need_cooldown" ] && need_cooldown=$sticky_min_interval
  fi

  collect_all_nodes
  t_collect=$(date +%s)
  set_progress "collect" "节点收集完成" 15
  grep -qx "$group" $DIR/names.txt || { run_mark_clear; log run "策略组 $group 不存在, 中止"; exit 1; }
  n_all=$(wc -l < $DIR/allnodes.txt)
  build_candidates
  n_cand=$(wc -l < $DIR/candidates.txt)
  log run "全量测速: $n_all 节点 (真节点 $n_cand, 目标组=$group)"

  cut -f1 $DIR/allnodes.txt > $DIR/allnodes.list
  now=$(api_get "/proxies/$(urlenc "$group")" | grep -o '"now":"[^"]*"' | head -1 | cut -d'"' -f4)
  set_progress "testing" "组延迟初筛 ($n_all 节点)" 40
  : > $DIR/allresults.txt
  group_ok=0
  group_delay_initial "$timeout" $DIR/allresults.txt && group_ok=1
  if [ "$group_ok" = "1" ] && [ -s $DIR/allresults.txt ]; then
    log run "组延迟初筛完成: $(wc -l < $DIR/allresults.txt) 个可用节点 (免逐节点等待)"
  else
    # 组接口偶尔返回 504/空结果，但当前节点实际可用。先用当前节点验证，
    # 避免把 API 假阴性误判成「全组死亡」。
    fallback_url="$test_url"; need_fallback=0
    if [ "$group_ok" = "0" ]; then
      need_fallback=1
    elif [ -n "$now" ]; then
      if node_delay "$now" "$test_url" "$timeout" >/dev/null; then
        need_fallback=1
      else
        altn=0
        for alt in $(get testsites | tr '|' ' '); do
          [ -z "$alt" ] && continue; [ "$alt" = "$test_url" ] && continue
          [ "$altn" -ge 2 ] && break; altn=$((altn+1))
          if node_delay "$now" "$alt" "$timeout" >/dev/null; then fallback_url="$alt"; need_fallback=1; break; fi
        done
      fi
    fi
    if [ "$need_fallback" = "1" ]; then
      log run "组延迟空结果/不可用但当前节点可达, 回退逐节点并行初筛 (url=$fallback_url)"
      speedtest "$fallback_url" "$timeout" $DIR/allresults.txt $n_all
    else
      log run "组延迟初筛完成: 0 个可用节点 (当前节点也不可达)"
    fi
  fi
  t_group=$(date +%s)
  build_nodes_json
  t_initial=$(date +%s)
  if [ ! -s $DIR/allresults.txt ]; then
    printf '{"ts":%s,"duration":%s,"group":"%s","now":"%s","switched":0,"candidates":%s,"top":[]}' \
      "$(date +%s)" "$(( $(date +%s) - run_start ))" "$(json_esc "$group")" "$(json_esc "$now")" "$n_cand" > $DATA/status.json.tmp
    mv $DATA/status.json.tmp $DATA/status.json
    log run "全部节点初筛无结果 (组延迟有效空结果或逐节点回退失败)"
    set_progress "done" "初筛完成：无可用节点" 100
    date +%s > $DATA/last_run 2>/dev/null
    run_mark_clear
    return 0
  fi
  set_progress "nodes" "节点状态已生成" 60

  : > $DIR/stage1.txt
  NODE_FILE="$DIR/allnodes.txt" RESULT_FILE="$DIR/allresults.txt" MARK_FILE="$DATA/node_marks.json" EXCLUDE_WORDS="$(get exclude)" lua -e '
    local function lines(p) local f=io.open(p or ""); if not f then return {} end; local t={}; for l in f:lines() do t[#t+1]=l end; f:close(); return t end
    local delays={}; for _,l in ipairs(lines(os.getenv("RESULT_FILE"))) do local d,n=l:match("^(%d+)\t(.*)$"); if d then delays[n]=tonumber(d) end end
    local blocked,fav={},{}
    local ok,j=pcall(require,"luci.jsonc")
    if ok then
      local f=io.open(os.getenv("MARK_FILE") or ""); if f then
        local ok2,d=pcall(j.parse, f:read("*a") or ""); f:close()
        if ok2 and type(d)=="table" then
          if type(d.block)=="table" then for _,n in ipairs(d.block) do blocked[tostring(n)]=true end end
          if type(d.fav)=="table" then for _,n in ipairs(d.fav) do fav[tostring(n)]=true end end
        end
      end
    end
    local words={}; for w in tostring(os.getenv("EXCLUDE_WORDS") or ""):gmatch("%S+") do words[#words+1]=w end
    local out={}
    for _,l in ipairs(lines(os.getenv("NODE_FILE"))) do
      local name=l:match("^([^\t]+)"); local d=name and delays[name]; local fake=false
      for _,w in ipairs(words) do if name and name:find(w,1,true) then fake=true; break end end
      if d and not fake and not blocked[name] then out[#out+1]={d=d,n=name,f=fav[name] and 1 or 0} end
    end
    -- 收藏节点在同延迟档内获得 20ms 排序偏好；输出仍是真实延迟。
    table.sort(out,function(a,b)
      local ka=a.d-(a.f==1 and 20 or 0); local kb=b.d-(b.f==1 and 20 or 0)
      if ka==kb then return a.n<b.n end
      return ka<kb
    end)
    for _,x in ipairs(out) do io.write(x.d,"\t",x.n,"\n") end
  ' > $DIR/stage1.txt 2>/dev/null
  local TAB=$(printf '\t')

  # ---- 决赛: 只当可用性闸门, 不再参与排名 ----
  # 排名一律用初赛延迟。Gemini 只判断可用性，避免高抖动 URL 参与排序。
  # v3.5: 优先一次组测速拿到全组 Gemini 结果；接口失败才逐节点测 Top N。
  cp $DIR/stage1.txt $DIR/top5d.txt
  cut -f2 $DIR/top5d.txt > $DIR/top5.txt
  : > $DIR/stage2.txt
  if group_delay_snapshot "$gemini_url" 6000 > $DIR/stage2.txt; then
    log run "Gemini 组闸门完成: $(wc -l < $DIR/stage2.txt) 个节点通过"
  else
    head -n "$finalists" $DIR/top5d.txt | cut -f2 > $DIR/finalists.txt
    local gtotal=$(wc -l < $DIR/finalists.txt 2>/dev/null)
    [ -z "$gtotal" ] && gtotal=1
    local gi=0
    while read -r name; do
      [ -z "$name" ] && continue
      gi=$((gi+1))
      set_progress "nodes" "Gemini 准入探测 ($gi/$gtotal)" $((60 + gi*10/gtotal))
      d=$(node_delay "$name" "$gemini_url" 6000)
      [ -z "$d" ] && d=$(node_delay "$name" "$gemini_url" 6000)
      [ -n "$d" ] && printf '%s\t%s\n' "$d" "$name" >> $DIR/stage2.txt
    done < $DIR/finalists.txt
    sort -n $DIR/stage2.txt > $DIR/stage2.tmp 2>/dev/null && mv $DIR/stage2.tmp $DIR/stage2.txt
  fi
  cut -f2 $DIR/stage2.txt > $DIR/stage2_names.txt 2>/dev/null
  t_gemini=$(date +%s)

  # 按初赛顺序过闸门, 第一个通过决赛的就是目标
  : > $DIR/best_order.txt
  while IFS="$TAB" read -r d nm; do
    [ -z "$nm" ] && continue
    grep -qx "$nm" $DIR/stage2_names.txt || continue
    printf '%s\t%s\n' "$d" "$nm" >> $DIR/best_order.txt
  done < $DIR/top5d.txt

  # 闸门全灭时退回初赛第一名, 保证永远有目标
  best=$(head -1 $DIR/best_order.txt 2>/dev/null | cut -f2)
  bestd=$(head -1 $DIR/best_order.txt 2>/dev/null | cut -f1)
  if [ -z "$best" ]; then
    log run "决赛全部未通过, 按初赛排名兜底"
    best=$(head -1 $DIR/top5d.txt | cut -f2)
    bestd=$(head -1 $DIR/top5d.txt | cut -f1)
  fi
  bestdf=$(awk -F '\t' -v n="$best" '$2==n{print $1; exit}' $DIR/stage2.txt 2>/dev/null)
  bestfin="未通过"
  [ -n "$bestdf" ] && bestfin="${bestdf} ms"

  switched=0
  if [ "$do_switch_allowed" = "1" ] && [ -n "$best" ]; then
    if [ "$now" = "$best" ]; then
      rm -f $DATA/switch_candidate 2>/dev/null
      log run "无需切换: $now 已是最快 (初赛 $bestd ms, 决赛 $bestfin)"
    else
      dosw=0
      curd1=$(awk -F '\t' -v n="$now" '$2==n{print $1; exit}' $DIR/stage1.txt 2>/dev/null)
      curdf=$(awk -F '\t' -v n="$now" '$2==n{print $1; exit}' $DIR/stage2.txt 2>/dev/null)
      curdfin="未通过"
      [ -n "$curdf" ] && curdfin="${curdf} ms"
      if [ -z "$curd1" ]; then
        # 当前节点已失效/被排除：立即切换，不受滞回与冷却限制。
        dosw=1
        log run "当前 $now 初筛无结果，立即切到 $best (初赛${bestd}ms)"
      else
        gain=$((curd1 - bestd))
        gain_ok=0
        if [ "$gain" -ge "$threshold" ] && [ $((bestd * 100)) -le $((curd1 * (100 - need_gain_pct))) ]; then
          gain_ok=1
        fi
        if [ "$gain_ok" = "1" ]; then
          tsnow=$(date +%s)
          prev_name=$(cut -f1 $DATA/switch_candidate 2>/dev/null)
          prev_count=$(cut -f2 $DATA/switch_candidate 2>/dev/null); [ -z "$prev_count" ] && prev_count=0
          prev_ts=$(cut -f3 $DATA/switch_candidate 2>/dev/null); [ -z "$prev_ts" ] && prev_ts=0
          if [ "$prev_name" = "$best" ] && [ $((tsnow - prev_ts)) -le 1800 ]; then
            cand_count=$((prev_count + 1))
          else
            cand_count=1
          fi
          printf '%s\t%s\t%s\n' "$best" "$cand_count" "$tsnow" > $DATA/switch_candidate
          last_switch=$(cat $DATA/last_switch 2>/dev/null || echo 0)
          if [ "$cand_count" -ge "$hysteresis" ] && [ $((tsnow - last_switch)) -ge "$need_cooldown" ]; then
            dosw=1
          else
            log run "切换候选 $best 初赛${bestd}ms (当前${curd1}ms, 提升${gain}ms, 连续${cand_count}/${hysteresis}, 保持$((tsnow-last_switch))/${need_cooldown}s)"
          fi
        else
          rm -f $DATA/switch_candidate 2>/dev/null
          log run "保持当前: $now 初赛${curd1}ms/决赛${curdfin} vs 最快 $best 初赛${bestd}ms/决赛${bestfin} (提升不足: ${gain}ms / ${need_gain_pct}%)"
        fi
      fi
      if [ "$dosw" = "1" ]; then
        oldnow="$now"
        if switch_api "$best"; then
          switched=1
          now="$best"
          date +%s > $DATA/last_switch
          log run "已切换 $group: $oldnow (初赛${curd1:-无}) -> $best (初赛${bestd}ms, 决赛${bestfin})"
        else
          log run "切换失败: $group -> $best (API 未接受请求, 保持原节点)"
        fi
        rm -f $DATA/switch_candidate 2>/dev/null
      fi
    fi
  fi

  # 分类测速 (视频/流媒体/AI)
  set_progress "sites" "分类测速(视频/流媒体/AI)" 78
  build_sites_json
  t_sites=$(date +%s)

  set_progress "switch" "计算最快节点并切换" 90

  # 状态 JSON: top 按初赛排名输出, d=初赛延迟(排名依据), f=决赛延迟(null=未过闸门)
  # 同样 tmp+mv: 页面读的就是这个文件, 半截 JSON 会让 jsonfilter 直接报错。
  # （撕裂读实测数据见 build_nodes_json 的注释）
  local SJ=$DATA/status.json.tmp
  printf '{"ts":%s,"duration":%s,"group":"%s","now":"%s","switched":%s,"candidates":%s,"top":[' "$(date +%s)" "$(( $(date +%s) - run_start ))" "$(json_esc "$group")" "$(json_esc "$now")" "$switched" "$n_cand" > $SJ
  i=0
  while IFS="$TAB" read -r d nm; do
    [ -z "$nm" ] && continue
    fd=$(awk -F '\t' -v n="$nm" '$2==n{print $1; exit}' $DIR/stage2.txt 2>/dev/null)
    q=$(node_quality "$d" "$fd" "$nm")
    [ $i -gt 0 ] && printf ',' >> $SJ
    if [ -n "$fd" ]; then
      printf '{"d":%s,"f":%s,"q":%s,"n":"%s"}' "$d" "$fd" "$q" "$(json_esc "$nm")" >> $SJ
    else
      printf '{"d":%s,"f":null,"q":%s,"n":"%s"}' "$d" "$q" "$(json_esc "$nm")" >> $SJ
    fi
    i=$((i+1))
  done < $DIR/top5d.txt
  printf ']}' >> $SJ
  mv $SJ $DATA/status.json

  top5line=$(head -5 $DIR/top5d.txt | cut -f2 | tr '\n' ' ')   # 历史行只记 Top5
  okn=$(grep -o '"s":"ok"' $DATA/nodes.json | wc -l)
  deadn=$(grep -o '"s":"dead"' $DATA/nodes.json | wc -l)
  faken=$(grep -o '"s":"fake"' $DATA/nodes.json | wc -l)
  echo "$(date '+%F %T') switch=$switched group=$group best=$best $bestd ms 可用=$okn 失效=$deadn 假节点=$faken 决赛=${bestdf:-未通过}ms top: $top5line" >> $DATA/history.log
  tail -50 $DATA/history.log > $DATA/history.tmp 2>/dev/null && mv $DATA/history.tmp $DATA/history.log

  sz=$(wc -c < $LOG 2>/dev/null || echo 0)
  [ "$sz" -gt 204800 ] && mv $LOG $LOG.old
  log run "阶段耗时: 收集 $((t_collect-run_start))s, 组初筛 $((t_group-t_collect))s, JSON $((t_initial-t_group))s, Gemini $((t_gemini-t_initial))s, 分类 $((t_sites-t_gemini))s, 汇总 $(( $(date +%s)-t_sites ))s"
  set_progress "done" "测速完成" 100
  run_mark_clear
  # 记录本轮结束时刻: failover 据此避开测速后的探测拥塞尾巴(见其「静默期」判断)
  date +%s > $DATA/last_run 2>/dev/null
  return 0
}

# ---------- 备用节点预选 ----------
# 把 $DIR/bak_top.txt (延迟<TAB>节点名, 已排序) 写成 $DATA/backup.json
write_backup_json() { # group now probed_count gemini_ok_count
  local group="$1" now="$2" probed="$3" gok="${4:-0}"
  local TAB=$(printf '\t')
  local j=0
  local BJ=$DATA/backup.json.tmp
  printf '{"ts":%s,"group":"%s","now":"%s","probed":%s,"gemini_ok":%s,"list":[' "$(date +%s)" "$(json_esc "$group")" "$(json_esc "$now")" "$probed" "$gok" > $BJ
  while IFS="$TAB" read -r d nm; do
    [ -z "$nm" ] && continue
    [ $j -gt 0 ] && printf ',' >> $BJ
    # g = Gemini 决赛延迟；只有 Gemini 准入通过的节点才有这个字段
    local g=""
    if [ -f $DIR/bak_gemini.map ]; then
      # 精确匹配节点名：grep -F 是子串匹配，节点名互为子串时会把 g 记到错误节点上
      g=$(awk -F'\t' -v n="$nm" '$1==n {print $2; exit}' $DIR/bak_gemini.map 2>/dev/null)
    fi
    if [ -n "$g" ]; then
      printf '{"n":"%s","d":%s,"g":%s}' "$(json_esc "$nm")" "$d" "$g" >> $BJ
    else
      printf '{"n":"%s","d":%s}' "$(json_esc "$nm")" "$d" >> $BJ
    fi
    j=$((j+1))
  done < $DIR/bak_top.txt
  printf ']}' >> $BJ
  mv $BJ $DATA/backup.json
  date +%s > $DATA/last_backup
}

backup_do() {
  v=$(api_get /version)
  if ! echo "$v" | grep -q version; then
    log backup "OpenClash API 不可达, 跳过"
    return 1
  fi

  local group=$(get group); [ -z "$group" ] && group='宝贝云'
  local tu=$(get test_url); [ -z "$tu" ] && tu='https://www.gstatic.com/generate_204'
  local thr=$(get failover_threshold); [ -z "$thr" ] && thr=3000
  local probe=$(get backup_probe); [ -z "$probe" ] && probe=8
  local keep=$(get backup_keep); [ -z "$keep" ] && keep=3
  local to=$(get timeout); [ -z "$to" ] && to=4000

  local cur=$(api_get "/proxies/$(urlenc "$group")" | grep -o '"now":"[^"]*"' | head -1 | cut -d'"' -f4)
  local TAB=$(printf '\t')
  # cur 为空时 grep -vF "" 会把所有行都过滤掉, 用一个不可能出现的哨兵兜住
  local curf="$cur"
  [ -z "$curf" ] && curf='__none__'

  # 候选池: 优先持久化的 nodes.json (带上次延迟, 跨重启可用), 退回持久化的 candidates.txt
  # 必须按上次延迟升序再取前 probe 个 —— 原先直接 head -probe 取的是 nodes.json 的书写
  # 顺序(也就是订阅顺序), 实测会漏掉比入选者更快的中转节点, 「预选最快节点」名不副实。
  : > $DIR/bak_cand.txt
  tr '{' '\n' < $DATA/nodes.json 2>/dev/null \
    | grep '"d":[0-9]*,"s":"ok"' \
    | sed 's#.*"n":"\([^"]*\)".*"d":\([0-9]*\).*#\2'"$TAB"'\1#' \
    | sort -n > $DIR/bak_all.txt
  filter_blocked_field 2 < $DIR/bak_all.txt \
    | grep -vF "$curf" | cut -f2 | head -$probe > $DIR/bak_cand.txt
  [ -s $DIR/bak_cand.txt ] || {
    cat $DATA/candidates.txt 2>/dev/null | filter_blocked_names \
      | grep -vF "$curf" | head -$probe > $DIR/bak_cand.txt
  }
  [ -s $DIR/bak_cand.txt ] || { log backup "无候选节点, 跳过"; return 1; }

  local n_total=$(wc -l < $DIR/bak_cand.txt)
  : > $DIR/bak_res.txt
  : > $DIR/bak_par.out
  local i=0
  while read -r name; do
    [ -z "$name" ] && continue
    # 不再按 failover_threshold 预筛: 阈值内的节点常常只有一两个,
    # 一旦它们也超时就没有退路。备用池改为「有响应即收录, 按延迟升序保留」,
    # 真断网时一个 3 秒的节点也强过没有节点。
    ( d=$(node_delay "$name" "$tu" "$to")
      [ -n "$d" ] && printf '%s\t%s\n' "$d" "$name" >> $DIR/bak_par.out ) &
    i=$((i+1))
    [ $i -ge 4 ] && { wait; i=0; }
  done < $DIR/bak_cand.txt
  wait
  cat $DIR/bak_par.out >> $DIR/bak_res.txt 2>/dev/null
  rm -f $DIR/bak_par.out
  sort -n $DIR/bak_res.txt > $DIR/bak_res.tmp 2>/dev/null && mv $DIR/bak_res.tmp $DIR/bak_res.txt

  # ---- Gemini 准入：只对初赛有响应的候选并行复核 gemini_url ----
  # 每个并发写独立文件再合并，避免 4 个子 shell 追加同一文件时行交错。
  # 结果按「Gemini 可用优先 + Gemini 延迟升序」排列，不足 keep 时用通用节点补足，
  # 这样既保证自动切换只挑支持 Gemini 的节点，又不会让通用故障转移只剩一个备用。
  : > $DIR/bak_gemini.map
  rm -f $DIR/bak_gemini.*.out 2>/dev/null
  local gemini_ok=0
  if [ "$(get gemini_backup_enable)" = "1" ] && [ -s $DIR/bak_res.txt ]; then
    local gu=$(get gemini_url); [ -z "$gu" ] && gu='https://gemini.google.com'
    local gt=$(get gemini_backup_timeout); [ -z "$gt" ] && gt=6000
    local gi=0
    while IFS="$TAB" read -r d nm; do
      [ -z "$nm" ] && continue
      gi=$((gi+1))
      ( gd=$(node_delay "$nm" "$gu" "$gt")
        [ -n "$gd" ] && printf '%s\t%s\n' "$nm" "$gd" > $DIR/bak_gemini.$gi.out ) &
      [ $((gi % 4)) -eq 0 ] && wait
    done < $DIR/bak_res.txt
    wait
    cat $DIR/bak_gemini.*.out > $DIR/bak_gemini.map 2>/dev/null
    rm -f $DIR/bak_gemini.*.out 2>/dev/null
    gemini_ok=$(wc -l < $DIR/bak_gemini.map)
    : > $DIR/bak_gemini_list.txt
    : > $DIR/bak_generic_list.txt
    while IFS="$TAB" read -r d nm; do
      [ -z "$nm" ] && continue
      # 精确匹配，避免节点名互为子串时误纳入
      local gd=$(awk -F'\t' -v n="$nm" '$1==n {print $2; exit}' $DIR/bak_gemini.map 2>/dev/null)
      if [ -n "$gd" ]; then
        printf '%s\t%s\t%s\n' "$gd" "$d" "$nm" >> $DIR/bak_gemini_list.txt
      else
        printf '%s\t%s\n' "$d" "$nm" >> $DIR/bak_generic_list.txt
      fi
    done < $DIR/bak_res.txt
    : > $DIR/bak_ordered.txt
    [ -s $DIR/bak_gemini_list.txt ] && sort -n $DIR/bak_gemini_list.txt | cut -f2,3 >> $DIR/bak_ordered.txt
    [ -s $DIR/bak_generic_list.txt ] && sort -n $DIR/bak_generic_list.txt >> $DIR/bak_ordered.txt
    mv $DIR/bak_ordered.txt $DIR/bak_res.txt
    log backup "Gemini 准入: $gemini_ok/$n_total 个候选可用；按 Gemini 延迟优先，通用节点补足至 $keep"
  fi

  head -$keep $DIR/bak_res.txt > $DIR/bak_top.txt
  local n_keep=$(wc -l < $DIR/bak_top.txt)
  write_backup_json "$group" "$cur" "$n_total" "$gemini_ok"

  if [ "$n_keep" -gt 0 ]; then
    log backup "已预选 $n_keep 个备用节点 (探测 $n_total): $(cut -f2 $DIR/bak_top.txt | tr '\n' ' ')| 当前 $cur"
  else
    log backup "候选节点全部超时 (探测 $n_total), 未选出备用节点"
  fi
  return 0
}

# cron 每分钟唤起, 这里按 backup_interval 自检时间戳决定是否真跑。
# 不用 */90: cron 分钟字段最大 59, 写不出 90 分钟周期。
# 自检还有个好处 —— 设备每天 02:00 自动重启, 固定时间点会被跳过, 自检不会。
backup_select() {
  [ "$(get backup_enable)" = "0" ] && return 0
  # 残留自愈必须排在间隔检查【之前】: 否则间隔没到就提前 return,
  # 陈旧标记会一直挂着, 最长要等一个完整间隔(90 分钟)才被清掉。
  # 与主测速互斥: 两边都用 mkdir 锁 + $DATA/running 标记(带超时自愈)
  run_busy && return 0
  local iv=$(get backup_interval); [ -z "$iv" ] && iv=90
  local now=$(date +%s)
  local last=$(cat $DATA/last_backup 2>/dev/null || echo 0)
  [ $((now - last)) -lt $((iv * 60)) ] && return 0
  mkdir $DIR/lock 2>/dev/null || return 0
  trap 'rmdir $DIR/lock 2>/dev/null; rm -f $DATA/running 2>/dev/null' EXIT INT TERM
  run_mark_set
  backup_do
  local rc=$?
  run_mark_clear
  return $rc
}

# ---------- Gemini 感知的备用节点自动切换 ----------
# 状态文件放 $DATA（overlay，跨重启保留）。gemini_check 与通用 failover 共用
# 同一条每分钟 cron，但有自己独立的间隔、连续失败计数与冷却，互不干扰。
gemini_state_get() { # key -> value
  [ -f $DATA/gemini_state ] || return 0
  grep "^$1=" $DATA/gemini_state 2>/dev/null | head -1 | cut -d= -f2-
}
gemini_state_set() { # key value
  : > $DATA/gemini_state.tmp
  [ -f $DATA/gemini_state ] && grep -v "^$1=" $DATA/gemini_state >> $DATA/gemini_state.tmp 2>/dev/null
  printf '%s=%s\n' "$1" "$2" >> $DATA/gemini_state.tmp
  mv $DATA/gemini_state.tmp $DATA/gemini_state
}

# 从 backup.json 里挑 Gemini 可用（带 g 字段）的备用节点，复核后切换。
# 返回 0 = 已发出切换，1 = 未切换（交给通用 failover 兜底）。
gemini_failover() {
  [ "$(get gemini_backup_enable)" = "1" ] || return 1
  [ -f $DATA/backup.json ] || return 1
  local TAB=$(printf '\t')
  local gu=$(get gemini_url); [ -z "$gu" ] && gu='https://gemini.google.com'
  local gt=$(get gemini_backup_timeout); [ -z "$gt" ] && gt=6000
  local cd=$(get gemini_switch_cooldown); [ -z "$cd" ] && cd=300
  local now=$(date +%s)
  local last=$(gemini_state_get last_switch); [ -z "$last" ] && last=0
  if [ $((now - last)) -lt "$cd" ]; then
    log gemini "冷却中 ($((now-last))s < ${cd}s), 暂不切换"
    return 1
  fi
  # 与通用故障转移共享冷却：同一分钟 cron 里两条链路都可能切换，
  # 避免刚被 failover 切过又立刻被 Gemini 逻辑再切一次。
  # 用 last_failover_switch（只在通用切换成功时写），而不是 last_failover ——
  # 后者在「无可用备用」失败分支也会被刷新，会反复误伤 Gemini 切换。
  local lf=$(cat $DATA/last_failover_switch 2>/dev/null || echo 0)
  local fcd=$(get failover_cooldown); [ -z "$fcd" ] && fcd=120
  if [ $((now - ${lf:-0})) -lt "$fcd" ]; then
    log gemini "通用故障转移冷却中 ($((now-${lf:-0}))s < ${fcd}s), 暂不切换"
    return 1
  fi
  local group=$(get group); [ -z "$group" ] && group='宝贝云'
  local cur=$(api_get "/proxies/$(urlenc "$group")" | grep -o '"now":"[^"]*"' | head -1 | cut -d'"' -f4)
  grep -o '"n":"[^"]*","d":[0-9]*,"g":[0-9]*' $DATA/backup.json 2>/dev/null \
    | sed 's/"n":"//; s/","d":[^,]*,"g":/\t/' | sort -n -k2 > $DIR/gem_cand.txt
  filter_blocked_field 1 < $DIR/gem_cand.txt > $DIR/gem_cand.f 2>/dev/null \
    && mv $DIR/gem_cand.f $DIR/gem_cand.txt
  if [ ! -s $DIR/gem_cand.txt ]; then
    log gemini "备用名单中没有 Gemini 可用节点，跳过自动切换"
    return 1
  fi
  while IFS="$TAB" read -r nm g; do
    [ -z "$nm" ] && continue
    [ "$nm" = "$cur" ] && continue
    local vd=$(node_delay "$nm" "$gu" "$gt")
    if [ -n "$vd" ]; then
      local swok=0
      if [ -n "$KP_DRY_RUN" ]; then
        swok=1
        log gemini "DRY_RUN: 将切换到 $nm (Gemini ${vd}ms)"
      elif switch_api "$nm"; then
        swok=1
      fi
      if [ "$swok" != "1" ]; then
        log gemini "切换失败: API 拒绝 $nm，继续尝试下一个候选"
        continue
      fi
      log gemini "自动切换: 当前节点 Gemini 失效 -> $nm (Gemini ${vd}ms)"
      gemini_state_set last_switch "$now"
      gemini_state_set last_target "$nm"
      gemini_state_set cur_gemini_ok "1"
      gemini_state_set fail_count "0"
      printf '%s\n' "$now" > $DATA/last_failover
      printf '%s\n' "$now" > $DATA/last_failover_switch
      return 0
    fi
  done < $DIR/gem_cand.txt
  log gemini "Gemini 备用全部复核失败，保留当前节点，交给通用故障转移"
  return 1
}

# 当前节点「网络正常但 Gemini 失效」自检。连续 N 次确认后才切换，避免误判抖动。
# mode:
#   auto  = cron 调用；需开关开启、按间隔跳过、测速中不跑、连续失败后自动切换
#   force = 页面「检测 Gemini」；绕过开关与间隔，只做一次真实探测并返回结构化结果，
#           **永远只诊断、绝不切换**。切换只由后台 auto 自检触发，避免用户点
#           「检测」就意外换节点（开关默认开启后尤其重要）。
gemini_check() {
  local mode="${1:-auto}"
  local enabled=0; [ "$(get gemini_backup_enable)" = "1" ] && enabled=1
  if [ "$mode" = "auto" ]; then
    [ "$enabled" = "1" ] || return 0
    run_busy && return 0
  fi
  local gu=$(get gemini_url); [ -z "$gu" ] && gu='https://gemini.google.com'
  local gt=$(get gemini_backup_timeout); [ -z "$gt" ] && gt=6000
  local iv=$(get gemini_check_interval); [ -z "$iv" ] && iv=5
  local need=$(get gemini_fail_count); [ -z "$need" ] && need=2
  local now=$(date +%s)
  # auto 用独立时间戳：页面 force 检测不能把后台自检推迟一个完整间隔，
  # 否则手动点一次「检测 Gemini」会造成 5 分钟自动保护空窗。
  local last=$(gemini_state_get last_auto_check); [ -z "$last" ] && last=0
  if [ "$mode" = "auto" ] && [ $((now - last)) -lt $((iv * 60)) ]; then return 0; fi
  gemini_state_set last_check "$now"
  [ "$mode" = "auto" ] && gemini_state_set last_auto_check "$now"
  local group=$(get group); [ -z "$group" ] && group='宝贝云'
  local cur=$(api_get "/proxies/$(urlenc "$group")" | grep -o '"now":"[^"]*"' | head -1 | cut -d'"' -f4)
  local netok=0 gok=0 gdelay=0 switched=0 fc=0 d=""
  local bgc=0
  [ -f $DATA/backup.json ] && bgc=$(grep -o '"g":[0-9]*' $DATA/backup.json 2>/dev/null | wc -l)
  if [ -n "$cur" ]; then
    # 先确认通用网络正常，避免把整体断网误判成 Gemini 失效
    d=$(probe_delay_multi "$cur" 5000)
    [ -n "$d" ] && netok=1
    if [ "$netok" = "1" ]; then
      local gd=$(node_delay "$cur" "$gu" "$gt")
      if [ -n "$gd" ]; then gok=1; gdelay=$gd; fi
    fi
  fi
  if [ "$gok" = "1" ]; then
    gemini_state_set cur_gemini_ok "1"
    gemini_state_set fail_count "0"
    gemini_state_set last_gemini_delay "$gdelay"
    log gemini "当前节点 Gemini 正常: $cur ${gdelay}ms (mode=$mode)"
  elif [ "$netok" = "0" ]; then
    # 通用网络/代理 API 不通时无法判定 Gemini，标成「未检测」而不是「失效」，
    # 否则 OpenClash 停用期间页面会一直误报「Gemini 失效」。
    gemini_state_set cur_gemini_ok "unknown"
    log gemini "通用网络或 OpenClash API 不通，跳过 Gemini 判定: $cur (mode=$mode)"
  else
    gemini_state_set cur_gemini_ok "0"
    fc=$(gemini_state_get fail_count); [ -z "$fc" ] && fc=0
    fc=$((fc + 1))
    gemini_state_set fail_count "$fc"
    log gemini "当前节点 Gemini 失效 ($fc/$need): $cur (通用延迟 ${d}ms 正常, mode=$mode)"
    # 只有后台 auto 自检才允许切换；页面 force 永远只返回诊断结果
    if [ "$mode" = "auto" ] && [ "$enabled" = "1" ] && [ "$fc" -ge "$need" ]; then
      gemini_failover && switched=1
    fi
  fi
  printf '{"ok":true,"checked":true,"mode":"%s","enabled":%s,"current":"%s","network_ok":%s,"gemini_ok":%s,"gemini_delay":%s,"backup_gemini":%s,"fail_count":%s,"switched":%s}\n' \
    "$mode" "$enabled" "$(json_esc "$cur")" "$netok" "$gok" "$gdelay" "$bgc" "$fc" "$switched" \
    > $DIR/gemini_check_result.json
}

failover_check() { # 断线自动故障转移
  run_busy && return 0
  local now=$(date +%s)
  # 冷却时间戳放 overlay: 原先在 /tmp, 每天 02:00 重启后被清零, 冷却形同虚设
  local last=$(cat $DATA/last_failover 2>/dev/null || cat $DIR/last_failover 2>/dev/null || echo 0)
  local cd=$(get failover_cooldown); [ -z "$cd" ] && cd=120
  [ $((now - last)) -lt $cd ] && return 0
  v=$(api_get /version)
  echo "$v" | grep -q version || { log failover "API不可达, 跳过"; return 0; }
  local group=$(get group); [ -z "$group" ] && group='宝贝云'
  local cur=$(api_get "/proxies/$(urlenc "$group")" | grep -o '"now":"[^"]*"' | head -1 | cut -d'"' -f4)
  [ -z "$cur" ] && return 0
  case "$cur" in GLOBAL|DIRECT|REJECT|REJECT-DROP|COMPATIBLE|PASS|PASS-RULE|自动选择|延迟最低|宝贝云) return 0 ;; esac
  # 静默期: 一轮 44 节点全量测速结束后, mihomo 的延迟探测通道会留下十几秒的
  # 拥塞尾巴, 此时连刚测过、延迟正常的节点都会返回超时。等它冷却再检测,
  # 否则每轮测速后必然紧跟一次「全节点超时」的伪故障转移。
  # 对照日志可见: 20:09:46 测速 -> 20:11:01 全超时, 20:11:21 测速 -> 20:14:20 全超时。
  local lr=$(cat $DATA/last_run 2>/dev/null || echo 0)
  local quiet=$(get failover_quiet); [ -z "$quiet" ] && quiet=90
  if [ "$lr" -gt 0 ] && [ $((now - lr)) -lt $quiet ]; then
    log failover "全量测速刚结束 $((now-lr))s (静默期 ${quiet}s), 跳过本轮检测"
    return 0
  fi
  local thr=$(get failover_threshold); [ -z "$thr" ] && thr=3000
  local tu=$(get test_url); [ -z "$tu" ] && tu='https://www.gstatic.com/generate_204'
  local TAB=$(printf '\t')
  local d=$(probe_delay_multi "$cur" 5000)
  if [ -z "$d" ] || [ "$d" -gt "$thr" ]; then
    # 抖动过滤: 首探失败不立刻判故障, 隔 3 秒复测一次。
    # 单次超时常常只是瞬时拥塞(测速尾巴、上游抖动), 一次就切换既没必要,
    # 还容易从 270ms 的好节点切到 800ms 的差节点。
    sleep 3
    local d2=$(probe_delay_multi "$cur" 5000)
    if [ -n "$d2" ] && [ "$d2" -le "$thr" ]; then
      log failover "瞬时抖动已恢复: $cur 首探${d:-超时}ms -> 复测 ${d2}ms"
      return 0
    fi
    d="$d2"
  fi
  if [ -n "$d" ] && [ "$d" -le "$thr" ]; then
    log failover "正常: $cur $d ms"
    return 0
  fi
  log failover "异常: $cur ${d:-超时}ms (阈值$thr ms, 已二次复测), 开始故障转移"

  local best="" bestd=0 bsrc=""

  # 优先用预先选好的备用节点短名单, 逐个验证, 命中即切。
  # 每个只需一次探测 (实测约 2.3s), 比当场串行探测 Top5 的十几秒快一个量级。
  if [ "$(get backup_enable)" != "0" ] && [ -f $DATA/backup.json ]; then
    local biv=$(get backup_interval); [ -z "$biv" ] && biv=90
    local bts=$(grep -o '"ts":[0-9]*' $DATA/backup.json 2>/dev/null | head -1 | cut -d: -f2)
    local bage=$((now - ${bts:-0}))
    # 名单最多接受 3 倍间隔的陈旧度; 超期说明预选已停摆, 数据不可信, 退回实时探测
    if [ -n "$bts" ] && [ "$bage" -le $((biv * 60 * 3)) ]; then
      # Gemini 准入开启时，把「支持 Gemini」的备用节点排在短名单最前面；
      # 后面仍追加全部节点并去重，保证没有 Gemini 可用节点时可正常降级。
      : > $DIR/bak_list_g.txt
      if [ "$(get gemini_backup_enable)" = "1" ]; then
        grep -o '"n":"[^"]*","d":[0-9]*,"g":[0-9]*' $DATA/backup.json 2>/dev/null \
          | sed 's#"n":"##; s#","d".*##' > $DIR/bak_list_g.txt
      fi
      grep -o '"n":"[^"]*","d":[0-9]*' $DATA/backup.json 2>/dev/null \
        | sed 's#"n":"##; s#","d".*##' > $DIR/bak_list_all.txt
      awk '!seen[$0]++' $DIR/bak_list_g.txt $DIR/bak_list_all.txt > $DIR/bak_list.raw
      filter_blocked_names < $DIR/bak_list.raw > $DIR/bak_list.txt
      # 不再「命中即 break、超阈值即丢弃」: 先把全部备用节点探一遍记下延迟,
      # 阈值内取最快的; 若全部超阈值但仍有响应, 降级取最快的 ——
      # 原逻辑是超阈值就丢、全丢光则放弃切换,
      # 于是断网时明明有慢节点可用却只能干等下一个冷却周期。
      : > $DIR/bak_probe.txt
      while read -r nm; do
        [ -z "$nm" ] && continue
        [ "$nm" = "$cur" ] && continue
        local vd=$(probe_delay_multi "$nm" 5000)
        if [ -n "$vd" ]; then
          printf '%s\t%s\n' "$vd" "$nm" >> $DIR/bak_probe.txt
          log failover "备用节点探测: $nm ${vd}ms"
        else
          log failover "备用节点不可用: $nm 超时ms"
        fi
      done < $DIR/bak_list.txt
      if [ -s $DIR/bak_probe.txt ]; then
        local hit=$(sort -n $DIR/bak_probe.txt | awk -F'\t' -v t="$thr" '$1<=t {print; exit}')
        if [ -n "$hit" ]; then
          bestd=$(echo "$hit" | cut -f1); best=$(echo "$hit" | cut -f2); bsrc="备用名单"
        else
          local dg=$(sort -n $DIR/bak_probe.txt | head -1)
          bestd=$(echo "$dg" | cut -f1); best=$(echo "$dg" | cut -f2); bsrc="备用名单(降级)"
          log failover "阈值${thr}ms内无节点, 降级选用最快: $best ${bestd}ms"
        fi
      fi
    else
      log failover "备用名单已过期 (${bage}s), 改用实时探测"
    fi
  fi

  # 备用名单没命中, 退回原有逻辑: 从上次全量结果里取 Top5 当场串行探测
  if [ -z "$best" ]; then
    tr '{' '\n' < $DATA/nodes.json 2>/dev/null \
      | grep '"d":[0-9]*,"s":"ok"' \
      | sed 's#.*"n":"\([^"]*\)".*"d":\([0-9]*\).*#\2'"$TAB"'\1#' \
      | sort -n > $DIR/failover_all.txt
    filter_blocked_field 2 < $DIR/failover_all.txt \
      | grep -vF "$cur" | cut -f2 | head -5 > $DIR/failover_list.txt
    [ -s $DIR/failover_list.txt ] || {
      cat $DATA/candidates.txt 2>/dev/null | filter_blocked_names > $DIR/failover_list.txt
      [ -s $DIR/failover_list.txt ] || cat $DIR/candidates.txt 2>/dev/null | filter_blocked_names > $DIR/failover_list.txt
      grep -vF "$cur" $DIR/failover_list.txt > $DIR/failover_list.tmp 2>/dev/null && mv $DIR/failover_list.tmp $DIR/failover_list.txt
    }
    while read -r name; do
      [ -z "$name" ] && continue
      local dd=$(probe_delay_multi "$name" 5000)
      if [ -n "$dd" ]; then
        if [ -z "$best" ] || [ "$dd" -lt "$bestd" ]; then best="$name"; bestd=$dd; bsrc="实时探测"; fi
      fi
    done < $DIR/failover_list.txt
  fi

  if [ -n "$best" ]; then
    # 统一走 switch_api()，让 dry-run 与切换逻辑只有一处；并确认 API 真的接受。
    local swok=0
    if [ -n "$KP_DRY_RUN" ]; then
      swok=1; log failover "DRY_RUN: 将切换到 $best"
    elif switch_api "$best"; then
      swok=1
    fi
    if [ "$swok" = "1" ]; then
      date +%s > $DATA/last_failover
      date +%s > $DATA/last_failover_switch
      # 切到新节点后必须清掉旧节点的 Gemini 连续失败计数，
      # 否则下一次 Gemini 自检会拿旧计数立刻再触发一次切换。
      gemini_state_set fail_count "0"
      # 切到新节点后是「尚未检测」，不是「Gemini 失效」；前端据此显示「未检测」。
      gemini_state_set cur_gemini_ok "unknown"
      gemini_state_set last_target "$best"
      # 备用名单已被消耗 (切换目标成了新的当前节点), 下一分钟立刻重新预选
      rm -f $DATA/last_backup 2>/dev/null
      log failover "已故障转移($bsrc): $cur -> $best ($bestd ms)"
    else
      local short=$cd; [ "$short" -gt 30 ] && short=30
      printf '%s\n' "$(( now - (cd - short) ))" > $DATA/last_failover
      log failover "切换失败: $cur -> $best (API 拒绝), ${short}s 后重试"
    fi
  else
    # 切换失败只压短冷却: 原逻辑在这里同样写满 failover_cooldown(默认120s),
    # 结果是最需要重试的时刻反而等待最久。失败后 30 秒即重试。
    # 直接写「目标时刻」，避免 busybox date 不支持 -d @epoch 时退化成满冷却。
    local short=$cd; [ "$short" -gt 30 ] && short=30
    printf '%s\n' "$(( now - (cd - short) ))" > $DATA/last_failover
    log failover "无可用备用节点, 保持 $cur (${short}s 后重试)"
    log failover "诊断: 主节点与全部备用节点同时超时, 更像整体链路拥塞而非单节点故障, 此时切换无意义"
  fi
}

cron_apply() {
  local iv
  iv=$(get interval); [ -z "$iv" ] && iv=30
  sed -i '/ocspeed-auto/d; /ocspeed-failover/d; /ocspeed-backup/d; /ocspeed-gemini/d; /ocspeed-claude/d; /speedswitch.sh run/d; /speedswitch.sh failover/d; /speedswitch.sh backup/d; /speedswitch.sh gemini /d; /speedswitch.sh claudecheck/d' /etc/crontabs/root 2>/dev/null
  if [ "$(get enabled)" = "1" ]; then
    echo "#ocspeed-auto" >> /etc/crontabs/root
    echo "*/$iv * * * * /usr/libexec/openclash-helper/speedswitch.sh run >>/var/log/ocspeed.log 2>&1" >> /etc/crontabs/root
  fi
  if [ "$(get failover_enable)" = "1" ]; then
    echo "#ocspeed-failover" >> /etc/crontabs/root
    echo "* * * * * /usr/libexec/openclash-helper/speedswitch.sh failover >>/var/log/ocspeed.log 2>&1" >> /etc/crontabs/root
  fi
  # 备用节点预选: cron 每分钟唤起, 由脚本自检时间戳决定是否真跑
  if [ "$(get backup_enable)" != "0" ]; then
    echo "#ocspeed-backup" >> /etc/crontabs/root
    echo "* * * * * /usr/libexec/openclash-helper/speedswitch.sh backup >>/var/log/ocspeed.log 2>&1" >> /etc/crontabs/root
  fi
  # Gemini 自检必须有独立 cron 行：它原本挂在 failover case 上，
  # 一旦「故障转移」停用就没了 failover 行，Gemini 自动切换也会静默失效。
  # 开关关闭时不写这行，零额外请求。
  if [ "$(get gemini_backup_enable)" = "1" ]; then
    echo "#ocspeed-gemini" >> /etc/crontabs/root
    echo "* * * * * /usr/libexec/openclash-helper/speedswitch.sh gemini >>/var/log/ocspeed.log 2>&1" >> /etc/crontabs/root
  fi
  # Claude 完整检测独立调度，默认 60 分钟；与测速轮次解耦。
  if [ "$(get claude_auto)" != "0" ]; then
    civ=$(get claude_interval); [ -z "$civ" ] && civ=60
    case "$civ" in ''|*[!0-9]*) civ=60 ;; esac
    [ "$civ" -lt 5 ] && civ=5
    echo "#ocspeed-claude" >> /etc/crontabs/root
    echo "*/$civ * * * * /usr/libexec/openclash-helper/speedswitch.sh claudecheck >>/var/log/ocspeed.log 2>&1" >> /etc/crontabs/root
  fi
  /etc/init.d/cron restart >/dev/null 2>&1
}

web_status() {
  echo '{'
  echo -n '"running":'; if run_busy; then echo 'true,'; else echo 'false,'; fi
  echo -n '"enabled":'; [ "$(get enabled)" = "1" ] && echo 'true,' || echo 'false,'
  echo -n '"failover_enable":'; [ "$(get failover_enable)" = "1" ] && echo 'true,' || echo 'false,'
  echo -n '"failover_threshold":"'; echo -n "$(get failover_threshold)"; echo '",'
  echo -n '"last_failover":'; cat $DATA/last_failover 2>/dev/null || echo 0
  echo ','
  echo -n '"backup_enable":'; [ "$(get backup_enable)" != "0" ] && echo 'true,' || echo 'false,'
  echo -n '"backup_interval":"'; echo -n "$(get backup_interval)"; echo '",'
  echo -n '"backup":'
  cat $DATA/backup.json 2>/dev/null || echo 'null'
  echo ','
  echo -n '"gemini_backup_enable":'; [ "$(get gemini_backup_enable)" = "1" ] && echo 'true,' || echo 'false,'
  echo -n '"gemini_backup_timeout":"'; echo -n "$(get gemini_backup_timeout)"; echo '",'
  echo -n '"gemini_check_interval":"'; echo -n "$(get gemini_check_interval)"; echo '",'
  echo -n '"gemini_fail_count":"'; echo -n "$(get gemini_fail_count)"; echo '",'
  echo -n '"gemini_switch_cooldown":"'; echo -n "$(get gemini_switch_cooldown)"; echo '",'
  # 独立短超时：api_get 是 10s，代理挂掉时页面轮询会被拖住 10 秒
  echo -n '"oc_api_ok":'; if curl -s -m 3 -H "Authorization: Bearer $SECRET" "$API/version" 2>/dev/null | grep -q version; then echo 'true,'; else echo 'false,'; fi
  echo -n '"cur_gemini_ok":"'; echo -n "$(gemini_state_get cur_gemini_ok)"; echo '",'
  echo -n '"gemini_fail_counter":"'; echo -n "$(gemini_state_get fail_count)"; echo '",'
  echo -n '"last_gemini_check":"'; echo -n "$(gemini_state_get last_check)"; echo '",'
  echo -n '"last_gemini_switch":"'; echo -n "$(gemini_state_get last_switch)"; echo '",'
  echo -n '"last_gemini_target":"'; echo -n "$(json_esc "$(gemini_state_get last_target)")"; echo '",'
  echo -n '"interval":"'; echo -n "$(get interval)"; echo '",'
  echo -n '"threshold":"'; echo -n "$(get threshold)"; echo '",'
  echo -n '"finalists":"'; echo -n "$(get finalists)"; echo '",'
  echo -n '"site_nodes":"'; echo -n "$(get site_nodes)"; echo '",'
  echo -n '"parallel":"'; echo -n "$(get parallel)"; echo '",'
  echo -n '"min_gain_pct":"'; echo -n "$(get min_gain_pct)"; echo '",'
  echo -n '"hysteresis":"'; echo -n "$(get hysteresis)"; echo '",'
  echo -n '"switch_cooldown":"'; echo -n "$(get switch_cooldown)"; echo '",'
  echo -n '"claude_auto":'; [ "$(get claude_auto)" != "0" ] && echo 'true,' || echo 'false,'
  echo -n '"claude_interval":"'; echo -n "$(get claude_interval)"; echo '",'
  echo -n '"group":"'; echo -n "$(json_esc "$(get group)")"; echo '",'
  echo -n '"test_url":"'; echo -n "$(json_esc "$(get test_url)")"; echo '",'
  echo -n '"gemini_url":"'; echo -n "$(json_esc "$(get gemini_url)")"; echo '",'
  echo -n '"exclude":"'; echo -n "$(json_esc "$(get exclude)")"; echo '",'
  now=$(api_get "/proxies/$(get group)" 2>/dev/null | grep -o '"now":"[^"]*"' | head -1 | cut -d'"' -f4)
  echo -n '"current":"'; echo -n "$(json_esc "$now")"; echo '",'
  echo -n '"last":'
  cat $DATA/status.json 2>/dev/null || echo 'null'
  echo ','
  if [ -f $DATA/nodes.json ]; then
    totaln=$(grep -o '"n":"' $DATA/nodes.json | wc -l)
    okn=$(grep -o '"s":"ok"' $DATA/nodes.json | wc -l)
    deadn=$(grep -o '"s":"dead"' $DATA/nodes.json | wc -l)
    faken=$(grep -o '"s":"fake"' $DATA/nodes.json | wc -l)
    echo -n '"nodes":{"total":'$totaln',"ok":'$okn',"dead":'$deadn',"fake":'$faken'},'
  else
    echo -n '"nodes":{"total":0,"ok":0,"dead":0,"fake":0},'
  fi
  echo -n '"history":['
  if [ -f $DATA/history.log ]; then
    # 逐行转义后再包引号：日志行里含节点名，直接 sed 's/^/"/' 遇到引号就破 JSON
    tail -10 $DATA/history.log | while IFS= read -r hl; do
      printf '"%s",' "$(json_esc "$hl")"
    done | sed 's/,$//'
  fi
  echo ']'
  echo '}'
}

testnode() {
  local name="$1"
  local sites=$(get testsites)
  [ -z "$sites" ] && sites='https://www.baidu.com|https://www.bilibili.com|https://www.taobao.com|https://www.qq.com|https://www.google.com|https://www.youtube.com|https://www.netflix.com|https://github.com|https://gemini.google.com|https://chatgpt.com|https://claude.ai'
  printf '%s' "$sites" | tr '|' '\n' | grep . > $DIR/tsites.list
  printf '{"node":"%s","results":[' "$(json_esc "$name")"
  local i=0
  while read -r s; do
    [ -z "$s" ] && continue
    local label=$(echo "$s" | sed 's|https://||; s|/.*||; s|^www\.||')
    local d=$(node_delay "$name" "$s" 2000)
    [ $i -gt 0 ] && printf ','
    if [ -n "$d" ]; then printf '{"site":"%s","d":%s}' "$(json_esc "$label")" "$d"; else printf '{"site":"%s","d":null}' "$(json_esc "$label")"; fi
    i=$((i+1))
  done < $DIR/tsites.list
  printf ']}'
}

switch_api() { # name -> 0 if mihomo accepted the selection
  local name="$1"
  local group=$(get group); [ -z "$group" ] && group='宝贝云'
  local code
  code=$(curl -s -m 8 -o /dev/null -w '%{http_code}' -X PUT \
    -H "Authorization: Bearer $SECRET" -H 'Content-Type: application/json' \
    -d "{\"name\":\"$(json_esc "$name")\"}" "$API/proxies/$(urlenc "$group")" 2>/dev/null)
  case "$code" in 200|204) return 0 ;; esac
  log run "切换 API 返回 HTTP $code (目标 $name)"
  return 1
}

switchnode() {
  switch_api "$1"
}

# ---- Claude 出口 IP 风控自检 ----
# 参考 cljhadream/GutastAI 的评分思路（机房/VPN/代理/滥用标记扣分），
# 但全部改成路由器本地可用、无需 API key 的数据源：
#   · ip-api.com 免费层：出口 IP + 国家/ASN + hosting/proxy/mobile 标记
#   · claude.ai 真实请求：Cloudflare "Just a moment..." 即判定出口被风控拦截
# 所有请求都走当前 OpenClash 的 HTTP 代理端口，因此反映的是「当前节点出口」。
# 只读探测，不发送任何账号凭据，也不尝试绕过风控。
claude_check() {
  local port=$(uci -q get openclash.config.http_port 2>/dev/null)
  [ -z "$port" ] && port=7890
  local proxy="http://127.0.0.1:$port"
  local ip="" country="" cc="" org="" isp="" asn=""
  local hosting=0 proxyflag=0 mobile=0
  local score=-1 verdict="unknown" advice="无法判定，请稍后重试"
  local code="000" challenge=0 api_ok=0

  local ipjson=$(curl -s -m 12 -x "$proxy" \
    'http://ip-api.com/json/?fields=status,country,countryCode,isp,org,as,mobile,proxy,hosting,query' 2>/dev/null)
  if [ -n "$ipjson" ] && printf '%s' "$ipjson" | grep -q '"status":"success"'; then
    ip=$(printf '%s' "$ipjson" | grep -o '"query":"[^"]*"' | head -1 | cut -d'"' -f4)
    country=$(printf '%s' "$ipjson" | grep -o '"country":"[^"]*"' | head -1 | cut -d'"' -f4)
    cc=$(printf '%s' "$ipjson" | grep -o '"countryCode":"[^"]*"' | head -1 | cut -d'"' -f4)
    isp=$(printf '%s' "$ipjson" | grep -o '"isp":"[^"]*"' | head -1 | cut -d'"' -f4)
    org=$(printf '%s' "$ipjson" | grep -o '"org":"[^"]*"' | head -1 | cut -d'"' -f4)
    asn=$(printf '%s' "$ipjson" | grep -o '"as":"[^"]*"' | head -1 | cut -d'"' -f4)
    printf '%s' "$ipjson" | grep -q '"hosting":true' && hosting=1
    printf '%s' "$ipjson" | grep -q '"proxy":true' && proxyflag=1
    printf '%s' "$ipjson" | grep -q '"mobile":true' && mobile=1
  else
    # 兜底数据源：ipwho.is（HTTPS，无需 key），只拿 IP/国家/ASN
    local who=$(curl -s -m 12 -x "$proxy" 'https://ipwho.is/' 2>/dev/null)
    if [ -n "$who" ] && printf '%s' "$who" | grep -q '"success": *true'; then
      ip=$(printf '%s' "$who" | grep -o '"ip": *"[^"]*"' | head -1 | cut -d'"' -f4)
      country=$(printf '%s' "$who" | grep -o '"country": *"[^"]*"' | head -1 | cut -d'"' -f4)
      cc=$(printf '%s' "$who" | grep -o '"country_code": *"[^"]*"' | head -1 | cut -d'"' -f4)
      org=$(printf '%s' "$who" | grep -o '"org": *"[^"]*"' | head -1 | cut -d'"' -f4)
      isp=$(printf '%s' "$who" | grep -o '"isp": *"[^"]*"' | head -1 | cut -d'"' -f4)
      asn=$(printf '%s' "$who" | grep -o '"asn": *[0-9]*' | head -1 | grep -o '[0-9]*')
    fi
  fi

  local body="$DIR/claude_probe.html"
  code=$(curl -s -m 15 -x "$proxy" -o "$body" -w '%{http_code}' 'https://claude.ai/' 2>/dev/null)
  [ -z "$code" ] && code="000"
  if grep -qi 'Just a moment\|cf-challenge\|cf-browser-verification' "$body" 2>/dev/null; then challenge=1; fi
  rm -f "$body" 2>/dev/null
  # 401 = 正常的未登录 API 响应；403 + 挑战页 = 出口被 Claude/Cloudflare 拦截
  case "$code" in
    200|301|302|401|403) api_ok=1 ;;
  esac
  if [ "$api_ok" = "1" ] && [ "$challenge" = "0" ] && [ "$code" != "403" ]; then
    api_ok=1
  else
    api_ok=0
  fi

  if [ -n "$ip" ]; then
    score=100
    [ "$hosting" = "1" ] && score=$((score - 40))
    [ "$proxyflag" = "1" ] && score=$((score - 25))
    [ "$challenge" = "1" ] && score=$((score - 35))
    if [ "$score" -ge 70 ]; then
      verdict="low";    advice="出口环境较干净，封号风险低；仍建议保持地区与时段稳定"
    elif [ "$score" -ge 40 ]; then
      verdict="medium"; advice="存在机房/VPN 标记或 Claude 挑战页，建议换更稳定的住宅出口"
    else
      verdict="high";   advice="出口被 Claude/Cloudflare 明显风控，强烈建议更换稳定住宅 IP"
    fi
    if [ "$api_ok" = "0" ]; then advice="$advice；Claude 当前不可正常访问"; fi
  fi

  printf '{"ok":true,"checked":%s,"ip":"%s","country":"%s","country_code":"%s","isp":"%s","org":"%s","asn":"%s","hosting":%s,"proxy":%s,"mobile":%s,"claude_http":"%s","claude_ok":%s,"claude_challenge":%s,"score":%s,"verdict":"%s","advice":"%s","ts":%s}\n' \
    "$( [ -n "$ip" ] && echo 1 || echo 0 )" \
    "$(json_esc "$ip")" "$(json_esc "$country")" "$(json_esc "$cc")" \
    "$(json_esc "$isp")" "$(json_esc "$org")" "$(json_esc "$asn")" \
    "$hosting" "$proxyflag" "$mobile" "$code" "$api_ok" "$challenge" \
    "$score" "$verdict" "$(json_esc "$advice")" "$(date +%s)" \
    > "$DIR/claude_check.json"
  log claude "出口 $ip ($country, hosting=$hosting, proxy=$proxyflag) Claude HTTP=$code challenge=$challenge 评分=$score ($verdict)"
}

case "$1" in
  run)     speedtest_full 1 ;;
  testnode) testnode "$2" ;;
  switchnode) switchnode "$2" ;;
  test)    speedtest_full 0 ;;
  nodes)   cat $DATA/nodes.json 2>/dev/null || echo '{"ts":0,"total":0,"nodes":[]}' ;;
  enable)  uci -q set ocspeed.main.enabled='1'; uci commit ocspeed; cron_apply; log cron "已启用自动测速"; echo '{"ok":true}' ;;
  disable) uci -q set ocspeed.main.enabled='0'; uci commit ocspeed; cron_apply; log cron "已停用自动测速"; echo '{"ok":true}' ;;
  status)  web_status ;;
  failover) failover_check ;;
  failovernow) failover_check; echo '{"ok":true}' ;;
  gemini) gemini_check ;;
  geminicheck) rm -f $DIR/gemini_check_result.json; gemini_check force; cat $DIR/gemini_check_result.json 2>/dev/null || echo '{"ok":true,"checked":false}' ;;
  geminifailover) gemini_failover; echo '{"ok":true}' ;;
  geministate) cat $DATA/gemini_state 2>/dev/null || echo '' ;;
  claudecheck) if [ -x /usr/libexec/openclash-helper/claudecheck.sh ]; then /usr/libexec/openclash-helper/claudecheck.sh >/dev/null; cat $DIR/claude_check.json 2>/dev/null || echo '{"ok":false,"busy":true,"msg":"Claude 检测未返回结果"}'; else rm -f $DIR/claude_check.json; claude_check; cat $DIR/claude_check.json 2>/dev/null || echo '{"ok":true,"checked":0}'; fi ;;
  clauderesult) cat $DIR/claude_check.json 2>/dev/null || echo '{"ok":true,"checked":0}' ;;
  backup)  backup_select ;;
  backupnow) if run_busy; then
               echo '{"ok":false,"busy":true,"msg":"已有测速在运行"}'
             else
               rm -f $DATA/last_backup 2>/dev/null
               backup_select
               echo '{"ok":true}'
             fi ;;
  backupjson) cat $DATA/backup.json 2>/dev/null || echo '{"ts":0,"group":"","now":"","probed":0,"list":[]}' ;;
  progress) cat $DIR/progress.json 2>/dev/null || echo '{"phase":"idle","msg":"空闲","pct":0}' ;;
  *) echo "usage: $0 run|test|status|nodes|enable|disable|failover|geminicheck|geminifailover|claudecheck|backup|backupnow"; exit 1 ;;
esac
