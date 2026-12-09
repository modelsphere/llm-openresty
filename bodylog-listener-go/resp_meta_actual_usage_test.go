package main

import (
	"encoding/json"
	"strings"
	"testing"
)

// Some sglang builds return a top-level actual_usage next to usage. openresty can strip it
// from the client response (postprocess strip_actual_usage), so the bodylog is the only place
// it survives: resp_meta must carry it, as it carries usage.
func TestRespMetaKeepsActualUsage(t *testing.T) {
	usage := `{"prompt_tokens":4096,"completion_tokens":128,"total_tokens":4224,"prompt_tokens_details":{"cached_tokens":2048,"cache_write_tokens":1792}}`
	actual := `{"prompt_tokens":4096,"completion_tokens":128,"total_tokens":4224,"prompt_tokens_details":{"cached_tokens":3072}}`
	cases := map[string]string{
		"stream": `data: {"id":"c1","choices":[{"index":0,"delta":{"content":"hi"},"finish_reason":null}]}` + "\n\n" +
			`data: {"id":"c1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}` + "\n\n" +
			`data: {"id":"c1","choices":[],"usage":` + usage + `,"actual_usage":` + actual + `}` + "\n\n" +
			"data: [DONE]\n\n",
		"json": `{"id":"c2","object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":"hi"},"finish_reason":"stop"}],"usage":` +
			usage + `,"actual_usage":` + actual + `}`,
	}
	for name, body := range cases {
		meta := buildRespMeta(extractResp(body))
		if meta == nil {
			t.Fatalf("%s: no resp_meta", name)
		}
		b, _ := json.Marshal(meta)
		var got struct {
			Usage struct {
				Details struct {
					Cached int `json:"cached_tokens"`
				} `json:"prompt_tokens_details"`
			} `json:"usage"`
			Actual *struct {
				Prompt  int `json:"prompt_tokens"`
				Details struct {
					Cached int `json:"cached_tokens"`
				} `json:"prompt_tokens_details"`
			} `json:"actual_usage"`
		}
		if err := json.Unmarshal(b, &got); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if got.Usage.Details.Cached != 2048 {
			t.Errorf("%s: usage.cached_tokens = %d, want 2048 (%s)", name, got.Usage.Details.Cached, b)
		}
		if got.Actual == nil {
			t.Fatalf("%s: resp_meta has no actual_usage: %s", name, b)
		}
		if got.Actual.Details.Cached != 3072 || got.Actual.Prompt != 4096 {
			t.Errorf("%s: actual_usage = %+v, want cached 3072 / prompt 4096", name, *got.Actual)
		}
	}

	// absent upstream -> absent in resp_meta (no empty key)
	meta := buildRespMeta(extractResp(`{"choices":[{"message":{"content":"x"},"finish_reason":"stop"}],"usage":` + usage + `}`))
	if _, ok := meta["actual_usage"]; ok {
		t.Errorf("actual_usage present though upstream sent none: %v", meta)
	}
}

// The details line (what bodylog-exporter reads) carries actual_usage's cached_tokens as
// actual_cached_tokens next to cached_tokens -- only when the response reported one.
func TestDetailActualCachedTokens(t *testing.T) {
	usage := `{"prompt_tokens":4096,"completion_tokens":128,"total_tokens":4224,"prompt_tokens_details":{"cached_tokens":2048}}`
	cases := []struct {
		name, extra string
		want        *int64
	}{
		{"reported", `,"actual_usage":{"prompt_tokens":4096,"prompt_tokens_details":{"cached_tokens":3072}}`, ptr(3072)},
		{"reported zero", `,"actual_usage":{"prompt_tokens_details":{"cached_tokens":0}}`, ptr(0)},
		{"null", `,"actual_usage":{"prompt_tokens_details":{"cached_tokens":null}}`, nil},
		{"no details", `,"actual_usage":{"prompt_tokens":4096}`, nil},
		{"absent", ``, nil},
	}
	for _, c := range cases {
		body := `{"choices":[{"message":{"content":"hi"},"finish_reason":"stop"}],"usage":` + usage + c.extra + `}`
		m := map[string]any{"status": float64(200), "resp_meta": buildRespMeta(extractResp(body))}
		d := extractDetail(m)
		if d.CachedTokens != 2048 {
			t.Errorf("%s: cached_tokens = %d, want 2048 (usage is unaffected)", c.name, d.CachedTokens)
		}
		switch {
		case c.want == nil && d.ActualCachedTokens != nil:
			t.Errorf("%s: actual_cached_tokens = %d, want absent", c.name, *d.ActualCachedTokens)
		case c.want != nil && (d.ActualCachedTokens == nil || *d.ActualCachedTokens != *c.want):
			t.Errorf("%s: actual_cached_tokens = %v, want %d", c.name, d.ActualCachedTokens, *c.want)
		}
		// actual_prompt_tokens: present exactly when actual_usage had a numeric prompt_tokens
		wantPrompt := strings.Contains(c.extra, `"prompt_tokens":4096`)
		switch {
		case !wantPrompt && d.ActualPromptTokens != nil:
			t.Errorf("%s: actual_prompt_tokens = %d, want absent", c.name, *d.ActualPromptTokens)
		case wantPrompt && (d.ActualPromptTokens == nil || *d.ActualPromptTokens != 4096):
			t.Errorf("%s: actual_prompt_tokens = %v, want 4096", c.name, d.ActualPromptTokens)
		}
		line, _ := json.Marshal(d)
		has := strings.Contains(string(line), `"actual_cached_tokens"`)
		if has != (c.want != nil) {
			t.Errorf("%s: details line has actual_cached_tokens=%v, want %v: %s", c.name, has, c.want != nil, line)
		}
	}
}

