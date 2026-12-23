-- Run: resty test/utest_postprocess_chain.lua [lua/postprocess.lua]
-- The postprocess handler list: spec parsing, the global default and its per-route override/off,
-- order of application, per-stage state, status gates, buffered stages and fail-open.
local pp = assert(loadfile(arg[1] or "lua/postprocess.lua"))()

local logged = {}
local function run(opts, content_type, pieces, status)
    local ctx = {}
    local previous_ngx = _G.ngx
    _G.ngx = {
        ctx = ctx, status = status or 200,
        header = { content_type = content_type, content_length = 999 },
        arg = {}, ERR = "error", log = function(_, ...) logged[#logged + 1] = table.concat({ ... }) end,
    }
    _G.do_postprocess_header(opts)
    local out = {}
    for i, piece in ipairs(pieces) do
        ngx.arg[1], ngx.arg[2] = piece, i == #pieces
        _G.do_postprocess_body(opts)
        out[#out + 1] = ngx.arg[1]
    end
    local cl, stages = ngx.header.content_length, ctx.postprocess
    _G.ngx = previous_ngx
    return table.concat(out), cl, stages
end

-- Toy streaming handlers: each wraps every non-empty chunk, so the order is visible in the output.
-- "t_state" keeps a per-response counter in its ctx, to prove stages do not share state.
pp.register("t_a", { body = function(c) if c == "" then return nil end return "a(" .. c .. ")" end })
pp.register("t_b", { body = function(c) if c == "" then return nil end return "b(" .. c .. ")" end })
pp.register("t_state", { body = function(c, eof, ctx)
    ctx.n = (ctx.n or 0) + 1
    if c == "" then return nil end
    return c .. "#" .. ctx.n
end })
pp.register("t_only2xx", { rewrites_length = true, accept_status = function(s) return s < 300 end,
    body = function(c) return c and c:upper() end })
pp.register("t_buf", { buffered = true, body = function(body) return "[" .. body .. "]" end })
pp.register("t_boom", { body = function() error("boom") end })

-- 1. Spec parsing: single, comma, space, table; duplicates dropped; off/none/"" = off; nil = absent.
local function names(spec) local t = pp.parse_spec(spec); return t and table.concat(t, "|") end
assert(names("t_a") == "t_a")
assert(names("t_a,t_b") == "t_a|t_b")
assert(names(" t_a ,  t_b t_a ") == "t_a|t_b")
assert(names({ "t_b", "t_a", "t_b" }) == "t_b|t_a")
assert(names("off") == "" and names("none") == "" and names("") == "" and names("t_a,off") == "")
assert(names({ "t_a", "off" }) == "" and names({ "none" }) == "", "off in a table must match off in a string")
assert(pp.parse_spec(nil) == nil)

-- 2. Order: the list is applied left to right, each handler on the previous one's output.
_G.POSTPROCESS_DEFAULT = nil
assert(run({ postprocess = "t_a,t_b" }, "text/plain", { "x" }) == "b(a(x))")
assert(run({ postprocess = "t_b,t_a" }, "text/plain", { "x" }) == "a(b(x))")

-- 3. Global default applies when the route sets nothing; a route value replaces it (not merged);
--    "off" turns it off for that route.
_G.POSTPROCESS_DEFAULT = "t_a"
assert(run({}, "text/plain", { "x" }) == "a(x)")
assert(run(nil, "text/plain", { "x" }) == "a(x)")
assert(run({ postprocess = "t_b" }, "text/plain", { "x" }) == "b(x)")
assert(run({ postprocess = "off" }, "text/plain", { "x" }) == "x")
local _, cl_off, st_off = run({ postprocess = "off" }, "text/plain", { "x" })
assert(cl_off == 999 and st_off == nil, "off must leave headers alone")
_G.POSTPROCESS_DEFAULT = "t_a, t_b"
assert(run({}, "text/plain", { "x" }) == "b(a(x))")
_G.POSTPROCESS_DEFAULT = nil

-- 4. A stage keeps its state across chunks, and two stages never share it: t_state and t_state2
--    write the same ctx field, so a shared ctx would show 1,2 / 3,4 instead of 1,1 / 2,2.
pp.register("t_state2", { body = function(c, eof, ctx)
    ctx.n = (ctx.n or 0) + 1
    if c == "" then return nil end
    return c .. "@" .. ctx.n
end })
assert(run({ postprocess = { "t_state" } }, "text/plain", { "x", "y" }) == "x#1y#2")
assert(run({ postprocess = "t_state,t_state2" }, "text/plain", { "x", "y" }) == "x#1@1y#2@2")

-- 5. Status gates are per handler: a gated-out handler is skipped, the rest still run, and
--    Content-Length is only dropped when a stage that rewrites length is active.
local out5, cl5 = run({ postprocess = "t_a,t_only2xx" }, "text/plain", { "x" }, 500)
assert(out5 == "a(x)" and cl5 == 999)
local out5b, cl5b = run({ postprocess = "t_a,t_only2xx" }, "text/plain", { "x" }, 200)
assert(out5b == "A(X)" and cl5b == nil)

-- 6. A buffered stage holds output until eof; the stages after it see empty chunks then the whole body.
local out6, cl6 = run({ postprocess = "t_buf,t_a" }, "text/plain", { "x", "y", "z" })
assert(out6 == "a([xyz])", out6)
assert(cl6 == nil, "a buffered stage changes the length")
assert(run({ postprocess = "t_a,t_buf" }, "text/plain", { "x", "y" }) == "[a(x)a(y)]")

-- 7. Fail-open: a throwing stage passes its input on; unknown names are logged and skipped.
logged = {}
assert(run({ postprocess = "t_a,t_boom,t_b" }, "text/plain", { "x" }) == "b(a(x))")
assert(run({ postprocess = "nope,t_a" }, "text/plain", { "x" }) == "a(x)")
local saw_unknown = false
for _, l in ipairs(logged) do if l:find("unknown handler 'nope'", 1, true) then saw_unknown = true end end
assert(saw_unknown, "unknown handler not logged")
assert(run({ postprocess = "nope" }, "text/plain", { "x" }) == "x")

-- 8. Real handlers chained: vllm_format then strip_actual_usage on an SSE stream split mid-line.
local frame = 'data: {"choices":[{"index":0,"delta":{"reasoning":"r"},"finish_reason":"stop","actual_usage":{"prompt_tokens":1}}],'
           .. '"system_fingerprint":"fp","usage":{"prompt_tokens":1,"completion_tokens":1,"total_tokens":2},'
           .. '"actual_usage":{"prompt_tokens":1}}\n\ndata: [DONE]\n\n'
for _, cut in ipairs({ 10, 40, 90 }) do
    local out = run({ postprocess = "vllm_format,strip_actual_usage" }, "text/event-stream",
        { frame:sub(1, cut), frame:sub(cut + 1) })
    assert(not out:find("actual_usage", 1, true), "actual_usage left: " .. out)
    assert(not out:find("system_fingerprint", 1, true) and out:find('"reasoning_content":"r"', 1, true))
    assert(out:sub(-14) == "data: [DONE]\n\n")
end

-- 9. The default this image ships with (session_base.conf) strips a Responses terminal event.
_G.POSTPROCESS_DEFAULT = "strip_actual_usage"
local ev = 'event: response.completed\ndata: {"type":"response.completed","response":{"status":"completed",'
        .. '"usage":{"input_tokens":3,"output_tokens":2},"actual_usage":{"input_tokens":3}}}\n\n'
local out9 = run({}, "text/event-stream", { ev })
assert(not out9:find("actual_usage", 1, true) and out9:find('"input_tokens":3', 1, true), out9)
assert(run({ postprocess = "off" }, "text/event-stream", { ev }) == ev)
_G.POSTPROCESS_DEFAULT = nil

-- 10. false is off (a ModelRoute "false" arrives as the Lua boolean), also with a default set.
_G.POSTPROCESS_DEFAULT = "t_a"
assert(pp.parse_spec(false) and #pp.parse_spec(false) == 0)
assert(run({ postprocess = false }, "text/plain", { "x" }) == "x", "postprocess=false must be off")

-- 11. A route list naming no known handler falls back to the default instead of switching it off;
--     a list with at least one known handler is used as written.
logged = {}
assert(run({ postprocess = "t_typo" }, "text/plain", { "x" }) == "a(x)", "all-unknown list must fall back to the default")
assert(run({ postprocess = "t_typo,t_b" }, "text/plain", { "x" }) == "b(x)")
_G.POSTPROCESS_DEFAULT = nil
assert(run({ postprocess = "t_typo" }, "text/plain", { "x" }) == "x")

-- 12. SSE: a line with no newline is held only up to SSE_HOLD_MAX; past that it goes out as received
--     and the rest of the line passes through, and the next line is scanned again.
local saved_max = pp.SSE_HOLD_MAX
pp.SSE_HOLD_MAX = 64
local long = "data: " .. string.rep("z", 200)
local ev = 'data: {"usage":{"p":1},"actual_usage":{"p":1}}\n\n'
local pieces, emitted_before_newline = {}, 0
local ctx12 = {}
do
    local previous_ngx = _G.ngx
    _G.ngx = { ctx = ctx12, status = 200, header = { content_type = "text/event-stream", content_length = 1 },
               arg = {}, ERR = "error", WARN = "warn", log = function() end }
    local opts = { postprocess = "strip_actual_usage" }
    _G.do_postprocess_header(opts)
    local out = {}
    local stream = { long:sub(1, 100), long:sub(101), "tail-of-line\n", ev }
    for i, p in ipairs(stream) do
        ngx.arg[1], ngx.arg[2] = p, i == #stream
        _G.do_postprocess_body(opts)
        out[#out + 1] = ngx.arg[1]
        if i == 2 then emitted_before_newline = #table.concat(out) end
    end
    _G.ngx = previous_ngx
    local all = table.concat(out)
    assert(emitted_before_newline >= #long, "over-long line was held: " .. emitted_before_newline)
    assert(all == long .. "tail-of-line\n" .. 'data: {"usage":{"p":1}}\n\n', all)
end

-- 13. SSE: if the scan throws, the held partial line and the chunk go out as received, then pass-through.
pp.SSE_HOLD_MAX = "not a number"          -- makes the size check throw inside the protected scan
local half1, half2 = 'data: {"actual_usage":', '{"p":1}}\n\n'
local o13 = run({ postprocess = "strip_actual_usage" }, "text/event-stream", { half1, half2, "data: x\n\n" })
assert(o13 == half1 .. half2 .. "data: x\n\n", "held bytes lost on a scan error: " .. o13)
pp.SSE_HOLD_MAX = saved_max

print("utest_postprocess_chain: all passed")
