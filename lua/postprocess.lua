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
-- "off" (or "none", or an empty string) turns post-processing off for the route.
-- Global fallback: _G.POSTPROCESS_DEFAULT, same syntax (session_base.conf sets it
-- to "strip_actual_usage"). Unknown names are logged and skipped. Built-in handlers
-- (bottom of this file):
--   vllm_format        -- normalize vLLM's response quirks (includes dropping actual_usage)
--   strip_actual_usage -- drop the actual_usage some sglang builds add, at every placement
--                         they use: top level, inside each choice, and inside the "response"
--                         object of a Responses API stream event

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
    if type(spec) == "table" then
        local names, seen = {}, {}
        for _, n in ipairs(spec) do
            if type(n) == "string" and n ~= "" and not OFF[n] and not seen[n] then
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
local function resolve(opts)
    local names = parse_spec(opts and opts.postprocess)
    if names == nil then names = parse_spec(_G.POSTPROCESS_DEFAULT) end
    if not names or #names == 0 then return nil end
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
        if keep then
            local sctx = {}
            if h.header then
                local ok, err = pcall(h.header, sctx, opts)
                if not ok then
                    -- fail open: a broken handler must not break the response headers.
                    ngx.log(ngx.ERR, "postprocess header handler error: ", err)
                end
            end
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

-- strip_actual_usage: drop the "actual_usage" object some sglang builds add next to "usage" (a second
-- token count that clients and billing should not see). The bodylog still records it: post-processing
-- runs after bodylog has captured the frame, and the listener reads the field at every placement this
-- function strips (top level, inside choices[], and inside a Responses event's "response" object). Nothing else is touched. A plain substring test runs first, so a frame without the
-- field is not decoded at all -- but note which frames DO carry it: the frame with finish_reason, the
-- trailing usage frame, and, when the client asks for continuous_usage_stats, every content frame.
local function strip_actual_usage_json(payload)
    if not payload:find('"actual_usage"', 1, true) then return payload end
    local obj = cjson.decode(payload)
    if type(obj) ~= "table" then return payload end
    local changed = false
    if obj.actual_usage ~= nil then
        obj.actual_usage = nil
        changed = true
    end
    -- The field has two independent placements, so covering only the top level let it reach clients.
    -- Measured on a recent sglang build (2026-11): in a stream the frame carrying finish_reason holds
    -- the real usage AND actual_usage INSIDE choices[0] with nothing at the top level, and only the
    -- trailing "choices":[] frame puts them at the top level. On that build the top-level-only version
    -- matched the needle on the finish frame, paid for a decode, found nothing to remove and passed
    -- actual_usage straight through. A non-streaming response on the same build carries both at the top
    -- level only, so neither placement implies the other.
    local choices = obj.choices
    if type(choices) == "table" then
        for _, ch in ipairs(choices) do
            if type(ch) == "table" and ch.actual_usage ~= nil then
                ch.actual_usage = nil
                changed = true
            end
        end
    end
    -- Responses API stream: the usage-bearing events (response.completed, response.incomplete) wrap
    -- the whole response object, so actual_usage sits at obj.response.actual_usage. Measured on a
    -- production cluster (2026-12): every Responses stream that carried it had it there and nowhere
    -- else. A non-streaming Responses reply is the response object itself, covered by the top-level
    -- check above.
    local resp = obj.response
    if type(resp) == "table" and resp.actual_usage ~= nil then
        resp.actual_usage = nil
        changed = true
    end
    -- Re-encoding a payload nothing was removed from would rewrite it for no reason (key order, number
    -- formatting), so an unchanged body goes back byte-identical -- which is also where the needle
    -- matching inside some unrelated string lands.
    if not changed then return payload end
    return cjson.encode(obj) or payload              -- fail open on an encode error
end
M.strip_actual_usage_json = strip_actual_usage_json  -- exposed for unit tests

-- The needle assumes the key is written plainly. A backend that escaped it in the JSON (e.g.
-- "actual\u005fusage") would have the field passed through -- as with post-processing off.
M.register("strip_actual_usage", json_rewrite_handler(strip_actual_usage_json, '"actual_usage"'))

return M
