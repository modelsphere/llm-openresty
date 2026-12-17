package main

import (
	"strings"
	"testing"
)

// anthropicStream builds a /v1/messages SSE body. startUsage goes under
// message_start.message.usage and deltaUsage is message_delta's top-level usage,
// mirroring how vLLM and sglang split the counts across the two frames.
func anthropicStream(startUsage, deltaUsage string) string {
	frames := []struct{ ev, data string }{
		{"message_start", `{"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"kimi-k3","content":[],"usage":` + startUsage + `}}`},
		{"content_block_start", `{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}`},
		{"content_block_delta", `{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hello"}}`},
		{"content_block_stop", `{"type":"content_block_stop","index":0}`},
		{"message_delta", `{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":` + deltaUsage + `}`},
		{"message_stop", `{"type":"message_stop"}`},
	}
	var b strings.Builder
	for _, f := range frames {
		b.WriteString("event: " + f.ev + "\ndata: " + f.data + "\n\n")
	}
	return b.String()
}

func anthropicUsageOf(t *testing.T, resp string) usageTokens {
	t.Helper()
	meta := []byte(`{"ts":"2026-12-17T10:00:00+08:00","method":"POST","uri":"/v1/messages","status":200,"rt":1.2}`)
	m, _, err := assembleEntry(meta, []byte(`{"model":"kimi-k3","stream":true,"messages":[{"role":"user","content":"hi"}]}`), []byte(resp), "127.0.0.1")
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := m["resp_meta"].(map[string]any); !ok {
		t.Fatalf("no resp_meta; keys: %v", keysOf(m))
	}
	return extractUsage(m)
}

func TestAnthropicStreamUsage(t *testing.T) {
	cases := []struct {
		name                  string
		start, delta          string
		prompt, compl, cached int64
	}{
		// vLLM: both frames carry the full Anthropic usage; input_tokens excludes the cache.
		{"vllm", `{"input_tokens":200,"output_tokens":0,"cache_read_input_tokens":800}`,
			`{"input_tokens":200,"output_tokens":42,"cache_read_input_tokens":800}`, 1000, 42, 800},
		// current sglang: message_delta has output_tokens only; input and cache live in message_start.
		{"sglang-current", `{"input_tokens":300,"output_tokens":0,"cache_read_input_tokens":700}`,
			`{"output_tokens":42}`, 1000, 42, 700},
		// cache creation counts toward the prompt but is not a hit.
		{"cache-creation", `{"input_tokens":100,"output_tokens":0,"cache_read_input_tokens":600,"cache_creation_input_tokens":300}`,
			`{"output_tokens":42}`, 1000, 42, 600},
		// older sglang: message_start sends input_tokens 0, message_delta the whole prompt, no cache fields.
		{"sglang-old", `{"input_tokens":0,"output_tokens":0}`,
			`{"input_tokens":1000,"output_tokens":42}`, 1000, 42, 0},
		// no cache reported at all (prompt details off): input_tokens is the whole prompt.
		{"no-cache-fields", `{"input_tokens":1000,"output_tokens":0}`,
			`{"output_tokens":42}`, 1000, 42, 0},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			u := anthropicUsageOf(t, anthropicStream(c.start, c.delta))
			if u.prompt != c.prompt || u.compl != c.compl || u.cached != c.cached {
				t.Errorf("prompt/compl/cached = %d/%d/%d, want %d/%d/%d",
					u.prompt, u.compl, u.cached, c.prompt, c.compl, c.cached)
			}
			if u.total != c.prompt+c.compl {
				t.Errorf("total = %d, want %d", u.total, c.prompt+c.compl)
			}
		})
	}
}

func TestAnthropicNonStreamUsage(t *testing.T) {
	body := `{"id":"msg_1","type":"message","role":"assistant","model":"kimi-k3","content":[{"type":"text","text":"hello"}],"stop_reason":"end_turn","usage":{"input_tokens":250,"output_tokens":42,"cache_read_input_tokens":750}}`
	u := anthropicUsageOf(t, body)
	if u.prompt != 1000 || u.compl != 42 || u.cached != 750 {
		t.Errorf("prompt/compl/cached = %d/%d/%d, want 1000/42/750", u.prompt, u.compl, u.cached)
	}
}

// A chat completion that happens to carry a cache_read_input_tokens key must keep the
// OpenAI meaning: prompt_tokens is already the total.
func TestChatUsageIgnoresAnthropicCacheKeys(t *testing.T) {
	u := extractUsage(map[string]any{"resp_meta": map[string]any{"usage": map[string]any{
		"prompt_tokens": float64(1000), "completion_tokens": float64(42),
		"cache_read_input_tokens": float64(800),
		"prompt_tokens_details":   map[string]any{"cached_tokens": float64(512)},
	}}})
	if u.prompt != 1000 || u.cached != 512 {
		t.Errorf("prompt/cached = %d/%d, want 1000/512", u.prompt, u.cached)
	}
}

// A null in message_delta's usage means "not reported in this frame". It must not erase
// the input and cache counts message_start supplied.
func TestAnthropicDeltaNullsDoNotEraseStartUsage(t *testing.T) {
	u := anthropicUsageOf(t, anthropicStream(
		`{"input_tokens":300,"output_tokens":0,"cache_read_input_tokens":700}`,
		`{"output_tokens":42,"input_tokens":null,"cache_read_input_tokens":null,"cache_creation_input_tokens":null}`))
	if u.prompt != 1000 || u.compl != 42 || u.cached != 700 {
		t.Errorf("got prompt=%d compl=%d cached=%d, want 1000/42/700", u.prompt, u.compl, u.cached)
	}
}
