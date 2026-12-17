-- openresty/lua/tps.lua
-- TPS 输出 token 速率限流(池级 EWMA + 窗口 P20 + 半开探测)
-- 口径:completion_tokens / 请求总时长(含 prefill),流式与非流式一视同仁 —— 见 access.lua 的采样处。
-- 跨模块函数挂 M(dict_if_on/key_prefix/ewma_key/limit_for/record/allow_probe);
-- bucket_index/window_p20 仅内部用 → local。TPS_ENABLED / TPS_BUCKETS 是 config data 仍留 _G。

local M = {}

local util = require "util"

-- ══════════════════════════════════════════════════════════════════════
-- TPS 限流(输出 token 速率)辅助:与 TTFT 同构,差三处——P20 低尾 / ewma<=下限 / opt-in。
-- 独立 tps_stat dict,key 同样带 <route>[:<model>] 前缀,与 ttft_stat 互不干扰。
-- ══════════════════════════════════════════════════════════════════════
-- 总开关 + opt-in 检查:返回可用 tps dict handle,或 nil(=特性对本路由关 → 调用方短路)。
-- 关闭条件(任一):① _G.TPS_ENABLED=false;② 路由没配 tps_limit_tps(opt-in 闸门);
--   ③ tps_dict 未声明;④ 运行时热关 <route>:__off(/_tps_toggle 置上)。

function M.tps_dict_if_on(opts)
    if not _G.TPS_ENABLED then return nil end
    -- opt-in 闸门:两种声明方式**任一**都算开启 —— 静态下限 tps_limit_tps,或多指标表 tps_metrics。
    -- ⚠️ 这里必须认 tps_metrics:否则「只配 tps_metrics 不配 tps_limit_tps」会让整条 TPS 链路
    --    (采样/判定/AIMD)静默短路,指标表写了等于没写,而且不报错。
    -- ⚠️ 另注:2026-08-25 给 _G.TPS_LIMIT_TPS 设了全局默认 20 后,register_route 会把它填进每条
    --    路由 → 本行几乎恒为真、**实际不再是闸门**。真正能关掉本特性的只剩 _G.TPS_ENABLED=false、
    --    /_tps_toggle?on=0,或显式把 tps_limit_tps 设 false 并同时清掉全局默认。保留是兜底。
    if not (opts.tps_limit_tps or opts.tps_metrics) then return nil end
    local td = ngx.shared[opts.tps_dict]
    if not td then return nil end
    if td:get((opts.route_name or "?") .. ":__off") then return nil end
    return td
end

-- key 前缀:"<route>:" +(peers_by_model 时再加 "<model>:")。同 TTFT。
-- model 显式传(timer 逐 model,无 ngx.ctx)优先;不传(请求路径)回落 ngx.ctx.req_model。
-- 唯一构造点 —— do_route/assess_pool/step_one/fill_cc 都走它,避免手搓前缀分叉。
function M.tps_key_prefix(opts, model)
    local p = (opts.route_name or "?") .. ":"
    if opts.peers_by_model then
        local m = model
        if m == nil then m = ngx.ctx.req_model end
        p = p .. (m or "?") .. ":"
    end
    return p
end

-- EWMA key:`<route>[:<model>]:<range>:<metric>:ewma`,与 ttft_ewma_key 同构(range 恒 "all" 为预留段,
-- metric 按语义命名而非数组下标)。详见 ttft.lua 的注释。
function M.tps_ewma_key(opts, model, metric)
    return M.tps_key_prefix(opts, model) .. "all:" .. (metric or "p80") .. ":ewma"
end

-- 解析本请求该用的 TPS 下限(tokens/sec):override > tps_limit_by_model[model] > opts.tps_limit_tps。
-- model 显式传优先(timer 无 ngx.ctx),不传回落 ngx.ctx.req_model —— 与 tps_key_prefix 一致。
-- 在线 override(见 /_tps_limit)。注意它在链里**排在声明表之后**(见 ttft_metrics 的注释)。
function M.tps_override_for(opts, model)
    local m = model
    if m == nil then m = ngx.ctx.req_model end
    local td = ngx.shared[opts.tps_dict]
    if not td then return nil end
    if opts.peers_by_model then
        local mo = td:get((opts.route_name or "?") .. ":" .. (m or "") .. ":limit_override")
        if mo then return mo end
    end
    return td:get((opts.route_name or "?") .. ":limit_override")
end

