-- openresty/lua/postprocess.lua
-- Response post-processing: rewrite an upstream response before it reaches the
-- client. Motivating case: normalizing vLLM response-format quirks so clients
-- see a consistent shape regardless of which backend served the request.
--
-- The plumbing handles phase hooks, per-route selection, streaming vs buffered
-- responses, status gating, Content-Length, buffer caps, and fail-open behavior.
--
-- Entry points (called from router_locations.inc, which has no module handle, so
-- they hang on _G like bodylog_filter_chunk / do_emit_peer_header):
--   _G.do_postprocess_header(opts) -- header_filter phase, once per request
--   _G.do_postprocess_body(opts)   -- body_filter phase, once per output chunk
-- Both are no-ops unless a handler is selected for the route, so wiring them into
-- the conf changes nothing until a handler is registered AND a route opts in.
-- The body phase is driven entirely by state the header phase stashed on ngx.ctx;
-- if the header phase never ran (e.g. an internal error_page short-circuit), the
-- body phase finds no handler and passes the bytes through untouched -- fail-open.
--
-- A handler is a table registered by name via M.register(name, handler):
--   handler.buffered = true|false
--       false/nil -> streaming: handler.body is called per chunk (SSE-friendly,
--                    keeps proxy_buffering off intact).
--       true      -> accumulate the whole body and call handler.body once at eof
--                    (for non-stream JSON that must be parsed as a whole). Capped:
--                    see max_buffer.
--   handler.header(ctx, opts)
--       optional; runs in header_filter. Adjust ngx.header here.
--   handler.body(chunk, eof, ctx, opts) -> string | nil
--       streaming: return the replacement for this chunk ("" drops it); nil means
--                  "leave this chunk unchanged". A non-string, non-nil return is
--                  ignored (logged) and the chunk is left unchanged.
--       buffered:  called only at eof with the full body as `chunk`; return the
--                  rewritten body, or nil to emit the original.
--   handler.rewrites_length = true|false
--       set true when the rewrite changes the body length. The framework then
--       drops Content-Length in header_filter so nginx switches to chunked (a
--       stale Content-Length would truncate or hang the client). Buffered handlers
--       are treated as length-changing automatically.
--   handler.accept_status = function(status) -> bool
--       optional gate: return false to skip post-processing for that response
--       status (e.g. only touch 2xx). Absent = act on every status.
--   handler.max_buffer = <bytes>
--       buffered only; overrides M.DEFAULT_MAX_BUFFER. If the accumulated body
--       exceeds it, the framework gives up buffering, flushes what it has and
--       passes the rest through un-transformed (fail-open, logged).
--
-- Route opt: opts.postprocess names the handlers for that route -- one name, or a list
-- ("a,b" / "a b" / a Lua table), applied in order: each handler gets the previous
-- one's output. A route value REPLACES the global default, it is not merged with it;
-- "off" (or "none", or an empty string) turns post-processing off for the route, wherever
-- it appears in the list. A name listed twice runs once (the first time it is listed).
-- Global fallback: _G.POSTPROCESS_DEFAULT, same syntax (session_base.conf sets it
-- to "strip_actual_usage"). Unknown names are logged and skipped. Built-in handlers
-- (bottom of this file):
--   vllm_format        -- normalize vLLM's response quirks (includes dropping actual_usage)
--   strip_actual_usage -- drop the actual_usage some sglang builds add, at every placement
--                         they use: top level, inside each choice, and inside the "response"
--                         object of a Responses API stream event; also inside the "message"
--                         object of an Anthropic Messages message_start event

local M = {}

-- decode/encode return nil on error (no throw). A private instance, so the setting
-- below does not leak into other modules: decoded arrays keep an array marker and an
-- empty one re-encodes as [] -- by default cjson writes every empty table as {}, which
-- would turn the final usage chunk's "choices":[] into "choices":{} on a rewrite.
local cjson = require("cjson.safe").new()
cjson.decode_array_with_array_mt(true)
local json_null = (require "cjson").null