func ptr(v int64) *int64 { return &v }

// THE PER-CHOICE PLACEMENT. Measured on a recent sglang build (2026-11): in a stream the frame
// carrying finish_reason holds the real usage AND actual_usage INSIDE choices[0], and the top level
// carries them only on the trailing "choices":[] frame -- which a client that did not send
// stream_options.include_usage never receives. Reading the top level alone left those streams with
// no token counts recorded at all, and openresty's strip_actual_usage removes the per-choice copy
// from the client response, so the bodylog is the only place the value can survive.
func TestRespMetaKeepsPerChoiceUsage(t *testing.T) {
	usage := `{"prompt_tokens":4096,"completion_tokens":128,"total_tokens":4224,"prompt_tokens_details":{"cached_tokens":2048}}`
	actual := `{"prompt_tokens":4096,"completion_tokens":128,"total_tokens":4224,"prompt_tokens_details":{"cached_tokens":3072}}`
	// No trailing usage frame: exactly what a client without include_usage sees.
	body := `data: {"id":"c3","choices":[{"index":0,"delta":{"content":"hi"},"usage":null}]}` + "\n\n" +
		`data: {"id":"c3","choices":[{"index":0,"delta":{},"finish_reason":"length","usage":` + usage +
		`,"actual_usage":` + actual + `}]}` + "\n\n" +
		"data: [DONE]\n\n"
	meta := buildRespMeta(extractResp(body))
	if meta == nil {
		t.Fatal("no resp_meta")
	}
	b, _ := json.Marshal(meta)
	var got struct {
		Usage *struct {
			Total   int `json:"total_tokens"`
			Details struct {
				Cached int `json:"cached_tokens"`
			} `json:"prompt_tokens_details"`
		} `json:"usage"`
		Actual *struct {
			Details struct {
				Cached int `json:"cached_tokens"`
			} `json:"prompt_tokens_details"`
		} `json:"actual_usage"`
		FinishReason string `json:"finish_reason"`
	}
	if err := json.Unmarshal(b, &got); err != nil {
		t.Fatalf("resp_meta not valid JSON: %v", err)
	}
	if got.Usage == nil {
		t.Fatalf("per-choice usage was not recorded: %s", b)
	}
	if got.Usage.Total != 4224 || got.Usage.Details.Cached != 2048 {
		t.Errorf("per-choice usage wrong: %s", b)
	}
	if got.Actual == nil {
		t.Fatalf("per-choice actual_usage was not recorded: %s", b)
	}
	if got.Actual.Details.Cached != 3072 {
		t.Errorf("per-choice actual_usage wrong: %s", b)
	}
	// The "usage":null placeholder on the content frame must not overwrite the real numbers.
	if got.FinishReason != "length" {
		t.Errorf("finish_reason lost: %s", b)
	}
}

