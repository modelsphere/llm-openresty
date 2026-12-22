#!/bin/bash
# reject_all: refuse every inference request on a route (isolated scratch openresty + mock backends;
# cleans up after itself).
#   R1-R2  route conf reject_all=true: chat (stream and not) -> 429 with error.code=reject_all, no
#          Retry-After; GET /v1/models (a probe) still reaches the backend -> 200
#   R3     reject_all_status / reject_all_message / reject_all_retry_after are used
#   R4-R7  layers: default off; runtime ?on=1 closes an open route, ?on=0 opens a closed one (runtime
#          wins over the route value); ?reset=1 goes back to the route value; source is reported
#   R8     a closed route never contacts a backend: all peers dead -> still 429, not 502/503
#   R9     unparsable values: reject_all stays off, status falls back to 429, no Retry-After
#   R10    a bad API key is still 401 on a closed route; a good one gets the 429
#   R11    counted in /_reject_all_status and NOT in /_429_status (a planned closure is not load
#          shedding); ?reset_counts=1 zeroes it
#   R12    toggle input: GET -> 405; ?on=1&reset=1 -> 400; ?on=maybe -> 400
#   R13    the runtime override survives `openresty -s reload`
#   R14    /_route_opts lists reject_all with the route's value
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ENGINE="${ENGINE:-$HERE/../session_base.conf}"; MOCK="${MOCK:-$HERE/mock_vllm_sse.py}"
OPENRESTY="${OPENRESTY:-/usr/local/openresty/bin/openresty}"
PY="${PY:-python3}"
"$PY" -c 'import aiohttp' 2>/dev/null || { echo "PY=$PY has no aiohttp (the mock needs it); set PY=<python with aiohttp>"; exit 2; }
PREFIX="${PREFIX:-/tmp/rejectalltest}"
MOCKS="28971 28972"
cleanup(){ "$OPENRESTY" -p "$PREFIX" -c "$PREFIX/nginx.conf" -s stop 2>/dev/null; sleep 1
  for pid in $(ps -eo pid,cmd|grep "$PREFIX/nginx"|grep -v grep|awk '{print $1}'); do kill -9 "$pid" 2>/dev/null; done
  for p in $MOCKS; do for pid in $(ps -eo pid,cmd|grep "mock_vllm_sse.py --port $p"|grep -v grep|awk '{print $1}'); do kill -9 "$pid" 2>/dev/null; done; done
  rm -rf "$PREFIX"; }
trap cleanup EXIT
cleanup 2>/dev/null; mkdir -p "$PREFIX/logs" "$PREFIX/temp"
start=$(grep -n "^init_by_lua_block {" "$ENGINE"|head -1|cut -d: -f1)
srv=$(grep -n "^server {" "$ENGINE"|head -1|cut -d: -f1); end=$(awk -v s="$srv" 'NR<s && /^}/{l=NR} END{print l}' "$ENGINE")
sed -n "${start},${end}p" "$ENGINE" > "$PREFIX/initblock.conf"
source "$HERE/lib_initblock.sh"; prepend_lua_path "$PREFIX/initblock.conf" "$HERE/../lua"

