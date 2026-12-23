-- Run: resty test/utest_postprocess_strip_actual_usage.lua [lua/postprocess.lua]
local cjson = require "cjson.safe"
local pp = assert(loadfile(arg[1] or "lua/postprocess.lua"))()

-- Drive the handler through the real header/body phase entry points.
local function run(name, content_type, pieces, status)
    local ctx = {}
    local previous_ngx = _G.ngx
    _G.ngx = {
        ctx = ctx, status = status or 200,
        header = { content_type = content_type, content_length = 999 },
        arg = {}, ERR = "error", log = function() end,
    }
    local opts = { postprocess = name }
    _G.do_postprocess_header(opts)
    local out = {}
    for i, piece in ipairs(pieces) do
        ngx.arg[1], ngx.arg[2] = piece, i == #pieces
        _G.do_postprocess_body(opts)
        out[#out + 1] = ngx.arg[1]
    end
    local content_length = ngx.header.content_length
    _G.ngx = previous_ngx
    return table.concat(out), content_length
end

local function pieces_of(s, n)   -- split s into n roughly equal pieces
    local out, step = {}, math.max(1, math.floor(#s / n))
    local i = 1
    while i <= #s do out[#out + 1] = s:sub(i, i + step - 1); i = i + step end
    return out
end

local usage = '{"prompt_tokens":4096,"completion_tokens":128,"total_tokens":4224,'
           .. '"prompt_tokens_details":{"cached_tokens":2048,"cache_write_tokens":1792}}'
local actual = '{"prompt_tokens":4096,"completion_tokens":128,"total_tokens":4224,'
            .. '"prompt_tokens_details":{"cached_tokens":3072}}'

-- 1. Stream: content frames stay byte-identical; the final usage frame loses
--    actual_usage, keeps usage untouched and keeps "choices":[] an array.
local content = 'data: {"id":"c1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"hi"},"finish_reason":null}]}\n\n'
local final = 'data: {"id":"c1","object":"chat.completion.chunk","choices":[],"usage":' .. usage
           .. ',"actual_usage":' .. actual .. '}\n\n'
local stream = content .. final .. "data: [DONE]\n\n"
for _, n in ipairs({ 1, 3, 7, #stream }) do       -- whole, and split mid-line / per byte
    local out, cl = run("strip_actual_usage", "text/event-stream", pieces_of(stream, n))
    assert(cl == nil, "Content-Length must be dropped")
    assert(out:sub(1, #content) == content, "content frame changed (n=" .. n .. ")")
    assert(not out:find("actual_usage", 1, true), "actual_usage left (n=" .. n .. ")")
    assert(out:sub(-14) == "data: [DONE]\n\n", "terminator changed (n=" .. n .. ")")
    local last
    for json in out:gmatch("data: ({[^\n]*})\n") do last = json end   -- the last JSON frame
    assert(last)
    assert(last:find('"choices":[]', 1, true), "choices no longer an empty array: " .. last)
    local obj = assert(cjson.decode(last))
    assert(obj.usage.prompt_tokens_details.cached_tokens == 2048)
    assert(obj.usage.prompt_tokens_details.cache_write_tokens == 1792)
    assert(obj.usage.total_tokens == 4224 and obj.id == "c1")
end

-- 2. Non-stream JSON body, split across chunks.
local body = '{"id":"c2","object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":"ok"},"finish_reason":"stop"}],"usage":'
          .. usage .. ',"actual_usage":' .. actual .. '}'
local out, cl = run("strip_actual_usage", "application/json; charset=utf-8", pieces_of(body, 5))
assert(cl == nil)
local obj = assert(cjson.decode(out))
assert(obj.actual_usage == nil and obj.usage.prompt_tokens_details.cached_tokens == 2048)
assert(obj.choices[1].message.content == "ok")

-- 3. Nothing to strip: byte-identical, stream and JSON.
local plain = 'data: {"choices":[],"usage":' .. usage .. '}\n\n'
assert(run("strip_actual_usage", "text/event-stream", { plain }) == plain)
local plain_json = '{ "choices": [], "usage": ' .. usage .. ' }'
assert(run("strip_actual_usage", "application/json", { plain_json }) == plain_json)
-- the name inside a string value: its quotes are escaped there, so the substring test
-- does not match and the frame is not even decoded
local in_text = 'data: {"choices":[{"delta":{"content":"\\"actual_usage\\" is a field"}}]}\n'
assert(run("strip_actual_usage", "text/event-stream", { in_text }) == in_text)
-- nested actual_usage is not the top-level field: left alone
local nested = '{"choices":[],"usage":{"actual_usage":1}}'
assert(pp.strip_actual_usage_text(nested, false) == nested)

-- 4. Gates: non-2xx and other media types pass through untouched.
assert(run("strip_actual_usage", "application/json", { body }, 500) == body)
assert(run("strip_actual_usage", "text/plain", { body }) == body)
-- malformed JSON: fail open
local broken = 'data: {"actual_usage": \n'
assert(run("strip_actual_usage", "text/event-stream", { broken }) == broken)

-- 5. vllm_format drops it too, and keeps "choices":[] an array on the usage frame.
local v_out = run("vllm_format", "text/event-stream",
    { 'data: {"choices":[],"system_fingerprint":"fp","usage":' .. usage .. ',"actual_usage":' .. actual .. '}\n' })
assert(not v_out:find("actual_usage", 1, true) and not v_out:find("system_fingerprint", 1, true))
assert(v_out:find('"choices":[]', 1, true), "vllm_format turned choices into an object: " .. v_out)

-- 6. Each route gets only the handler it names.
-- resolve returns the ordered handler list; no route value and no global default = off.
local saved_default = _G.POSTPROCESS_DEFAULT
_G.POSTPROCESS_DEFAULT = nil
local r1 = pp.resolve({ postprocess = "strip_actual_usage" })
assert(#r1 == 1 and r1[1] == pp.handlers.strip_actual_usage)
local r2 = pp.resolve({ postprocess = "vllm_format" })
assert(#r2 == 1 and r2[1] == pp.handlers.vllm_format)
assert(pp.resolve({}) == nil)
_G.POSTPROCESS_DEFAULT = saved_default

-- ---------------------------------------------------------------------------
-- 7-10. THE PER-CHOICE PLACEMENT.
--
-- Cases 1-5 all put actual_usage at the top level. Measured on a recent sglang build (2026-11), that
-- is only true of the trailing "choices":[] frame: the frame carrying finish_reason holds the real
-- usage AND actual_usage INSIDE choices[0], with nothing at the top level. The top-level-only version
-- therefore matched the needle on that frame, decoded it, found obj.actual_usage nil, and returned the
-- payload with actual_usage still in it. The shapes below are transcribed from that measurement.

-- 7. The finish frame: actual_usage inside choices[0] must go; the per-choice usage must survive.
local finish_frame = 'data: {"id":"c3","object":"chat.completion.chunk","choices":[{"index":0,'
                  .. '"delta":{},"finish_reason":"length","matched_stop":null,"usage":' .. usage
                  .. ',"actual_usage":' .. actual .. '}]}\n\n'
for _, n in ipairs({ 1, 4, 11, #finish_frame }) do
    local o = run("strip_actual_usage", "text/event-stream", pieces_of(finish_frame, n))
    assert(not o:find("actual_usage", 1, true),
           "per-choice actual_usage survived (n=" .. n .. "): " .. o)
    local d = assert(cjson.decode(o:match("data: ({[^\n]*})")), "frame no longer valid JSON: " .. o)
    assert(d.choices[1].actual_usage == nil)
    assert(d.choices[1].usage.total_tokens == 4224, "per-choice usage was damaged")
    assert(d.choices[1].usage.prompt_tokens_details.cached_tokens == 2048)
    assert(d.choices[1].finish_reason == "length")
    -- This is the first re-encoded shape in the suite that contains an EMPTY JSON OBJECT. cjson's
    -- encode_empty_table_as_object defaults to true, so {} survives -- but that is an instance-level
    -- default of the same kind this file already overrides one line away for arrays, and if it were
    -- ever flipped, "delta":{} would become "delta":[] on the finish frame of every stream on these
    -- routes, breaking any client that reads chunk.choices[0].delta.content. Pinned like the
    -- "usage":null placeholder in case 8, for the same reason.
    assert(o:find('"delta":{}', 1, true), "delta is no longer an empty object (n=" .. n .. "): " .. o)
end

-- 8. A continuous_usage_stats stream puts usage + actual_usage at the TOP level of the content frames
--    while choices[0] still carries the "usage":null placeholder. The placeholder is deliberately left
--    alone (clients already see it and it carries no number), so assert it is still present AND still
--    null after the re-encode: an encoder that turned it into {} or dropped it would be a silent
--    contract change for every client reading those frames.
local mid_frame = 'data: {"id":"c4","object":"chat.completion.chunk","choices":[{"index":0,'
               .. '"delta":{"content":"hi"},"finish_reason":null,"usage":null}],"usage":' .. usage
               .. ',"actual_usage":' .. actual .. '}\n\n'
local mo = run("strip_actual_usage", "text/event-stream", { mid_frame })
assert(not mo:find("actual_usage", 1, true), "top-level actual_usage survived: " .. mo)
assert(mo:find('"usage":null', 1, true), "the choices[0] usage:null placeholder was lost: " .. mo)
local md = assert(cjson.decode(mo:match("data: ({[^\n]*})")))
assert(md.usage.total_tokens == 4224, "top-level usage was damaged")
assert(md.choices[1].delta.content == "hi")

-- 9. DIVISION OF LABOUR, pinned rather than assumed. vllm_format's actual_usage entry is a TOP-LEVEL
--    drop (case 5), so on the finish frame it leaves the per-choice copy in place. That is the current
--    behaviour and this case records it, so the two handlers' scopes cannot drift unnoticed: a route
--    that needs actual_usage gone on every frame shape names strip_actual_usage.
local vf = run("vllm_format", "text/event-stream", { finish_frame })
assert(vf:find("actual_usage", 1, true),
       "vllm_format now strips the per-choice copy -- update case 9 and the README if deliberate")
local vfd = assert(cjson.decode(vf:match("data: ({[^\n]*})")))
assert(vfd.choices[1].usage.total_tokens == 4224, "vllm_format damaged the per-choice usage")

-- 10. The whole measured stream, in order, split at every boundary: content frames with the null
--     placeholder, the finish frame, the trailing usage frame, [DONE].
local measured = 'data: {"id":"c5","choices":[{"index":0,"delta":{"content":"a"},"usage":null}]}\n\n'
             .. 'data: {"id":"c5","choices":[{"index":0,"delta":{"content":"b"},"usage":null}]}\n\n'
             .. finish_frame
             .. 'data: {"id":"c5","choices":[],"usage":' .. usage
             .. ',"actual_usage":' .. actual .. '}\n\n'
             .. "data: [DONE]\n\n"
for _, n in ipairs({ 1, 2, 5, 13, #measured }) do
    local o = run("strip_actual_usage", "text/event-stream", pieces_of(measured, n))
    assert(not o:find("actual_usage", 1, true),
           "actual_usage survived somewhere in the measured stream (n=" .. n .. ")")
    assert(o:sub(-14) == "data: [DONE]\n\n", "terminator changed (n=" .. n .. ")")
    local frames = 0
    for _ in o:gmatch("data: ") do frames = frames + 1 end
    assert(frames == 5, "frame count changed from 5 to " .. frames .. " (n=" .. n .. ")")
end

-- ---------------------------------------------------------------------------
-- 11-12. RESPONSES API.
--
-- A Responses stream reports usage only in the terminal event (response.completed, or
-- response.incomplete on a length cut), and that event wraps the whole response object: actual_usage
-- sits at obj.response.actual_usage, not at the top level and not in choices. Measured on a
-- production cluster (2026-12): 74 of 74 Responses streams carrying the field had it there.
local r_usage = '{"input_tokens":4096,"input_tokens_details":{"cached_tokens":2048},'
             .. '"output_tokens":128,"output_tokens_details":{"reasoning_tokens":0},"total_tokens":4224}'
local r_actual = '{"input_tokens":4096,"input_tokens_details":{"cached_tokens":3072},'
              .. '"output_tokens":128,"output_tokens_details":{"reasoning_tokens":0},"total_tokens":4224}'
local function r_terminal(kind, status)
    return 'event: ' .. kind .. '\n'
        .. 'data: {"type":"' .. kind .. '","sequence_number":7,"response":{"id":"resp_1","object":"response",'
        .. '"status":"' .. status .. '","output":[{"type":"message","role":"assistant","content":'
        .. '[{"type":"output_text","text":"hi"}]}],"usage":' .. r_usage .. ',"actual_usage":' .. r_actual .. '}}\n\n'
end
local r_head = 'event: response.created\n'
            .. 'data: {"type":"response.created","sequence_number":0,"response":{"id":"resp_1","object":"response","status":"in_progress","usage":null}}\n\n'
            .. 'event: response.output_text.delta\n'
            .. 'data: {"type":"response.output_text.delta","sequence_number":3,"delta":"\\"actual_usage\\" is a field"}\n\n'

-- 11. Both terminal events, split at every boundary: actual_usage gone, usage intact, the other
--     events and the event: lines byte-identical.
for _, term in ipairs({ { "response.completed", "completed" }, { "response.incomplete", "incomplete" } }) do
    local r_stream = r_head .. r_terminal(term[1], term[2])
    for _, n in ipairs({ 1, 3, 9, #r_stream }) do
        local o = run("strip_actual_usage", "text/event-stream", pieces_of(r_stream, n))
        assert(o:sub(1, #r_head) == r_head, term[1] .. ": earlier events changed (n=" .. n .. ")")
        assert(not o:find('"actual_usage":', 1, true),
               term[1] .. ": response.actual_usage survived (n=" .. n .. "): " .. o)
        assert(o:find("event: " .. term[1] .. "\n", 1, true), "event line lost (n=" .. n .. ")")
        local last
        for json in o:gmatch("data: ({[^\n]*})\n") do last = json end
        local d = assert(cjson.decode(last), "terminal frame no longer valid JSON: " .. tostring(last))
        assert(d.type == term[1] and d.response.status == term[2])
        assert(d.response.actual_usage == nil)
        assert(d.response.usage.input_tokens_details.cached_tokens == 2048, "response.usage damaged")
        assert(d.response.output[1].content[1].text == "hi", "response.output damaged")
    end
end

-- 12. Non-stream Responses reply: the response object is the body, so the field is top level.
local r_body = '{"id":"resp_2","object":"response","status":"completed","output":[],"usage":'
            .. r_usage .. ',"actual_usage":' .. r_actual .. '}'
local ro = assert(cjson.decode((run("strip_actual_usage", "application/json", pieces_of(r_body, 4)))))
assert(ro.actual_usage == nil and ro.usage.input_tokens_details.cached_tokens == 2048)
-- a "response" key that is not an object is left alone
local r_scalar = '{"type":"x","response":"actual_usage"}'
assert(pp.strip_actual_usage_text(r_scalar, false) == r_scalar)


-- ---------------------------------------------------------------------------
-- 13-17. TEXTUAL REMOVAL. strip_actual_usage is on by default, so it must not change anything but
-- the member it removes: no re-encode (cjson keeps 16 significant digits, escapes "/", reorders keys),
-- no buffering of non-stream JSON until eof, and no Content-Length change on media types it skips.

-- 13. Every other byte is the engine's: big integers, 17-digit floats, "/" and key order survive.
local faithful_in = '{"z":1,"id":"https://a/b","n":123456789012345678,"lp":-0.12345678901234567,'
                 .. '"usage":{"prompt_tokens":5},"actual_usage":{"prompt_tokens":5,"x":[1,{"y":"}"}]},"a":0.1}'
local faithful_out = '{"z":1,"id":"https://a/b","n":123456789012345678,"lp":-0.12345678901234567,'
                  .. '"usage":{"prompt_tokens":5},"a":0.1}'
assert(pp.strip_actual_usage_text(faithful_in, false) == faithful_out)
for _, n in ipairs({ 1, 2, 7, #faithful_in }) do
    local o = run("strip_actual_usage", "application/json", pieces_of(faithful_in, n))
    assert(o == faithful_out, "json n=" .. n .. ": " .. o)
    local so = run("strip_actual_usage", "text/event-stream", pieces_of("data: " .. faithful_in .. "\n\n", n))
    assert(so == "data: " .. faithful_out .. "\n\n", "sse n=" .. n .. ": " .. so)
end

-- 14. Separators: first, middle, last, only member; whitespace kept as the engine wrote it.
local sep_cases = {
    { '{"actual_usage":{"a":1},"b":2}', '{"b":2}' },
    { '{"a":1, "actual_usage":{"a":1}, "b":2}', '{"a":1, "b":2}' },
    { '{"a":1 , "actual_usage" : [1,2] }', '{"a":1 }' },
    { '{"actual_usage":null}', '{}' },
    { '{ "a": "x,\\"actual_usage\\":1" }', '{ "a": "x,\\"actual_usage\\":1" }' },   -- inside a string
    { '{"choices":[{"i":0,"actual_usage":{"p":1}},{"actual_usage":2}],"q":{"actual_usage":3}}',
      '{"choices":[{"i":0},{}],"q":{"actual_usage":3}}' },                            -- only the placements
    { '{"response":{"s":"c","actual_usage":{"p":1}},"r2":{"actual_usage":1}}',
      '{"response":{"s":"c"},"r2":{"actual_usage":1}}' },
    { '{"type":"message_start","message":{"id":"m","actual_usage":{"p":1},"usage":{"input_tokens":5}}}',
      '{"type":"message_start","message":{"id":"m","usage":{"input_tokens":5}}}' },  -- Anthropic
    { '{"message":{"content":[{"actual_usage":1}]}}', '{"message":{"content":[{"actual_usage":1}]}}' },
}
for _, c in ipairs(sep_cases) do
    assert(pp.strip_actual_usage_text(c[1], false) == c[2], c[1] .. " -> " .. pp.strip_actual_usage_text(c[1], false))
    for n = 1, #c[1] do                                     -- every split point, json and sse
        local o = run("strip_actual_usage", "application/json", { c[1]:sub(1, n), c[1]:sub(n + 1) })
        assert(o == c[2], "json split " .. n .. " of " .. c[1] .. ": " .. o)
        local line = "data: " .. c[1] .. "\n"
        local so = run("strip_actual_usage", "text/event-stream", { line:sub(1, n), line:sub(n + 1) })
        assert(so == "data: " .. c[2] .. "\n", "sse split " .. n .. ": " .. so)
    end
end

-- 15. Non-stream JSON streams: the reply goes out as it arrives, only a key-sized tail is held back.
do
    local ctx = {}
    local previous_ngx = _G.ngx
    _G.ngx = { ctx = ctx, status = 200, header = { content_type = "application/json", content_length = 9 },
               arg = {}, ERR = "error", log = function() end }
    local opts = { postprocess = "strip_actual_usage" }
    _G.do_postprocess_header(opts)
    local big = '{"choices":[{"message":{"content":"' .. string.rep("x", 100000) .. '"}}],'
    ngx.arg[1], ngx.arg[2] = big, false
    _G.do_postprocess_body(opts)
    assert(#ngx.arg[1] == #big - 1, "non-stream JSON held back: emitted " .. #ngx.arg[1] .. " of " .. #big)
    ngx.arg[1], ngx.arg[2] = '"actual_usage":{"p":1}}', true
    _G.do_postprocess_body(opts)
    assert(ngx.arg[1] == "}", ngx.arg[1])
    _G.ngx = previous_ngx
end

-- 16. Media types the handler skips keep their Content-Length (the stage is switched off).
local _, cl_plain = run("strip_actual_usage", "text/plain", { "hello" })
assert(cl_plain == 999, "text/plain lost Content-Length")
local _, cl_vllm = run("vllm_format", "image/png", { "x" })
assert(cl_vllm == 999, "vllm_format dropped Content-Length on a type it skips")
local _, cl_json = run("strip_actual_usage", "application/json", { "{}" })
assert(cl_json == nil, "JSON may change length: Content-Length must go")

-- 17. Randomised: documents with the member at the placements and elsewhere, every split point,
--     compared with the expected text built by hand alongside.
math.randomseed(42)
local function rnd_val(d)
    local r = math.random(1, d > 2 and 4 or 6)
    if r == 1 then return tostring(math.random(-1e6, 1e6)) end
    if r == 2 then return '"s,}{][\\"' .. math.random(1, 99) .. '"' end
    if r == 3 then return "true" end
    if r == 4 then return "-0.12345678901234567" end
    if r == 5 then return "[" .. rnd_val(d + 1) .. "," .. rnd_val(d + 1) .. "]" end
    return '{"k":' .. rnd_val(d + 1) .. ',"actual_usage":' .. rnd_val(d + 1) .. "}"   -- not a placement
end
for _ = 1, 300 do
    local members_in, members_out = {}, {}
    for m = 1, math.random(1, 5) do
        local v = rnd_val(1)
        members_in[#members_in + 1] = '"m' .. m .. '":' .. v
        members_out[#members_out + 1] = '"m' .. m .. '":' .. v
    end
    local au = '"actual_usage":' .. rnd_val(1)
    table.insert(members_in, math.random(1, #members_in + 1), au)
    local doc_in, doc_out = "{" .. table.concat(members_in, ",") .. "}", "{" .. table.concat(members_out, ",") .. "}"
    assert(pp.strip_actual_usage_text(doc_in, false) == doc_out, doc_in)
    local cut = math.random(1, #doc_in)
    assert(run("strip_actual_usage", "application/json", { doc_in:sub(1, cut), doc_in:sub(cut + 1) }) == doc_out)
    local line = "data: " .. doc_in .. "\n\n"
    local cut2 = math.random(1, #line)
    assert(run("strip_actual_usage", "text/event-stream", { line:sub(1, cut2), line:sub(cut2 + 1) })
           == "data: " .. doc_out .. "\n\n")
end

print("strip_actual_usage SSE and JSON rewrite: PASS")