// PRECEDENCE. A real stream from such a build, when the client DID send
// stream_options.include_usage, carries the numbers twice: inside choices[0] on the frame with
// finish_reason, then at the top level on the trailing "choices":[] frame. The trailing frame is the
// authoritative one. Reading the per-choice copy must not clobber it -- otherwise resp_meta would
// report an earlier count, and that regression would be invisible without this case, because every
// other test uses the same numbers in both places.
func TestRespMetaTrailingFrameWinsOverPerChoice(t *testing.T) {
	perChoice := `{"prompt_tokens":100,"completion_tokens":5,"total_tokens":105}`
	trailing := `{"prompt_tokens":100,"completion_tokens":8,"total_tokens":108}`
	body := `data: {"id":"p1","choices":[{"index":0,"delta":{"content":"a"},"usage":null}]}` + "\n\n" +
		`data: {"id":"p1","choices":[{"index":0,"delta":{},"finish_reason":"stop","usage":` + perChoice +
		`,"actual_usage":` + perChoice + `}]}` + "\n\n" +
		`data: {"id":"p1","choices":[],"usage":` + trailing + `,"actual_usage":` + trailing + `}` + "\n\n" +
		"data: [DONE]\n\n"
	b, _ := json.Marshal(buildRespMeta(extractResp(body)))
	var got struct {
		Usage struct {
			Completion int `json:"completion_tokens"`
		} `json:"usage"`
		Actual struct {
			Completion int `json:"completion_tokens"`
		} `json:"actual_usage"`
	}
	if err := json.Unmarshal(b, &got); err != nil {
		t.Fatalf("resp_meta not valid JSON: %v", err)
	}
	if got.Usage.Completion != 8 {
		t.Errorf("usage came from the earlier per-choice frame (%d), not the trailing frame (8): %s",
			got.Usage.Completion, b)
	}
	if got.Actual.Completion != 8 {
		t.Errorf("actual_usage came from the earlier per-choice frame (%d), not the trailing frame (8): %s",
			got.Actual.Completion, b)
	}
}

// A PER-CHUNK usage in a CONTENT frame must be ignored. On the build this was measured against, the
// per-choice numbers appear only on the frame that closes the choice and are the final totals. The
// wire format does not guarantee that, though: another build could put a per-chunk delta in every
// content frame, and recording one of those as the request's total would be worse than recording
// nothing -- a missing usage is visibly missing, a wrong one silently is not. Hence the finish_reason
// gate, pinned here: only the closing frame's numbers are taken, and a request whose stream carries
// nothing but per-chunk counts records no usage at all rather than a partial one.
func TestRespMetaIgnoresPerChunkUsageInContentFrames(t *testing.T) {
	body := `data: {"id":"c6","choices":[{"index":0,"delta":{"content":"a"},"finish_reason":null,` +
		`"usage":{"prompt_tokens":100,"completion_tokens":1,"total_tokens":101}}]}` + "\n\n" +
		`data: {"id":"c6","choices":[{"index":0,"delta":{"content":"b"},"finish_reason":null,` +
		`"usage":{"prompt_tokens":100,"completion_tokens":2,"total_tokens":102}}]}` + "\n\n" +
		"data: [DONE]\n\n"
	b, _ := json.Marshal(buildRespMeta(extractResp(body)))
	var got struct {
		Usage *struct {
			Completion int `json:"completion_tokens"`
		} `json:"usage"`
	}
	if err := json.Unmarshal(b, &got); err != nil {
		t.Fatalf("resp_meta not valid JSON: %v", err)
	}
	if got.Usage != nil {
		t.Errorf("a per-chunk usage from a content frame was recorded as the total (completion_tokens=%d): %s",
			got.Usage.Completion, b)
	}
}

// The per-choice placement (actual_usage inside choices[0] of the finish_reason frame, no trailing
// usage frame) must reach the details line too, or streams from such builds would be missing from
// bodylog_actual_{prompt,cached}_tokens_total.
func TestDetailActualUsagePerChoice(t *testing.T) {
	usage := `{"prompt_tokens":4096,"completion_tokens":8,"total_tokens":4104,"prompt_tokens_details":{"cached_tokens":2048}}`
	actual := `{"prompt_tokens":4096,"completion_tokens":8,"total_tokens":4104,"prompt_tokens_details":{"cached_tokens":3072}}`
	body := `data: {"id":"c","choices":[{"index":0,"delta":{"content":"hi"},"usage":null}]}` + "\n\n" +
		`data: {"id":"c","choices":[{"index":0,"delta":{},"finish_reason":"stop","usage":` + usage +
		`,"actual_usage":` + actual + `}]}` + "\n\n" + "data: [DONE]\n\n"
	d := extractDetail(map[string]any{"status": float64(200), "resp_meta": buildRespMeta(extractResp(body))})
	if d.ActualPromptTokens == nil || *d.ActualPromptTokens != 4096 {
		t.Errorf("actual_prompt_tokens = %v, want 4096", d.ActualPromptTokens)
	}
	if d.ActualCachedTokens == nil || *d.ActualCachedTokens != 3072 {
		t.Errorf("actual_cached_tokens = %v, want 3072", d.ActualCachedTokens)
	}
	if d.CachedTokens != 2048 {
		t.Errorf("cached_tokens = %d, want 2048 (usage is unaffected)", d.CachedTokens)
	}
}