-- 只看静态那一段(不查 override、不查声明表)。用途同 ttft_static_limit_for。
function M.tps_static_limit_for(opts, model)
    local m = model
    if m == nil then m = ngx.ctx.req_model end
    local bym = opts.tps_limit_by_model
    if bym and opts.peers_by_model then
        local v = bym[m or ""]
        if v then return v end
    end
    return opts.tps_limit_tps
end

-- (原 M.tps_limit_for 已删,理由同 ttft.lua 里 ttft_limit_for 的说明:
--  顺序与重排后的优先级链不符,且已无调用者。用 M.tps_metrics 取生效值。)

-- 本路由/模型生效的指标列表。与 ttft_metrics 同构(含优先级顺序与其中的取舍,见那边的注释),
-- 唯一差别是 **q 的方向**:OTPS 的 `p80` = 「80% 请求 OTPS ≥ threshold」→ 取分布的**低尾 P20** → q = 0.2。
-- (TTFT 的 `p80` = 「80% 请求 ≤ threshold」→ 取高尾 P80 → q = 0.8。)
-- 方向换算由写指标表的一方做,util.window_stat 只认「取第 q 分位」这一个原语。
-- q 写字面量 0.2,不写 1-0.8(= 0.19999999999999996)—— 纯卫生,实测不影响判定。
function M.tps_metrics(opts, model)
    local m = model
    if m == nil then m = ngx.ctx.req_model end
    if opts.tps_metrics then return opts.tps_metrics, "declared" end
    local ovr = M.tps_override_for(opts, m)
    if ovr then return { { metric = "p80", q = 0.2, threshold = ovr } }, "override" end
    return { { metric = "p80", q = 0.2, threshold = M.tps_static_limit_for(opts, m) } }, "static"
end

-- 同 ttft_override_effective:声明了指标表时 override 被压住。
-- 同 ttft_override_effective:从来源推导,不复制优先级判断。
function M.tps_override_effective(opts, model)
    local _, src = M.tps_metrics(opts, model)
    return src == "override"
end

-- 违约判定(access 的 TPS-429 与 timers 的 AIMD 共用)。方向与 TTFT 相反:EWMA **低于**下限才是过载。
-- ⚠️ strict 参数保留一个**既有的不对称**,不要"顺手统一":
--     access.lua 用 `<=`(strict=false,默认),timers.lua 的 AIMD 用 `<`(strict=true)。
--     两者本来就不同,统一会改变边界行为(ewma 恰等于阈值时)。
-- 返回的 has_threshold = 「本路由/模型到底有没有可判定的阈值」,供 timers 的 AIMD 当门用。
-- 由**这里**产出而不是让调用方另外解析一次:阈值来源现在有三层(override / 指标表 / 静态),
-- 调用方各自再解析一遍必然口径分叉 —— timers 以前就是拿 tps_limit_for(只看静态+override)当门,
-- 于是「只声明了 tps_metrics」的路由会 ta.hit=true 却整段 AIMD 被跳过。
-- mult scales the severity bar like in ttft_assess, inverted for the
-- low-is-bad direction: the comparison runs against mt.threshold / mult
-- (mult > 1 makes rejection harder = soft zone; session_prio's hard trip is
-- EWMA <= threshold / severe). has_threshold ignores mult (a threshold exists
-- either way). mult = nil equals mult = 1; existing call sites pass neither.
function M.tps_assess(opts, td, model, strict, mult)
    local ms = M.tps_metrics(opts, model)
    local first, has_thr
    for i, mt in ipairs(ms) do
        local ew = td:get(M.tps_ewma_key(opts, model, mt.metric))
        if i == 1 then first = ew end
        if mt.threshold then has_thr = true end
        local bar = mt.threshold and (mt.threshold / (mult or 1)) or nil
        if ew and bar
           and ((strict and ew < bar) or ((not strict) and ew <= bar)) then
            return { ewma = first, hit = true, has_threshold = true,
                     hit_ewma = ew, hit_limit = mt.threshold, hit_metric = mt.metric }
        end
    end
    return { ewma = first, hit = false, has_threshold = has_thr }
end

