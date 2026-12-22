-- resty unit tests: tps.usage_feed / parse_output_tokens / usage_text, plus
-- session_prio.parse_usage on the captured object.
-- Run: from the repo root, `resty -I lua test/utest_usage_capture.lua`
-- Each body is fed in chunks of several sizes (1 byte up to the whole body),
-- the same way bodylog_filter_chunk does, so anchors split across chunk
-- boundaries are covered.
local tps = assert(loadfile("lua/tps.lua"))()
local sp  = assert(loadfile("lua/session_prio.lua"))()

local pass, fail = 0, 0
local function eq(name, got, exp)
    if got == exp then pass = pass + 1
    else fail = fail + 1; print("  ✗ " .. name .. "\n      got=" .. tostring(got) .. "\n      exp=" .. tostring(exp)) end
end

-- Mirror of the body_filter block in bodylog.lua.
local function feed(body, size)
    local ctx = {}
    local i = 1
    while i <= #body do
        local c = body:sub(i, i + size - 1)
        local prev = ctx.tps_tail or ""
        local t = prev .. c
        local st = ctx.tps_usage_st
        if not st then st = {}; ctx.tps_usage_st = st end
        tps.usage_feed(st, t, #prev)
        ctx.tps_tail = #t > 2048 and t:sub(#t - 2048 + 1) or t
        i = i + size
    end
    return ctx
end
local SIZES = { 1, 3, 7, 16, 17, 64, 1000, 4096, 1e9 }

local function check(label, body, out, ptok, ctok)
    for _, n in ipairs(SIZES) do
        local ctx = feed(body, n)
        local text, captured = tps.usage_text(ctx)
        local name = label .. " [chunk " .. (n == 1e9 and "whole" or n) .. "]"
        eq(name .. " output", tps.parse_output_tokens(text), out)
        local p, c = sp.parse_usage(text, captured)
        eq(name .. " prompt", p, ptok)
        eq(name .. " cached", c, ctok)
    end
end

-- A long echoed output, so usage ends up far more than 2 KB before the end.
local echo_text = string.rep("lorem ipsum dolor sit amet ", 800)   -- ~21 KB
local USAGE_R = '"usage":{"input_tokens":1200,"input_tokens_details":{"cached_tokens":1024},'
             .. '"output_tokens":321,"output_tokens_details":{"reasoning_tokens":100},"total_tokens":1521}'
local TOOLS = '"tools":[{"type":"function","name":"stats","parameters":{"type":"object",'
           .. '"properties":{"usage":{"type":"string","description":"x"}}}}]'

local function responses_stream(usage_and_tools)
    return table.concat({
        'event: response.created\ndata: {"type":"response.created","response":{"id":"r1","status":"in_progress","usage":null,"output":[]}}\n\n',
        'event: response.output_text.delta\ndata: {"type":"response.output_text.delta","delta":"say \\"usage\\":{\\"output_tokens\\":9}"}\n\n',
        'event: response.completed\ndata: {"type":"response.completed","response":{"id":"r1","status":"completed",',
        usage_and_tools,
        ',"output":[{"type":"message","status":"completed","content":[{"type":"output_text","text":"', echo_text, '"}]}]}}\n\n',
    })
end

print("== Responses API ==")
local b = responses_stream(USAGE_R)
eq("fixture: usage is > 2 KB before the end", #b - b:find('"usage":{"input', 1, true) > 2048, true)
check("responses", b, 321, 1200, 1024)
check("responses, tools echoed after usage", responses_stream(USAGE_R .. "," .. TOOLS), 321, 1200, 1024)
check("responses, tools echoed before usage", responses_stream(TOOLS .. "," .. USAGE_R), 321, 1200, 1024)
-- Old behaviour for reference: the raw tail alone has no usage.
eq("raw 2 KB tail has no output count", tps.parse_output_tokens(feed(b, 64).tps_tail), nil)

print("== Chat Completions ==")
local chat = table.concat({
    'data: {"choices":[{"delta":{"content":"\\"completion_tokens\\": 7"}}],"usage":null}\n\n',
    'data: {"choices":[{"delta":{"content":"', string.rep("a", 3000), '"}}],"usage":null}\n\n',
    'data: {"choices":[],"usage":{"prompt_tokens":50,"completion_tokens":20,"total_tokens":70,',
    '"prompt_tokens_details":{"cached_tokens":32}}}\n\n',
    'data: [DONE]\n\n',
})
check("chat", chat, 20, 50, 32)
-- sglang: usage in choices[0] and at the top level, same counts
local sgl = 'data: {"choices":[{"delta":{},"usage":{"prompt_tokens":8,"completion_tokens":4}}],'
         .. '"usage":{"prompt_tokens":8,"completion_tokens":4,"prompt_tokens_details":{"cached_tokens":0}}}\n\ndata: [DONE]\n\n'
check("sglang two placements", sgl, 4, 8, 0)
-- whitespace between the key and the object (non-compact JSON)
check("whitespace json", '{"id":"x","usage" : { "prompt_tokens": 5, "completion_tokens": 6 }}', 6, 5, nil)
-- non-stream Responses body
check("non-stream responses", '{"id":"r","status":"completed",' .. USAGE_R .. ',"output":[{"text":"' .. echo_text .. '"}]}', 321, 1200, 1024)

print("== actual_usage (sglang) ==")
-- Real shape from production /v1/responses: usage holds the billed cache count,
-- actual_usage right after it holds the engine's. The tail parse always read
-- the later one (it scanned from the last "usage":{ to the end), so the capture
-- must keep doing that: ptok/ctok come from actual_usage, output count agrees.
local R_BOTH = '"usage":{"input_tokens":69326,"input_tokens_details":{"cached_tokens":0,"cache_write_tokens":69120},'
            .. '"output_tokens":1930,"output_tokens_details":{"reasoning_tokens":861},"total_tokens":71256},'
            .. '"actual_usage":{"input_tokens":69326,"input_tokens_details":{"cached_tokens":1024,"cache_write_tokens":0},'
            .. '"output_tokens":1930,"output_tokens_details":{"reasoning_tokens":861},"total_tokens":71256}'
check("responses usage+actual_usage", responses_stream(R_BOTH), 1930, 69326, 1024)
local chat_both = table.concat({
    'data: {"choices":[{"delta":{"content":"', string.rep("b", 3000), '"}}],"usage":null}\n\n',
    'data: {"choices":[],"usage":{"prompt_tokens":900,"completion_tokens":30,"prompt_tokens_details":{"cached_tokens":0}},',
    '"actual_usage":{"prompt_tokens":900,"completion_tokens":30,"prompt_tokens_details":{"cached_tokens":512}}}\n\n',
    'data: [DONE]\n\n',
})
check("chat usage+actual_usage", chat_both, 30, 900, 512)
-- actual_usage alone (no usage object) still counts
check("actual_usage only", '{"actual_usage":{"prompt_tokens":7,"completion_tokens":17,"prompt_tokens_details":{"cached_tokens":2}}}', 17, 7, 2)

print("== same answer as the tail parse whenever usage is inside the tail ==")
-- For every chat body above, the old tail-only parse and the new parse must agree.
for _, b in ipairs({ chat, sgl, chat_both }) do
    for _, n in ipairs(SIZES) do
        local ctx = feed(b, n)
        local op, oc = sp.parse_usage(ctx.tps_tail)
        local np, nc = sp.parse_usage(tps.usage_text(ctx))
        local oo = nil
        for v in ctx.tps_tail:gmatch('"completion_tokens"%s*:%s*(%d+)') do oo = tonumber(v) end
        eq("old==new ptok [" .. n .. "]", np, op)
        eq("old==new ctok [" .. n .. "]", nc, oc)
        eq("old==new output [" .. n .. "]", tps.parse_output_tokens(tps.usage_text(ctx)), oo)
    end
end

print("== Anthropic Messages ==")
-- vLLM and current sglang put input_tokens / cache_read_input_tokens in
-- message_start.message.usage; message_delta closes with a usage that has only
-- output_tokens (current sglang) or the full set (vLLM). input_tokens excludes
-- the cache, so prompt = input + cache_read + cache_creation.
local function anthropic_stream(start_usage, delta_usage)
    return table.concat({
        'event: message_start\ndata: {"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"m","content":[],"usage":', start_usage, '}}\n\n',
        'event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n',
        'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"', echo_text, '"}}\n\n',
        'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n',
        'event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":', delta_usage, '}\n\n',
        'event: message_stop\ndata: {"type":"message_stop"}\n\n',
    })
end
check("anthropic sglang-current",
    anthropic_stream('{"input_tokens":300,"output_tokens":0,"cache_read_input_tokens":700}', '{"output_tokens":42}'),
    42, 1000, 700)
check("anthropic vllm",
    anthropic_stream('{"input_tokens":200,"output_tokens":0,"cache_read_input_tokens":800}',
                     '{"input_tokens":200,"output_tokens":42,"cache_read_input_tokens":800}'),
    42, 1000, 800)
check("anthropic cache creation",
    anthropic_stream('{"input_tokens":100,"output_tokens":0,"cache_read_input_tokens":600,"cache_creation_input_tokens":300}',
                     '{"output_tokens":42}'),
    42, 1000, 600)
check("anthropic cold: cache_creation only, no cache_read",   -- a miss, counted as 0 cached, not unknown
    anthropic_stream('{"input_tokens":400,"output_tokens":0,"cache_creation_input_tokens":600}',
                     '{"output_tokens":42}'),
    42, 1000, 0)
check("anthropic sglang-old",   -- message_start sends 0, message_delta the whole prompt, no cache fields
    anthropic_stream('{"input_tokens":0,"output_tokens":0}', '{"input_tokens":1000,"output_tokens":42}'),
    42, 1000, nil)
check("anthropic no cache fields",
    anthropic_stream('{"input_tokens":1000,"output_tokens":0}', '{"output_tokens":42}'),
    42, 1000, nil)
check("anthropic non-stream",
    '{"id":"msg_1","type":"message","role":"assistant","model":"m","content":[{"type":"text","text":"' .. echo_text
    .. '"}],"stop_reason":"end_turn","usage":{"input_tokens":250,"output_tokens":42,"cache_read_input_tokens":750}}',
    42, 1000, 750)

print("== no usage ==")
check("no usage at all", 'data: {"choices":[{"delta":{"content":"hi"}}]}\n\ndata: [DONE]\n\n', nil, nil, nil)
check("usage null only", '{"usage":null,"output":[]}', nil, nil, nil)
-- an object under "usage" that never closes within the cap is dropped
local st = {}
local big = '"usage":{"x":"' .. string.rep("y", 2000) .. '"}'
tps.usage_feed(st, big, 0)
eq("unclosed-within-cap candidate dropped", st.usage == nil and st.pending == nil, true)

print(string.format("\n%d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