ROUTES="on cu of fl dd bd ak bi"
port_of(){ case $1 in on) echo 19620;; cu) echo 19621;; of) echo 19622;; fl) echo 19623;; dd) echo 19624;; bd) echo 19625;; ak) echo 19626;; bi) echo 19627;; esac; }
{
cat <<'EOF'
worker_processes 1; error_log logs/error.log warn; pid logs/nginx.pid;
events { worker_connections 1024; }
http {
  access_log off; client_body_temp_path temp/cb; proxy_temp_path temp/p; fastcgi_temp_path temp/f; uwsgi_temp_path temp/u; scgi_temp_path temp/s;
  lua_shared_dict ttft_stat 256k; lua_shared_dict tps_stat 256k; lua_shared_dict api_keys 1m; lua_shared_dict reject_stat 128k; lua_shared_dict session_stat 128k;
EOF
for r in $ROUTES; do echo "  lua_shared_dict active_conns_$r 4m; lua_shared_dict cluster_avg_$r 16k; lua_shared_dict lc_locks_$r 1m; lua_shared_dict bad_peers_$r 1m; lua_shared_dict bodylog_ctl_$r 1m; lua_shared_dict cch_ctl_$r 1m;"; done
cat <<'EOF'
  upstream vllm_backends { server 0.0.0.1:1; balancer_by_lua_block { _G.do_balancer() } }
  include initblock.conf;
  init_worker_by_lua_block {
    math.randomseed(ngx.now()*1000 + ngx.worker.pid())
    local live = {{"127.0.0.1",28971,"m1"},{"127.0.0.1",28972,"m2"}}
    local C = {default_max=50, bodylog_default_enabled=false, health_check_interval=2, adaptive_cc=false}
    local function R(x) local t={} for k,v in pairs(C) do t[k]=v end for k,v in pairs(x) do t[k]=v end return t end
    _G.register_route("on", function() return R({peers=live, reject_all=true}) end)
    _G.register_route("cu", function() return R({peers=live, reject_all=true, reject_all_status=503,
                                                 reject_all_message="down for maintenance", reject_all_retry_after=30}) end)
    _G.register_route("of", function() return R({peers=live}) end)
    _G.register_route("fl", function() return R({peers=live, reject_all=false}) end)
    _G.register_route("dd", function() return R({peers={{"127.0.0.1",28979,"dead"}}, reject_all=true}) end)
    _G.register_route("bd", function() return R({peers=live, reject_all="maybe", reject_all_status="abc",
                                                 reject_all_retry_after=-5}) end)
    _G.register_route("bi", function() return R({peers=live, reject_all=true, reject_all_retry_after="inf",
                                                 reject_all_status=444}) end)
    _G.register_route("ak", function() return R({peers=live, reject_all=true, api_keys={["sk-good"]="tester"}}) end)
  }
EOF
for r in $ROUTES; do p=$(port_of $r); cat <<EOF
  server { listen $p; server_name _; set \$routed_session_id "-"; set \$routed_source "-"; set \$routed_mode "-"; set \$routed_peer "-"; set \$routed_dict "";
    location /v1/ { access_by_lua_block { _G.do_route(_G.__route_opts.$r) } body_filter_by_lua_block { _G.bodylog_filter_chunk() } proxy_pass http://vllm_backends; proxy_http_version 1.1; proxy_buffering off; log_by_lua_block { _G.do_log_release(_G.__route_opts.$r) } }
    location = /_reject_all_status { content_by_lua_block { _G.dbg_reject_all_status(_G.__route_opts.$r) } }
    location = /_reject_all_toggle { content_by_lua_block { _G.dbg_reject_all_toggle(_G.__route_opts.$r) } }
    location = /_429_status { content_by_lua_block { _G.dbg_429_status(_G.__route_opts.$r) } }
    location = /_route_opts { content_by_lua_block { _G.dbg_route_opts(_G.__route_opts.$r) } } }
EOF
done
echo "}"
} > "$PREFIX/nginx.conf"

"$OPENRESTY" -p "$PREFIX" -c "$PREFIX/nginx.conf" -t 2>&1 | tail -1 | grep -q "successful" || { echo "nginx -t FAILED"; "$OPENRESTY" -p "$PREFIX" -c "$PREFIX/nginx.conf" -t; exit 1; }
for p in $MOCKS; do setsid nohup "$PY" "$MOCK" --port $p --name m-$p --output-len 5 --chunk-delay-ms 1 >"$PREFIX/mock_$p.log" 2>&1 & disown; done
sleep 3
"$OPENRESTY" -p "$PREFIX" -c "$PREFIX/nginx.conf"; sleep 2

P=0; F=0; ok(){ echo "  ✓ $1"; P=$((P+1)); }; no(){ echo "  ✗ FAIL: $1"; F=$((F+1)); }
U(){ echo "http://127.0.0.1:$(port_of $1)"; }
js(){ "$PY" -c "import sys,json;d=json.load(sys.stdin);print(eval(sys.argv[1]))" "$1"; }
st(){ curl -s "$(U $1)/_reject_all_status" | js "$2"; }
tog(){ curl -s -X POST "$(U $1)/_reject_all_toggle?$2"; }
# chat <route> [stream 0|1] [key] -> writes the body to $PREFIX/body, headers to $PREFIX/hdr, prints the code
chat(){ local s=${2:-0} k=${3:-sk-good}
  curl -s -o "$PREFIX/body" -D "$PREFIX/hdr" -w "%{http_code}" -N -H "Authorization: Bearer $k" -H "Content-Type: application/json" \
    -d "{\"model\":\"x\",\"stream\":$([ "$s" = 1 ] && echo true || echo false),\"max_tokens\":5,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}" \
    "$(U $1)/v1/chat/completions"; }
body(){ js "$1" < "$PREFIX/body"; }
retry_after(){ grep -i "^retry-after:" "$PREFIX/hdr" | tr -d '\r' | awk '{print $2}'; }

echo "############ reject_all ############"
c=$(chat on); [ "$c" = 429 ] && [ "$(body "d['error']['code'], d['error']['type'], d['error']['route']")" = "('reject_all', 'route_unavailable', 'on')" ] \
  && [ -z "$(retry_after)" ] && ok "R1 on: 429, error.code=reject_all, no Retry-After" || no "R1 on: $c $(cat $PREFIX/body)"
c=$(chat on 1); [ "$c" = 429 ] && ok "R1 on: a streaming request is refused too" || no "R1 on stream: $c"
c=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer sk-good" "$(U on)/v1/models"); [ "$c" = 200 ] && ok "R2 on: GET /v1/models (probe) still 200" || no "R2 probe: $c"

c=$(chat cu); [ "$c" = 503 ] && [ "$(retry_after)" = 30 ] && [ "$(body "d['error']['message']")" = "down for maintenance" ] \
  && ok "R3 cu: 503, Retry-After 30, custom message" || no "R3 cu: $c ra=$(retry_after) $(cat $PREFIX/body)"

c=$(chat of); [ "$c" = 200 ] && [ "$(st of "d['on'], d['source']")" = "(False, 'default')" ] && ok "R4 of: open by default, source=default" || no "R4 of: $c $(curl -s $(U of)/_reject_all_status)"
tog of on=1 >/dev/null; c=$(chat of); [ "$c" = 429 ] && [ "$(st of "d['source']")" = "runtime" ] && ok "R5 of: runtime on=1 -> 429, source=runtime" || no "R5 of on=1: $c"
tog of reset=1 >/dev/null; c=$(chat of); [ "$c" = 200 ] && [ "$(st of "d['source']")" = "default" ] && ok "R5 of: reset -> 200, source=default" || no "R5 of reset: $c"
tog on on=0 >/dev/null; c=$(chat on); [ "$c" = 200 ] && [ "$(st on "d['on'], d['source']")" = "(False, 'runtime')" ] && ok "R6 on: runtime on=0 beats route true -> 200" || no "R6 on on=0: $c"
tog on reset=1 >/dev/null; c=$(chat on); [ "$c" = 429 ] && [ "$(st on "d['source']")" = "route" ] && ok "R6 on: reset -> back to the route value, 429" || no "R6 on reset: $c"
tog fl on=1 >/dev/null; c=$(chat fl); [ "$c" = 429 ] && ok "R7 fl: runtime on=1 beats route false -> 429" || no "R7 fl: $c"; tog fl reset=1 >/dev/null

c=$(chat dd); [ "$c" = 429 ] && ok "R8 dd: all peers dead, still 429 (no backend contacted)" || no "R8 dd: $c"

c=$(chat bd); [ "$c" = 200 ] && [ "$(st bd "d['on'], d['source'], d['status'], d.get('retry_after')")" = "(False, 'default', 429, None)" ] \
  && ok "R9 bd: unparsable values -> off, status 429, no Retry-After" || no "R9 bd: $c $(curl -s $(U bd)/_reject_all_status)"
grep -q "reject_all_status=abc is not an HTTP status" "$PREFIX/logs/error.log" && grep -q "reject_all_retry_after=-5" "$PREFIX/logs/error.log" \
  && ok "R9 bd: both bad values logged" || no "R9 bd: not logged"

c=$(chat bi); [ "$c" = 429 ] && [ -z "$(retry_after)" ] && ok "R9 bi: status 444 -> 429, retry_after=inf -> no Retry-After" || no "R9 bi: $c ra=$(retry_after)"
[ "$(st on "d['scope']")" = "this instance" ] && ok "R9 status says the override is per instance" || no "R9 scope: $(st on "d.get('scope')")"
c=$(chat ak 0 sk-bad); [ "$c" = 401 ] && ok "R10 ak: bad key -> 401 even though the route is closed" || no "R10 ak bad key: $c"
c=$(chat ak 0 sk-good); [ "$c" = 429 ] && ok "R10 ak: good key -> 429" || no "R10 ak good key: $c"

n=$(st on "d['rejected']"); r=$(curl -s "$(U on)/_429_status" | js "d['total'], d['by_reason'].get('reject_all', 0)")
[ "$n" -ge 3 ] 2>/dev/null && [ "$r" = "(0, 0)" ] && ok "R11 on: counted in /_reject_all_status ($n), not in /_429_status $r" || no "R11 counts: rejected=$n 429_status(total, reject_all)=$r"
tog on reset_counts=1 >/dev/null; [ "$(st on "d['rejected']")" = 0 ] && ok "R11 ?reset_counts=1 zeroes the count" || no "R11 reset_counts: $(st on "d['rejected']")"

c=$(curl -s -o /dev/null -w "%{http_code}" "$(U of)/_reject_all_toggle?on=1"); [ "$c" = 405 ] && ok "R12 GET toggle -> 405" || no "R12 GET toggle -> $c"
c=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$(U of)/_reject_all_toggle?on=1&reset=1"); [ "$c" = 400 ] && ok "R12 ?on=1&reset=1 -> 400" || no "R12 contradictory -> $c"
c=$(curl -s -o /dev/null -w "%{http_code}" -X POST "$(U of)/_reject_all_toggle?on=maybe"); [ "$c" = 400 ] && ok "R12 ?on=maybe -> 400" || no "R12 bad on -> $c"
[ "$(st of "d['source']")" = "default" ] && ok "R12 refused toggles changed nothing" || no "R12 refused toggle applied: $(st of "d['source']")"

tog of on=1 >/dev/null; "$OPENRESTY" -p "$PREFIX" -c "$PREFIX/nginx.conf" -s reload; sleep 3
c=$(chat of); [ "$c" = 429 ] && [ "$(st of "d['source']")" = "runtime" ] && ok "R13 override survives reload" || no "R13 after reload: $c"
tog of reset=1 >/dev/null

[ "$(curl -s "$(U on)/_route_opts" | js "[x['value'] for x in d['directives'] if x['key']=='reject_all'][0]")" = "True" ] \
  && ok "R14 /_route_opts lists reject_all=true" || no "R14 route_opts: $(curl -s "$(U on)/_route_opts" | head -c 300)"

echo
echo "================ reject_all: PASS=$P FAIL=$F ================"
[ "$F" = "0" ] && exit 0 || exit 1