-- 样本(tokens/sec) → 直方图桶号(1..#buckets+1,最后一个是 overflow)。同 ttft_bucket_index。
local function tps_bucket_index(tps)
    local b = _G.TPS_BUCKETS
    for i = 1, #b do if tps <= b[i] then return i end end
    return #b + 1
end

-- 窗口统计量已抽到 util.window_stat(与 TTFT 共用),分位系数由 tps_metrics 给(OTPS 取低尾)。
-- ⚠️ _G.TPS_BUCKETS 在**调用点现读**,不快照进 opts —— 保持「改 _G 免 reload 立即生效」。

-- TPS 样本入账:与 ttft_record 同构(每窗口直方图 → lazy 折叠 P20 折进 EWMA;fd 锁去重;TTL 自愈)。
function M.tps_record(opts, td, sample_tps)
    local W   = opts.tps_window
    local win = math.floor(ngx.now() / W)
    local pre = M.tps_key_prefix(opts)
    local ttl = opts.tps_ttl
    local lastk = pre .. "ewin"
    local last = td:get(lastk)
    if not last then
        td:set(lastk, win, ttl)
    elseif win > last then
        local horizon = math.ceil(ttl / W)
        if win - last > horizon then last = win - horizon end
        local ms = M.tps_metrics(opts)
        for w = last, win - 1 do
            if td:add(pre .. "fd:" .. w, 1, ttl) then
                local a = opts.tps_ewma_alpha
                for _, mt in ipairs(ms) do
                    local v = util.window_stat(td, pre, w, _G.TPS_BUCKETS, mt.metric, mt.q)
                    if v then
                        local k   = M.tps_ewma_key(opts, nil, mt.metric)
                        local old = td:get(k)
                        td:set(k, old and (a * v + (1 - a) * old) or v, ttl)
                    end
                end
                for b = 1, #_G.TPS_BUCKETS + 1 do td:delete(pre .. "h:" .. w .. ":" .. b) end
                td:delete(pre .. "h:" .. w .. ":sum")   -- avg 累计器,与桶同期清理
                td:delete(pre .. "h:" .. w .. ":cnt")
            end
        end
        td:set(lastk, win, ttl)
    end
    td:incr(pre .. "h:" .. win .. ":" .. tps_bucket_index(sample_tps), 1, 0, ttl)
    td:incr(pre .. "h:" .. win .. ":sum", sample_tps, 0, ttl)   -- avg 指标用(带 init_ttl 防孤儿泄漏)
    td:incr(pre .. "h:" .. win .. ":cnt", 1, 0, ttl)
end

-- 半开探测:逐字复制 ttft_allow_probe(机制方向无关)。限流态下每窗口放行至多 N 个探测继续测 TPS。
function M.tps_allow_probe(opts)
    local td = ngx.shared[opts.tps_dict]
    if not td then return true end
    local win = math.floor(ngx.now() / opts.tps_probe_window)
    local key = M.tps_key_prefix(opts) .. "probe:" .. win
    local n = td:incr(key, 1, 0)
    if not n then return true end
    if n == 1 then td:expire(key, opts.tps_probe_window * 2) end
    return n <= opts.tps_probe_per_window
end

-- ══════════════════════════════════════════════════════════════════════
-- Usage capture (body_filter) + token parsing (log phase)
-- ══════════════════════════════════════════════════════════════════════
-- The rolling 2 KB tail is not enough to find usage on every API. Chat
-- Completions puts usage in the last chunk, but the Responses API puts it
-- inside the response.completed frame, and that frame then echoes the whole
-- output after it: measured on 300 production /v1/responses streams, usage sat
-- a median 15.4 KB before the end (max 83 KB), and only 2/300 were within 2 KB.
-- So capture the usage object itself as it streams past.
--
-- usage_feed runs once per body chunk. Only the new bytes plus a short overlap are scanned
-- (an anchor split across a chunk boundary is still found), so the cost stays
-- proportional to the response, not to the number of chunks times 2 KB.
-- Anchor: a raw `"usage"` key followed by `:{` (whitespace allowed). Inside a
-- JSON string the quotes are escaped (\"usage\"), so text the model wrote can't
-- match. A candidate is committed (st.usage / st.actual) only once its braces balance and
-- it actually holds a *_tokens count: the Responses API also echoes the request
-- tools, and a tool schema with a property named "usage" is a real JSON object
-- that must not displace the real usage. The last committed object wins (sglang
-- sends usage in choices[0] and at the top level; both carry the same counts).
local USAGE_CAP     = 1024   -- a usage object is ~300 bytes; anything longer is not one
local USAGE_OVERLAP = 24     -- > #'"actual_usage" :' so a split anchor is re-scanned whole

local function usage_balanced_end(s)
    local depth = 0
    local i = s:find("{", 1, true)
    while i do
        local ch = s:sub(i, i)
        if ch == "{" then depth = depth + 1
        else
            depth = depth - 1
            if depth == 0 then return i end
        end
        i = s:find("[{}]", i + 1)
    end
    return nil
end

local function usage_try_commit(st)
    local p = st.pending
    if not p then return end
    local e = usage_balanced_end(p)
    if e then
        local obj = p:sub(1, e)
        if obj:find('_tokens"%s*:%s*%d') then
            st[st.pending_kind] = obj
            -- Anthropic Messages puts input_tokens / cache_read_input_tokens in
            -- message_start and only output_tokens in the closing message_delta,
            -- so keep the last usage that reported an input count as well.
            if st.pending_kind == "usage"
               and (obj:find('"input_tokens"', 1, true) or obj:find('"prompt_tokens"', 1, true)) then
                st.usage_in = obj
            end
        end
        st.pending = nil
    elseif #p >= USAGE_CAP then
        st.pending = nil   -- never closed within the cap: not a usage object
    end
end

function M.usage_feed(st, t, nprev)
    -- t = previous tail .. this chunk (the caller builds it for the tail anyway);
    -- nprev = length of the previous tail, so t:sub(nprev + 1) is this chunk.
    -- Finish an open candidate first, so a later anchor in the same chunk can't
    -- replace a real usage object whose closing brace arrives in this chunk.
    if st.pending then
        st.pending = (st.pending .. t:sub(nprev + 1)):sub(1, USAGE_CAP)
        usage_try_commit(st)
    end
    -- Anchors: `"usage"` -> st.usage, `"actual_usage"` -> st.actual. Some
    -- sglang builds send actual_usage right after usage, with the engine's real
    -- prefix-cache count (usage carries the billed one). Both are found by
    -- searching for `usage"` and checking what precedes it.
    local i = nprev > USAGE_OVERLAP and (nprev - USAGE_OVERLAP + 1) or 1
    while true do
        local j = t:find('usage"', i, true)
        if not j then break end
        local start, kind
        if j > 1 and t:sub(j - 1, j - 1) == '"' then
            start, kind = j - 1, "usage"
        elseif j > 8 and t:sub(j - 8, j - 1) == '"actual_' then
            start, kind = j - 8, "actual"
        end
        if start and t:find('^%s*:%s*{', j + 6) then
            -- An anchor in the overlap was seen last chunk; starting from it
            -- again rebuilds the same bytes, so a repeat is harmless.
            st.pending, st.pending_kind = t:sub(start, start + USAGE_CAP - 1), kind
            usage_try_commit(st)
        end
        i = j + 6
    end
end

-- Last value of "<name>":<int> in s, or nil. The closing quote is part of the
-- key, so "output_tokens" does not match "output_tokens_details".
local function last_int(s, name)
    local v
    for n in s:gmatch('"' .. name .. '"%s*:%s*(%d+)') do v = tonumber(n) end
    return v
end
M.last_int = last_int

-- Output token count: completion_tokens (Chat Completions / Completions) or
-- output_tokens (Responses API). text is the captured usage object when there
-- is one, else the raw tail.
function M.parse_output_tokens(text)
    if type(text) ~= "string" then return nil end
    return last_int(text, "completion_tokens") or last_int(text, "output_tokens")
end

-- What the log phase should parse: the captured usage object(s), else the tail.
-- actual_usage goes AFTER usage, so the last-match parsers read its values when
-- it is present. That is what the tail parse always did: actual_usage follows
-- usage on the wire, and the scan from the last `"usage":{` ran on through it.
-- Keeping that order leaves session_prio's ptok/ctok (the engine's real
-- prefix-cache count, not the billed one) as before on Chat Completions.
-- Returns (text, captured). captured=true means text is only captured usage
-- objects: the input-bearing one first (when it differs from the last usage),
-- then the last usage, then actual_usage. Readers take the LAST match of each
-- field, so later objects win and earlier ones only fill fields they lack.
function M.usage_text(ctx)
    local st = ctx.tps_usage_st
    if not st or not (st.usage or st.actual) then return ctx.tps_tail, false end
    local parts = {}
    if st.usage_in and st.usage_in ~= st.usage then parts[#parts + 1] = st.usage_in end
    if st.usage then parts[#parts + 1] = st.usage end
    if st.actual then parts[#parts + 1] = st.actual end
    return table.concat(parts, ","), true
end

return M