-- Cap on how much of a response may be accumulated in memory, so a large
-- (multi-MB) LLM response cannot OOM the router. Buffered handlers may override it.
M.DEFAULT_MAX_BUFFER = 8 * 1024 * 1024   -- 8 MiB

-- Global config knob, read lazily by resolve(): _G.POSTPROCESS_DEFAULT is the
-- fallback handler list used when a route sets no postprocess of its own.

-- Registry: name -> handler table. Guarded so a reload/re-require keeps entries.
M.handlers = M.handlers or {}

-- Register (or replace) a named handler. Called at module load for built-ins;
-- callers can add their own before the first request.
function M.register(name, handler)
    if type(name) ~= "string" or name == "" then
        error("postprocess.register: name must be a non-empty string", 2)
    end
    if type(handler) ~= "table" then
        error("postprocess.register: handler must be a table", 2)
    end
    M.handlers[name] = handler
    return handler
end

-- Parse a postprocess spec into an ordered list of handler names (duplicates dropped).
-- nil = the spec is absent; {} = explicitly off. Results are cached per spec string:
-- specs come from route conf and the global default, so there are only a handful.
local OFF = { off = true, none = true }
local parsed_cache = {}
local function parse_spec(spec)
    if spec == nil then return nil end
    -- false is off: a ModelRoute value "false" reaches the route conf as the Lua boolean false
    -- (autoconfig renders true/false/numbers bare), and so does an unquoted YAML off/no.
    if spec == false then return {} end
    if type(spec) == "table" then
        local names, seen = {}, {}
        for _, n in ipairs(spec) do
            if OFF[n] then return {} end                     -- "off" anywhere = off, as in a string
            if type(n) == "string" and n ~= "" and not seen[n] then
                seen[n] = true; names[#names + 1] = n
            end
        end
        return names
    end
    if type(spec) ~= "string" then return nil end
    local hit = parsed_cache[spec]
    if hit then return hit end
    local names, seen = {}, {}
    for n in spec:gmatch("[^,%s]+") do
        if OFF[n] then names, seen = {}, {}; break end   -- "off" anywhere = off
        if not seen[n] then seen[n] = true; names[#names + 1] = n end
    end
    parsed_cache[spec] = names
    return names
end
M.parse_spec = parse_spec   -- exposed for unit tests

-- Resolve which handlers apply to this request: the route opt wins, then the global
-- default. Returns an ordered list of handler tables, or nil when post-processing is off.
local warned = {}
local function handlers_of(names)
    local list = {}
    for _, n in ipairs(names) do
        local h = M.handlers[n]
        if h then
            list[#list + 1] = h
        elseif not warned[n] then
            warned[n] = true
            ngx.log(ngx.ERR, "postprocess: unknown handler '", n, "', skipped")
        end
    end
    return list
end

local function resolve(opts)
    local names = parse_spec(opts and opts.postprocess)
    local list
    if names ~= nil then
        if #names == 0 then return nil end           -- explicitly off
        list = handlers_of(names)
        -- A route list naming no known handler (a typo, or a handler only a newer image has) must not
        -- quietly switch off the default as well: fall back to it, as if the route had set nothing.
        if #list == 0 then names = nil end
    end
    if names == nil then
        local d = parse_spec(_G.POSTPROCESS_DEFAULT)
        if not d or #d == 0 then return nil end
        list = handlers_of(d)
    end
    if #list == 0 then return nil end
    return list
end
M.resolve = resolve   -- exposed for unit tests

-- header_filter phase: pick the handlers once and stash them on ngx.ctx so the body
-- phase does not re-resolve per chunk. Each handler that passes its status gate
-- becomes a stage with its OWN ctx table: handlers keep per-response state there
-- (e.g. a half line held back for the next chunk), and two stages must not share it.
-- The handler still sees ngx.ctx through ngx itself.
function _G.do_postprocess_header(opts)
    local list = resolve(opts)
    if not list then return end         -- off for this route -> no-op

    local stages, drop_length = {}, false
    for _, h in ipairs(list) do
        local keep = true
        -- Status gate: a handler may restrict itself (e.g. only rewrite 2xx bodies).
        if h.accept_status then
            local ok, k = pcall(h.accept_status, ngx.status)
            if not ok then
                ngx.log(ngx.ERR, "postprocess accept_status error: ", k)
                keep = false            -- fail open: skip a handler with a broken gate
            else
                keep = k and true or false
            end
        end
        local sctx = {}
        if keep then
            if h.header then
                local ok, ret = pcall(h.header, sctx, opts)
                if not ok then
                    -- fail open: a broken handler must not break the response headers.
                    ngx.log(ngx.ERR, "postprocess header handler error: ", ret)
                    keep = false
                elseif ret == false then
                    keep = false        -- the handler has nothing to do on this response
                end
            end
        end
        if keep then
            stages[#stages + 1] = { h = h, ctx = sctx }
            -- If the body length will change, drop Content-Length so nginx switches to
            -- chunked; a stale length truncates or hangs the client. Buffered handlers
            -- reconstruct the whole body, so treat them as length-changing.
            if h.rewrites_length or h.buffered then drop_length = true end
        end
    end
    if #stages == 0 then return end
    ngx.ctx.postprocess = stages
    ngx.ctx.postprocess_opts = opts
    if drop_length then ngx.header.content_length = nil end
end

-- One stage on one chunk: returns the chunk to hand to the next stage. Fail-open
-- everywhere: any handler error, bad return, or an over-cap body leaves that stage's
-- input flowing on unchanged.
local function run_stage(st, chunk, eof, opts)
    local h, sctx = st.h, st.ctx
    if h.buffered then
        -- Once we've given up on buffering (over cap), let the rest stream through.
        if sctx.overflow then return chunk end
        local buf = sctx.buf
        if not buf then buf = {}; sctx.buf = buf; sctx.size = 0 end
        if chunk and chunk ~= "" then
            buf[#buf + 1] = chunk
            sctx.size = sctx.size + #chunk
        end
        local cap = h.max_buffer or M.DEFAULT_MAX_BUFFER
        if sctx.size > cap then
            -- Too big to hold safely: flush everything buffered so far (including
            -- this chunk) and pass the remainder through un-transformed.
            ngx.log(ngx.ERR, "postprocess: buffered body over ", cap,
                    " bytes; passing through un-transformed")
            sctx.overflow = true
            sctx.buf = nil                     -- free
            return table.concat(buf)
        end
        if not eof then return "" end          -- suppress intermediate output
        local body = table.concat(buf)
        sctx.buf = nil
        local ok, out = pcall(h.body, body, true, sctx, opts)
        if ok and type(out) == "string" then return out end
        if not ok then
            ngx.log(ngx.ERR, "postprocess body handler error: ", out)
        elseif out ~= nil then
            ngx.log(ngx.ERR, "postprocess body handler returned ", type(out),
                    ", expected string|nil; emitting original")
        end
        return body                            -- fail open: emit the original body
    end

    -- Streaming: transform this chunk.
    local ok, out = pcall(h.body, chunk, eof, sctx, opts)
    if not ok then
        ngx.log(ngx.ERR, "postprocess body handler error: ", out)   -- fail open
        return chunk
    end
    if out == nil then return chunk end        -- nil = leave chunk unchanged
    if type(out) == "string" then return out end
    ngx.log(ngx.ERR, "postprocess body handler returned ", type(out),
            ", expected string|nil; leaving chunk unchanged")
    return chunk
end

-- body_filter phase: runs once per output chunk. Only active when the header phase
-- selected at least one stage. The chunk goes through the stages in order; an empty
-- chunk (a stage still buffering) still flows on, so later stages see every eof.
function _G.do_postprocess_body(opts)
    local stages = ngx.ctx.postprocess
    if not stages then return end       -- header phase selected nothing -> pass through
    local chunk, eof = ngx.arg[1], ngx.arg[2]
    for i = 1, #stages do
        chunk = run_stage(stages[i], chunk, eof, opts)
    end
    ngx.arg[1] = chunk
end

-- ---- handlers -----------------------------------------------------------
local vllm_top_null_fields = {
    "prompt_logprobs", "prompt_token_ids", "prompt_text", "metrics",
    "logprobs", "token_ids", -- retain the existing cleanup at the top level
}
local vllm_choice_null_fields = {
    "logprobs", "token_ids", "routed_experts",
    "prompt_token_ids", "prompt_text", -- retain the existing choice cleanup
}
local vllm_message_null_fields = { "refusal", "annotations", "audio", "function_call" }
local vllm_top_drop_fields = {
    "service_tier", "system_fingerprint", "kv_transfer_params", "ec_transfer_params",
    "actual_usage",   -- some sglang builds; see strip_actual_usage below
}

local function vllm_drop_null_fields(obj, fields)
    local changed = false
    for _, field in ipairs(fields) do
        if obj[field] == json_null then
            obj[field] = nil
            changed = true
        end
    end
    return changed
end

local function vllm_rename_reasoning(obj)
    if type(obj) ~= "table" or obj.reasoning == nil then return false end
    obj.reasoning_content = obj.reasoning
    obj.reasoning = nil
    return true
end

-- Apply the same field rules to a complete JSON response or one SSE chunk.
local function vllm_normalize(obj)
    if type(obj) ~= "table" or type(obj.choices) ~= "table" then
        return false
    end
    local changed = vllm_drop_null_fields(obj, vllm_top_null_fields)
    for _, field in ipairs(vllm_top_drop_fields) do
        if obj[field] ~= nil then
            obj[field] = nil
            changed = true
        end
    end
    local usage = obj.usage
    local details = type(usage) == "table" and usage.prompt_tokens_details
    if type(details) == "table" then
        if details.multimodal_tokens == json_null then
            details.multimodal_tokens = nil
            changed = true
        end
        if details.created_cache_tokens ~= nil then
            if details.cache_write_tokens == nil then
                details.cache_write_tokens = details.created_cache_tokens
            end
            details.created_cache_tokens = nil
            changed = true
        end
    end
    for _, ch in ipairs(obj.choices) do
        if type(ch) == "table" then
            if vllm_drop_null_fields(ch, vllm_choice_null_fields) then changed = true end
            if vllm_rename_reasoning(ch) then changed = true end
            if vllm_rename_reasoning(ch.delta) then changed = true end
            local message = ch.message
            if type(message) == "table" then
                if vllm_rename_reasoning(message) then changed = true end
                if vllm_drop_null_fields(message, vllm_message_null_fields) then
                    changed = true
                end
            end
            if ch.stop_reason ~= nil then
                ch.stop_reason = nil
                changed = true
            end
        end
    end
    return changed
end

local function vllm_rewrite_json(payload)
    local obj = cjson.decode(payload)
    if not vllm_normalize(obj) then return payload end
    local enc = cjson.encode(obj)
    return enc or payload                            -- fail open on an encode error
end

local byte = string.byte

-- %s in a Lua pattern: space, \t, \n, \v, \f, \r
local function is_space(b) return b == 32 or (b >= 9 and b <= 13) end

-- The payload of one SSE line: what follows "data:", without the whitespace around it; nil for
-- any other line. Same result as line:match("^data:%s*(.-)%s*\r?\n?$"), in one linear scan --
-- that pattern's lazy capture re-tries the rest of the line at every character, which made it
-- most of the handler's cost (~7 us of ~8 us on a 216-byte frame).
local function sse_payload(line)
    if byte(line, 1) ~= 100 or line:sub(1, 5) ~= "data:" then return nil end   -- 100 = "d"
    local s, e = 6, #line
    while s <= e and is_space(byte(line, s)) do s = s + 1 end
    while e >= s and is_space(byte(line, e)) do e = e - 1 end
    return line:sub(s, e)
end
M.sse_payload = sse_payload   -- exposed for unit tests

-- Rewrite one SSE data frame with rewrite_json. Leave unchanged frames byte-identical.
local function rewrite_sse_line(line, rewrite_json)
    local payload = sse_payload(line)
    if not payload or payload == "" or payload == "[DONE]" then
        return line                                  -- comment/heartbeat/terminator/non-data
    end
    local rewritten = rewrite_json(payload)
    if rewritten == payload then return line end
    local n, tail = #line, ""
    if byte(line, n) == 10 then tail = (n > 1 and byte(line, n - 1) == 13) and "\r\n" or "\n" end
    return "data: " .. rewritten .. tail
end

-- A handler that rewrites OpenAI-style responses one JSON document at a time:
-- each SSE data frame, or a whole non-stream JSON body (capped and buffered until
-- eof). rewrite_json(payload) -> payload' returns its input unchanged (the same
-- string) when there is nothing to do, so untouched frames stay byte-identical.
-- needle (optional): a plain substring every frame the handler would change contains. A stream
-- chunk without it is passed on without splitting it into lines -- except a line it ends in the
-- middle of, which is held back with the next chunk, since the needle may straddle the boundary.
local function json_rewrite_handler(rewrite_json, needle)
    return {
        buffered = false,
        rewrites_length = true,
        accept_status = function(status) return status >= 200 and status < 300 end,
        header = function(ctx, opts)
            local content_type = (ngx.header.content_type or ""):lower()
            ctx.pp_sse = content_type:find("text/event-stream", 1, true) ~= nil
            ctx.pp_json = not ctx.pp_sse and content_type:find("application/json", 1, true) ~= nil
            return ctx.pp_sse or ctx.pp_json   -- other media types: stage off, Content-Length kept
        end,
        body = function(chunk, eof, ctx, opts)
            if ctx.pp_json then
                if ctx.pp_json_overflow then return nil end
                local buf = ctx.pp_json_buf
                if not buf then
                    buf = {}
                    ctx.pp_json_buf = buf
                    ctx.pp_json_size = 0
                end
                if chunk and chunk ~= "" then
                    buf[#buf + 1] = chunk
                    ctx.pp_json_size = ctx.pp_json_size + #chunk
                end
                if ctx.pp_json_size > M.DEFAULT_MAX_BUFFER then
                    ngx.log(ngx.ERR, "postprocess: JSON body over ", M.DEFAULT_MAX_BUFFER,
                            " bytes; passing through un-transformed")
                    ctx.pp_json_overflow = true
                    ctx.pp_json_buf = nil
                    return table.concat(buf)
                end
                if not eof then return "" end
                ctx.pp_json_buf = nil
                return rewrite_json(table.concat(buf))
            end
            if not ctx.pp_sse then return nil end    -- other media types pass through
            local pending = (ctx.pp_leftover or "") .. (chunk or "")
            ctx.pp_leftover = nil
            if needle and not pending:find(needle, 1, true) then
                if eof or byte(pending, -1) == 10 then return pending end
                local last, p = 0, pending:find("\n", 1, true)
                while p do last = p; p = pending:find("\n", p + 1, true) end
                ctx.pp_leftover = pending:sub(last + 1)   -- the partial last line
                return pending:sub(1, last)
            end
            local out, pos = {}, 1
            while true do
                local nl = pending:find("\n", pos, true)
                if not nl then
                    local rest = pending:sub(pos)    -- incomplete trailing line
                    if eof then
                        out[#out + 1] = rewrite_sse_line(rest, rewrite_json)
                    else
                        ctx.pp_leftover = rest       -- stash; the next chunk completes it
                    end
                    break
                end
                out[#out + 1] = rewrite_sse_line(pending:sub(pos, nl), rewrite_json)
                pos = nl + 1
            end
            return table.concat(out)
        end,
    }
end

-- vllm_format: normalize vLLM's SSE frames and complete JSON responses.
M.register("vllm_format", json_rewrite_handler(vllm_rewrite_json))

-- strip_actual_usage: drop the "actual_usage" member some sglang builds add next to "usage" (a second
-- token count for the engine's own accounting, which clients and billing should not see). The bodylog
-- still records it: post-processing runs after bodylog has captured the frame.
--
-- It is removed TEXTUALLY: the member (and one separating comma) is cut out and every other byte goes
-- out exactly as the engine sent it. A decode/re-encode would not be faithful -- cjson keeps at most
-- 16 significant digits (big integers become 1.2e+17), escapes "/" as "\/" and reorders keys -- and
-- since this handler is on by default, that would change the numbers every client sees.
--
-- Only these placements are removed (a member of that name anywhere else is left alone):
--   * the top level of the document                         (chat frames, non-stream replies)
--   * each element of the top-level "choices" array         (the sglang finish frame)
--   * the top-level "response" object                       (Responses API terminal events)
--   * the top-level "message" object                        (Anthropic Messages message_start; no
--                                                            engine we run puts it there today, this
--                                                            keeps the field out if one starts to)
--
-- The scanner is streaming. It holds back only what it cannot decide yet: a separating comma and the
-- following key (until the key is complete), and the member being dropped (until it ends, so a
-- document cut off inside that member is emitted unchanged). Everything else is emitted as it
-- arrives, so a non-stream JSON reply is no longer buffered until eof. On malformed input other than
-- that, the output may differ in separators (e.g. a trailing comma before "}" is dropped).
--
-- Known limits: a key written with escapes ("actual\u005fusage") is not matched; an SSE document
-- spread over several "data:" lines is never complete on one line and passes through (no engine
-- sends that); an SSE line longer than M.SSE_HOLD_MAX (1 MiB) is passed through unscanned, so a
-- Responses terminal event that large would keep the field -- a WARN is logged when that happens.
local AU_KEY = '"actual_usage"'
local find, sub, concat = string.find, string.sub, table.concat

local function au_new()
    return { stack = {}, in_str = false, esc = false, expect = false, curkey = nil,
             pc = nil,       -- held separator: { "," , whitespace... }
             key = nil,      -- held key being read at a member start
             drop = nil,     -- { depth = d, buf = {...} } while dropping a member
             done = false,   -- json mode: the document is closed, the rest passes through
             started = false }
end

-- Is a member of the object on top of `stack` at one of the placements above?
local function au_target(stack)
    local n = #stack
    if n == 1 then return true end
    if n == 2 then return stack[2].key == "response" or stack[2].key == "message" end
    if n == 3 then return stack[2].key == "choices" and not stack[2].obj and stack[3].obj end
    return false
end

-- Feed s to the scanner. Emitted pieces are appended to out. sse=true: s is one complete SSE line
-- (several documents per stream, each on its own line); sse=false: s is part of one JSON body.
local function au_feed(st, s, out, sse)
    local stack, n, i, rs = st.stack, #s, 1, 1
    -- the current sink for plain bytes: the drop buffer while dropping, else out
    local function sink() return st.drop and st.drop.buf or out end
    local function flush(to) if to > rs - 1 then local t = sink(); t[#t + 1] = sub(s, rs, to) end end
    while i <= n do
        if st.done then break end
        if st.in_str and st.esc then                      -- the byte a chunk-final backslash escaped
            st.esc = false
            i = i + 1
        elseif st.in_str then
            local j = find(s, '["\\]', i)
            if not j then i = n + 1; break end            -- string goes on in the next chunk
            if byte(s, j) == 92 then                       -- backslash: skip the escaped byte
                if j == n then st.esc = true; i = n + 1 else i = j + 2 end
            else                                          -- closing quote
                st.in_str = false
                i = j + 1
                if st.key then                            -- a member key is complete
                    st.key[#st.key + 1] = sub(s, rs, j)
                    rs = i
                    local k = concat(st.key)
                    st.key = nil
                    local top = stack[#stack]
                    if k == AU_KEY and au_target(stack) then
                        st.drop = { depth = #stack, buf = { k } }  -- pc stays held for the next member
                    else
                        if st.pc then out[#out + 1] = concat(st.pc); st.pc = nil end
                        out[#out + 1] = k
                        top.emitted = top.emitted + 1
                        st.curkey = sub(k, 2, -2)
                    end
                end
            end
        else
            local b = byte(s, i)
            local depth = #stack
            if depth == 0 then
                if b == 123 and (sse or not st.started) then       -- "{" opens a document
                    st.started = true
                    stack[1] = { obj = true, emitted = 0 }
                    st.expect, st.curkey = true, nil
                elseif not sse and not is_space(b) and not st.started then
                    st.done = true                        -- not an object: pass through
                end
                i = i + 1
                if sse and #stack == 0 then i = find(s, "{", i, true) or n + 1 end  -- skip to a document
            elseif st.expect and is_space(b) then
                if st.skipws then                         -- after a dropped member's comma: drop it too
                    flush(i - 1); rs = i + 1
                elseif st.pc then flush(i - 1); st.pc[#st.pc + 1] = sub(s, i, i); rs = i + 1 end
                i = i + 1
            elseif st.expect and b == 34 then             -- a member key starts
                flush(i - 1)
                st.key = { }
                st.skipws = false
                rs = i
                st.in_str, st.expect = true, false
                i = i + 1
            elseif b == 34 then
                st.in_str = true
                i = i + 1
            elseif b == 123 or b == 91 then               -- { [
                local parent = stack[depth]
                stack[depth + 1] = { obj = (b == 123), emitted = 0,
                                     key = parent.obj and st.curkey or nil }
                st.curkey = nil
                st.expect = (b == 123) and not st.drop    -- no member logic inside a dropped value
                i = i + 1
            elseif b == 125 or b == 93 then               -- } ]
                if st.drop and st.drop.depth == depth then          -- the dropped member was last
                    flush(i - 1); st.drop = nil; rs = i
                end
                if not st.drop then st.pc, st.skipws = nil, false end   -- its held separator goes too
                stack[depth] = nil
                st.expect, st.curkey = false, nil
                i = i + 1
                if depth == 1 and not sse then st.done = true end
            elseif b == 44 then                           -- ,
                local top = stack[depth]
                if st.drop and st.drop.depth == depth then          -- end of the dropped member
                    flush(i - 1); st.drop = nil; rs = i + 1         -- discard it and this comma
                    st.expect, st.skipws = true, true
                elseif st.drop then
                    -- a comma inside the dropped value: part of what is dropped
                elseif top.obj then
                    flush(i - 1); st.pc = { "," }; rs = i + 1        -- hold until the next key
                    st.expect = true
                end
                st.curkey = nil
                i = i + 1
            else
                -- Nothing to decide until the next structural byte: jump there. Inside an array a
                -- comma separates elements, not members, so it is skipped too (number arrays such as
                -- embeddings are mostly commas).
                local j = find(s, stack[depth].obj and '[{}%[%]",]' or '[{}%[%]"]', i + 1)
                i = j or n + 1
            end
        end
    end
    if rs <= n then
        local t
        if st.key then t = st.key elseif st.done then t = out else t = sink() end
        t[#t + 1] = sub(s, rs)
    end
end

-- Whatever is still held, emitted verbatim (malformed or truncated input: fail open).
local function au_flush_held(st, out)
    if st.pc then out[#out + 1] = concat(st.pc); st.pc = nil end
    if st.key then out[#out + 1] = concat(st.key); st.key = nil end
    if st.drop then out[#out + 1] = concat(st.drop.buf); st.drop = nil end
end

-- One complete text (an SSE line, or a whole JSON body) -> the text without the member.
-- Unchanged input comes back as the same string; a document left open (malformed) comes back unchanged.
local function strip_actual_usage_text(text, sse)
    if not find(text, AU_KEY, 1, true) then return text end
    local st, out = au_new(), {}
    au_feed(st, text, out, sse)
    if #st.stack > 0 or st.in_str or st.key or st.drop then return text end
    au_flush_held(st, out)
    return concat(out)
end
M.strip_actual_usage_text = strip_actual_usage_text  -- exposed for unit tests

-- SSE: whole lines only (a partial last line waits for the next chunk). A line without the key is
-- passed on as is; a chunk without it is not even split into lines.
-- The partial line held back is capped: a line longer than SSE_HOLD_MAX (a stream with no "\n" line
-- ends, or a runaway frame) is emitted as received and the rest of that line passes through
-- unscanned, so streaming never stalls and memory stays bounded. 1 MiB is far above a real frame,
-- including a Responses terminal event that carries the whole response.
M.SSE_HOLD_MAX = 1024 * 1024   -- read at run time, so tests can lower it

local function sse_lines(ctx, pending, eof)
    local out = {}
    if ctx.skip then                                    -- inside an over-long line: up to its newline
        local nl = find(pending, "\n", 1, true)
        if not nl then return pending end
        ctx.skip = nil
        out[1] = sub(pending, 1, nl)
        pending = sub(pending, nl + 1)
    end
    if not find(pending, AU_KEY, 1, true) then
        if eof or pending == "" or byte(pending, -1) == 10 then out[#out + 1] = pending
        else
            local last, p = 0, find(pending, "\n", 1, true)
            while p do last = p; p = find(pending, "\n", p + 1, true) end
            ctx.left = sub(pending, last + 1)
            out[#out + 1] = sub(pending, 1, last)
        end
    else
        local pos = 1
        while true do
            local nl = find(pending, "\n", pos, true)
            if not nl then
                local rest = sub(pending, pos)
                if eof then out[#out + 1] = strip_actual_usage_text(rest, true)
                else ctx.left = rest end
                break
            end
            out[#out + 1] = strip_actual_usage_text(sub(pending, pos, nl), true)
            pos = nl + 1
        end
    end
    if ctx.left and #ctx.left > M.SSE_HOLD_MAX then
        ngx.log(ngx.WARN, "postprocess strip_actual_usage: SSE line over ", M.SSE_HOLD_MAX,
                " bytes without a newline; passing it through unscanned")
        out[#out + 1] = ctx.left
        ctx.left, ctx.skip = nil, true
    end
    return concat(out)
end

local function sse_body(ctx, chunk, eof)
    if ctx.failed then return nil end
    local pending = (ctx.left or "") .. (chunk or "")
    ctx.left = nil
    local ok, out = pcall(sse_lines, ctx, pending, eof)
    if ok then return out end
    -- If the scan ever throws, the held line and this chunk go out as received and the rest of the
    -- stream passes through untouched (run_stage alone would drop the held bytes).
    ngx.log(ngx.ERR, "postprocess strip_actual_usage: SSE scan error, passing through: ", out)
    ctx.left, ctx.skip, ctx.failed = nil, nil, true
    return pending
end

M.register("strip_actual_usage", {
    buffered = false,
    rewrites_length = true,
    accept_status = function(status) return status >= 200 and status < 300 end,
    header = function(ctx)
        local ct = (ngx.header.content_type or ""):lower()
        ctx.sse = find(ct, "text/event-stream", 1, true) ~= nil
        ctx.json = not ctx.sse and find(ct, "application/json", 1, true) ~= nil
        return ctx.sse or ctx.json          -- other media types: stage off, Content-Length kept
    end,
    body = function(chunk, eof, ctx)
        if ctx.json then
            local st = ctx.au
            if not st then st = au_new(); ctx.au = st end
            if st.done and not st.failed then
                -- the document is closed or was never an object: pass through, but still hand
                -- back anything an earlier chunk left held
                if not (st.pc or st.key or st.drop) then return nil end
            end
            local out = {}
            if st.failed then return nil end
            if chunk and chunk ~= "" and not st.done then
                -- what earlier chunks left held, in emission order -- needed only if the scan below throws
                local before = {}
                au_flush_held({ pc = st.pc, key = st.key, drop = st.drop }, before)
                local ok, err = pcall(au_feed, st, chunk, out, false)
                if not ok then
                    -- Unreachable as far as anyone can tell, but if the scanner ever throws mid-body its
                    -- state is no longer trustworthy: drop whatever this chunk produced, emit what earlier
                    -- chunks held plus this chunk as received, and pass the rest of the body through.
                    ngx.log(ngx.ERR, "postprocess strip_actual_usage: scanner error, passing through: ", err)
                    before[#before + 1] = chunk
                    st.pc, st.key, st.drop = nil, nil, nil
                    st.failed, st.done = true, true
                    return concat(before)
                end
            elseif chunk and chunk ~= "" then
                out[#out + 1] = chunk
            end
            if eof or st.done then au_flush_held(st, out) end
            return concat(out)
        end
        return sse_body(ctx, chunk, eof)
    end,
})

return M
