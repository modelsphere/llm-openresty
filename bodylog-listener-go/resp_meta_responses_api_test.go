package main

import (
	"encoding/json"
	"strings"
	"testing"
)

// Fixtures below are the shapes captured on route kimi-k31-pro on 2026-12-16 (issue #41),
// trimmed to the fields under test. The Responses API nests everything one level deeper
// under "response" and spells the usage leaves input_*/output_* instead of prompt_*/
// completion_*, so a reader written for Chat Completions finds nothing and says nothing.
const (
	responsesUsage = `{"input_tokens":10883,` +
		`"input_tokens_details":{"cached_tokens":7168,"cache_write_tokens":3584},` +
		`"output_tokens":293,` +
		`"output_tokens_details":{"reasoning_tokens":108},` +
		`"total_tokens":11176}`
	responsesActualUsage = `{"input_tokens":10883,` +
		`"input_tokens_details":{"cached_tokens":5120},` +
		`"output_tokens":293,"total_tokens":11176}`
	responsesOutput = `[{"id":"msg_1","type":"message","status":"completed","role":"assistant",` +
		`"content":[{"type":"output_text","text":"hello"}]}]`
)

// responsesStream is a /v1/responses SSE body: string-typed text deltas, then the
// response.completed frame that carries the totals.
func responsesStream() string {
	return `data: {"type":"response.created","sequence_number":0,"response":{"id":"resp_abc","status":"in_progress","model":"kimi-k3.1-pro"}}` + "\n\n" +
		`data: {"type":"response.reasoning_text.delta","sequence_number":3,"delta":"think"}` + "\n\n" +
		`data: {"type":"response.output_text.delta","sequence_number":4,"delta":"hel"}` + "\n\n" +
		`data: {"type":"response.output_text.delta","sequence_number":5,"delta":"lo"}` + "\n\n" +
		`data: {"type":"response.completed","sequence_number":9,"response":{"id":"resp_abc",` +
		`"object":"response","status":"completed","model":"kimi-k3.1-pro","output":` + responsesOutput +
		`,"usage":` + responsesUsage + `,"actual_usage":` + responsesActualUsage + `}}` + "\n\n" +
		"data: [DONE]\n\n"
}

// responsesJSON is the non-streaming body: no "response" wrapper, usage at the top level.
func responsesJSON() string {
	return `{"id":"resp_def","object":"response","status":"completed","model":"kimi-k3.1-pro",` +
		`"output":` + responsesOutput + `,"usage":` + responsesUsage + `}`
}

// The listener must record token counts for /v1/responses traffic. Before the fix it read
// only the top level of each frame, so resp_meta carried no usage at all and every
// token-derived metric silently dropped this traffic.
func TestRespMetaCarriesResponsesAPIUsage(t *testing.T) {
	for name, body := range map[string]string{
		"stream": responsesStream(),
		"json":   responsesJSON(),
	} {
		meta := buildRespMeta(extractResp(body))
		if meta == nil {
			t.Fatalf("%s: no resp_meta at all", name)
		}
		b, _ := json.Marshal(meta)
		var got struct {
			Usage *struct {
				Input        int `json:"input_tokens"`
				InputDetails struct {
					Cached     int `json:"cached_tokens"`
					CacheWrite int `json:"cache_write_tokens"`
				} `json:"input_tokens_details"`
				Output        int `json:"output_tokens"`
				OutputDetails struct {
					Reasoning int `json:"reasoning_tokens"`
				} `json:"output_tokens_details"`
				Total int `json:"total_tokens"`
			} `json:"usage"`
			Model        string `json:"model"`
			ID           string `json:"id"`
			FinishReason string `json:"finish_reason"`
		}
		if err := json.Unmarshal(b, &got); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if got.Usage == nil {
			t.Fatalf("%s: resp_meta has no usage: %s", name, b)
		}
		if got.Usage.Input != 10883 || got.Usage.Output != 293 || got.Usage.Total != 11176 {
			t.Errorf("%s: usage = %+v, want input 10883 / output 293 / total 11176", name, *got.Usage)
		}
		if got.Usage.InputDetails.Cached != 7168 || got.Usage.InputDetails.CacheWrite != 3584 {
			t.Errorf("%s: input_tokens_details = %+v, want cached 7168 / cache_write 3584", name, got.Usage.InputDetails)
		}
		if got.Usage.OutputDetails.Reasoning != 108 {
			t.Errorf("%s: output_tokens_details.reasoning_tokens = %d, want 108", name, got.Usage.OutputDetails.Reasoning)
		}
		if got.Model != "kimi-k3.1-pro" {
			t.Errorf("%s: model = %q, want kimi-k3.1-pro", name, got.Model)
		}
		// Streaming and non-streaming must agree: this shape has no finish_reason, so the
		// terminal response.status stands in for it on both paths.
		if got.FinishReason != "completed" {
			t.Errorf("%s: finish_reason = %q, want \"completed\" (from response.status)", name, got.FinishReason)
		}
		// The response id must win over an output item's id (msg_1), or records cannot be
		// correlated with the id the client was given.
		if name == "stream" && got.ID != "resp_abc" {
			t.Errorf("stream: id = %q, want resp_abc (not an output item id)", got.ID)
		}
	}
}

// actual_usage sits next to usage in this shape too, and openresty's postprocess strips it
// from the client reply, so the bodylog is the only place it survives.
func TestRespMetaCarriesResponsesAPIActualUsage(t *testing.T) {
	meta := buildRespMeta(extractResp(responsesStream()))
	b, _ := json.Marshal(meta)
	var got struct {
		Actual *struct {
			Input        int `json:"input_tokens"`
			InputDetails struct {
				Cached int `json:"cached_tokens"`
			} `json:"input_tokens_details"`
		} `json:"actual_usage"`
	}
	if err := json.Unmarshal(b, &got); err != nil {
		t.Fatal(err)
	}
	if got.Actual == nil {
		t.Fatalf("resp_meta has no actual_usage: %s", b)
	}
	if got.Actual.Input != 10883 || got.Actual.InputDetails.Cached != 5120 {
		t.Errorf("actual_usage = %+v, want input 10883 / cached 5120", *got.Actual)
	}
}

// The text deltas of this API carry "delta" as a string, not an object. Read as an object
// they were skipped, leaving the whole reply unextractable.
func TestResponsesAPIStreamTextAndReasoning(t *testing.T) {
	rf := extractResp(responsesStream())
	if got := joinParts(rf.parts); got != "hello" {
		t.Errorf("content = %q, want exactly \"hello\" (the wire spells it twice: deltas and output[])", got)
	}
	if got := joinParts(rf.reasoning); got != "think" {
		t.Errorf("reasoning = %q, want \"think\"", got)
	}
	if rf.finishReason != "completed" {
		t.Errorf("finishReason = %q, want \"completed\" (from response.status)", rf.finishReason)
	}
}

func joinParts(ss []string) string {
	out := ""
	for _, s := range ss {
		out += s
	}
	return out
}

// extractUsage feeds detailRecord, which the exporter turns into Prometheus counters.
// The input_*/output_* detail objects must map onto the same fields as prompt_*/completion_*.
func TestExtractUsageResponsesAPIDetails(t *testing.T) {
	var usage, actual map[string]any
	if err := json.Unmarshal([]byte(responsesUsage), &usage); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal([]byte(responsesActualUsage), &actual); err != nil {
		t.Fatal(err)
	}
	u := extractUsage(map[string]any{
		"resp_meta": map[string]any{"usage": usage, "actual_usage": actual},
	})
	if u.prompt != 10883 || u.compl != 293 || u.total != 11176 {
		t.Errorf("prompt/compl/total = %d/%d/%d, want 10883/293/11176", u.prompt, u.compl, u.total)
	}
	if u.cached != 7168 {
		t.Errorf("cached = %d, want 7168 (input_tokens_details.cached_tokens)", u.cached)
	}
	if u.reasoning != 108 {
		t.Errorf("reasoning = %d, want 108 (output_tokens_details.reasoning_tokens)", u.reasoning)
	}
	if !u.hasActualPrompt || u.actualPrompt != 10883 {
		t.Errorf("actualPrompt = %d (has=%v), want 10883", u.actualPrompt, u.hasActualPrompt)
	}
	if !u.hasActualCached || u.actualCached != 5120 {
		t.Errorf("actualCached = %d (has=%v), want 5120", u.actualCached, u.hasActualCached)
	}
}

// assembleEntry's status<400 path fell back to storing the raw SSE wire whenever it could
// extract no content, no reasoning, no error and no finish_reason -- and that branch never
// calls buildRespMeta. A /v1/responses stream matched every clause, so even a usage that
// had been parsed correctly was thrown away and resp_meta was absent, not empty.
func TestAssembleEntryKeepsRespMetaForResponsesAPI(t *testing.T) {
	metaJSON := []byte(`{"ts":"2026-12-16T12:30:00+08:00","method":"POST","uri":"/v1/responses","status":200,"rt":1.5}`)
	m, _, err := assembleEntry(metaJSON, []byte(`{"model":"kimi-k3.1-pro","input":"hi"}`), []byte(responsesStream()), "127.0.0.1")
	if err != nil {
		t.Fatal(err)
	}
	rm, ok := m["resp_meta"].(map[string]any)
	if !ok {
		t.Fatalf("entry has no resp_meta (raw-body fallback taken); keys: %v", keysOf(m))
	}
	if _, ok := rm["usage"]; !ok {
		t.Errorf("resp_meta has no usage: %v", rm)
	}
	// The whole 16 KB+ of SSE wire must not be what we stored as the body.
	if body, _ := m["resp_body"].(string); len(body) > 200 {
		t.Errorf("resp_body is %d bytes, looks like the raw wire rather than the extracted text", len(body))
	}
}

func keysOf(m map[string]any) []string {
	ks := make([]string, 0, len(m))
	for k := range m {
		ks = append(ks, k)
	}
	return ks
}

// Real output[] carries more than message items: a reasoning item (whose content[] entries
// are type "reasoning_text") and, on agent traffic, function_call items. The fixtures above
// had only a message item, which is why they missed all three defects below.
const (
	responsesReasoningItem = `{"id":"rs_1","type":"reasoning","summary":[],` +
		`"content":[{"type":"reasoning_text","text":"THINK"}]}`
	responsesMessageItem = `{"id":"msg_1","type":"message","status":"completed","role":"assistant",` +
		`"content":[{"type":"output_text","text":"hello"}]}`
	responsesFuncCallItem = `{"id":"fc_1","type":"function_call","status":"completed",` +
		`"call_id":"call_abc","name":"get_weather","arguments":"{\"city\":\"SG\"}"}`
)

func responsesStreamWithReasoning() string {
	return `data: {"type":"response.created","sequence_number":0,"response":{"id":"resp_r","status":"in_progress","model":"m"}}` + "\n\n" +
		`data: {"type":"response.reasoning_text.delta","sequence_number":2,"delta":"THINK"}` + "\n\n" +
		`data: {"type":"response.output_text.delta","sequence_number":3,"delta":"hel"}` + "\n\n" +
		`data: {"type":"response.output_text.delta","sequence_number":4,"delta":"lo"}` + "\n\n" +
		`data: {"type":"response.completed","sequence_number":9,"response":{"id":"resp_r","object":"response",` +
		`"status":"completed","model":"m","output":[` + responsesReasoningItem + `,` + responsesMessageItem +
		`],"usage":` + responsesUsage + `}}` + "\n\n" + "data: [DONE]\n\n"
}

func responsesJSONWithReasoning() string {
	return `{"id":"resp_rj","object":"response","status":"completed","model":"m","output":[` +
		responsesReasoningItem + `,` + responsesMessageItem + `],"usage":` + responsesUsage + `}`
}

// A tool-only reply: reasoning + function_call, no output_text at all.
func responsesStreamToolOnly() string {
	return `data: {"type":"response.created","sequence_number":0,"response":{"id":"resp_t","status":"in_progress","model":"m"}}` + "\n\n" +
		`data: {"type":"response.reasoning_text.delta","sequence_number":2,"delta":"THINK"}` + "\n\n" +
		`data: {"type":"response.completed","sequence_number":9,"response":{"id":"resp_t","object":"response",` +
		`"status":"completed","model":"m","output":[` + responsesReasoningItem + `,` + responsesFuncCallItem +
		`],"usage":` + responsesUsage + `}}` + "\n\n" + "data: [DONE]\n\n"
}

// The assistant text must appear exactly once. Streaming spells it twice on the wire -- as
// output_text deltas and again in the completed frame's output[] -- and concatenating both
// doubles every recorded reply.
func TestResponsesAPIContentNotDuplicated(t *testing.T) {
	for name, body := range map[string]string{
		"stream": responsesStreamWithReasoning(),
		"json":   responsesJSONWithReasoning(),
	} {
		rf := extractResp(body)
		if got := joinParts(rf.parts); got != "hello" {
			t.Errorf("%s: content = %q, want exactly \"hello\"", name, got)
		}
		if got := joinParts(rf.reasoning); got != "THINK" {
			t.Errorf("%s: reasoning = %q, want exactly \"THINK\"", name, got)
		}
	}
}

// A reasoning item's content[] entries are type "reasoning_text". They must never land in
// the assistant text.
func TestResponsesAPIReasoningNotMixedIntoContent(t *testing.T) {
	for name, body := range map[string]string{
		"stream": responsesStreamWithReasoning(),
		"json":   responsesJSONWithReasoning(),
	} {
		if got := joinParts(extractResp(body).parts); strings.Contains(got, "THINK") {
			t.Errorf("%s: reasoning text leaked into content: %q", name, got)
		}
	}
}

// Before this change a tool-only reply extracted nothing and fell back to storing the raw
// wire, so the call survived verbatim. Recording usage must not cost us the call: the
// function_call has to be carried as a tool_call instead.
func TestResponsesAPIToolOnlyReplyKeepsTheCall(t *testing.T) {
	rf := extractResp(responsesStreamToolOnly())
	meta := buildRespMeta(rf)
	if meta == nil {
		t.Fatal("no resp_meta")
	}
	b, _ := json.Marshal(meta)
	var got struct {
		ToolCalls []struct {
			ID       string `json:"id"`
			Type     string `json:"type"`
			Function struct {
				Name string `json:"name"`
				Args string `json:"arguments"`
			} `json:"function"`
		} `json:"tool_calls"`
	}
	if err := json.Unmarshal(b, &got); err != nil {
		t.Fatal(err)
	}
	if len(got.ToolCalls) != 1 {
		t.Fatalf("tool_calls = %d, want exactly 1: %s", len(got.ToolCalls), b)
	}
	tc := got.ToolCalls[0]
	if tc.Function.Name != "get_weather" || tc.Function.Args != `{"city":"SG"}` || tc.ID != "call_abc" {
		t.Errorf("tool_call = %+v, want call_abc/get_weather/{\"city\":\"SG\"}", tc)
	}
}

// openresty logs all of location /v1/, not just the generation endpoints. A body nothing
// can be extracted from -- /v1/embeddings is the common one -- keeps the raw rescue it has
// always had and gets NO resp_meta: the monitor aggregator's per-peer TPM and the exporter's
// unconditional token totals do not filter by URI, so a usage attached here would start
// feeding embedding tokens into generation numbers (and diluting cache-hit rates).
func TestAssembleEntryEmbeddingsKeepsRawBodyWithoutUsage(t *testing.T) {
	body := `{"object":"list","data":[{"object":"embedding","index":0,"embedding":[0.1,0.2]}],` +
		`"model":"bge-m3","usage":{"prompt_tokens":7,"total_tokens":7}}`
	metaJSON := []byte(`{"ts":"2026-12-16T12:30:00+08:00","method":"POST","uri":"/v1/embeddings","status":200,"rt":0.1}`)
	m, _, err := assembleEntry(metaJSON, []byte(`{"model":"bge-m3","input":"hi"}`), []byte(body), "127.0.0.1")
	if err != nil {
		t.Fatal(err)
	}
	if got, _ := m["resp_body"].(string); got != body {
		t.Errorf("resp_body = %q, want the raw body kept verbatim", got)
	}
	if rm, ok := m["resp_meta"]; ok {
		t.Errorf("resp_meta = %v, want none on a body nothing was extracted from", rm)
	}
	if u := cachedUsage(m); u.prompt != 0 || u.total != 0 {
		t.Errorf("usage = %+v, want zero: embeddings must not count as generation tokens", u)
	}
}

const responsesRefusalItem = `{"id":"msg_rf","type":"message","status":"completed","role":"assistant",` +
	`"content":[{"type":"refusal","refusal":"I cannot help with that"}]}`

// obj["response"] is present on response.created / response.in_progress too. Taking output[]
// from a non-terminal frame hands reassembleToolCalls a second copy of the same
// function_call, and it CONCATENATES arguments -- producing invalid JSON with nothing
// reported.
func TestResponsesAPIToolCallNotDoubledByNonTerminalFrames(t *testing.T) {
	body := `data: {"type":"response.created","sequence_number":0,"response":{"id":"resp_x","object":"response","status":"in_progress","model":"m","output":[]}}` + "\n\n" +
		`data: {"type":"response.in_progress","sequence_number":4,"response":{"id":"resp_x","object":"response","status":"in_progress","model":"m","output":[` + responsesFuncCallItem + `]}}` + "\n\n" +
		`data: {"type":"response.completed","sequence_number":9,"response":{"id":"resp_x","object":"response","status":"completed","model":"m","output":[` + responsesFuncCallItem + `],"usage":` + responsesUsage + `}}` + "\n\n" +
		"data: [DONE]\n\n"
	meta := buildRespMeta(extractResp(body))
	b, _ := json.Marshal(meta)
	var got struct {
		ToolCalls []struct {
			Function struct {
				Name string `json:"name"`
				Args string `json:"arguments"`
			} `json:"function"`
		} `json:"tool_calls"`
	}
	if err := json.Unmarshal(b, &got); err != nil {
		t.Fatal(err)
	}
	if len(got.ToolCalls) != 1 {
		t.Fatalf("tool_calls = %d, want exactly 1: %s", len(got.ToolCalls), b)
	}
	args := got.ToolCalls[0].Function.Args
	var probe any
	if err := json.Unmarshal([]byte(args), &probe); err != nil {
		t.Errorf("arguments is not valid JSON (%v): %q", err, args)
	}
	if args != `{"city":"SG"}` {
		t.Errorf("arguments = %q, want {\"city\":\"SG\"}", args)
	}
}

// A refusal is the reply to that request. Its text sits in content[].refusal, not .text,
// and streams as response.refusal.delta. A pure refusal is status=completed, so it takes the
// extraction branch -- where, unhandled, it left resp_body empty and the refusal nowhere.
func TestResponsesAPIRefusalIsRecorded(t *testing.T) {
	for name, body := range map[string]string{
		"json": `{"id":"resp_rf","object":"response","status":"completed","model":"m","output":[` +
			responsesRefusalItem + `],"usage":` + responsesUsage + `}`,
		"stream": `data: {"type":"response.created","sequence_number":0,"response":{"id":"resp_rf","object":"response","status":"in_progress","model":"m","output":[]}}` + "\n\n" +
			`data: {"type":"response.refusal.delta","sequence_number":3,"delta":"I cannot help with that"}` + "\n\n" +
			`data: {"type":"response.completed","sequence_number":9,"response":{"id":"resp_rf","object":"response","status":"completed","model":"m","output":[` +
			responsesRefusalItem + `],"usage":` + responsesUsage + `}}` + "\n\n" + "data: [DONE]\n\n",
	} {
		if got := joinParts(extractResp(body).parts); got != "I cannot help with that" {
			t.Errorf("%s: content = %q, want the refusal text", name, got)
		}
	}
}

// An output item type we do not know (hosted tools: web_search_call, mcp_call, ...) must not
// be dropped on the floor. We cannot parse it, so the raw body has to be kept instead.
func TestResponsesAPIUnknownOutputItemKeepsRawBody(t *testing.T) {
	raw := `{"id":"resp_u","object":"response","status":"completed","model":"m","output":[` +
		`{"id":"ws_1","type":"web_search_call","status":"completed","action":{"type":"search","query":"sg weather"}}` +
		`],"usage":` + responsesUsage + `}`
	metaJSON := []byte(`{"ts":"2026-12-16T12:30:00+08:00","method":"POST","uri":"/v1/responses","status":200,"rt":1.0}`)
	m, _, err := assembleEntry(metaJSON, []byte(`{"model":"m","input":"hi"}`), []byte(raw), "127.0.0.1")
	if err != nil {
		t.Fatal(err)
	}
	if got, _ := m["resp_body"].(string); !strings.Contains(got, "web_search_call") {
		t.Errorf("resp_body lost the unparsed item: %q", got)
	}
	if _, ok := m["resp_meta"].(map[string]any); !ok {
		t.Errorf("no resp_meta alongside the raw body: %v", keysOf(m))
	}
}

// custom_tool_call is present in real agent traffic (measured: 1 in 38 sampled replies).
// It differs from function_call only in carrying "input" instead of "arguments", so it is
// mapped rather than left to the raw-body rescue -- these bodies run to megabytes.
func TestResponsesAPICustomToolCallIsMapped(t *testing.T) {
	item := `{"id":"ctc_1","type":"custom_tool_call","status":"completed","call_id":"call_ct",` +
		`"name":"run_python","input":"print(1)"}`
	raw := `{"id":"resp_c","object":"response","status":"completed","model":"m","output":[` +
		item + `],"usage":` + responsesUsage + `}`
	rf := extractResp(raw)
	// Observable proof that it was parsed rather than rescued: assembleEntry does not fall
	// back to storing the raw wire. (Asserting on the internal flag instead would stop the
	// suite compiling against the parent commit, hiding every other test's result.)
	metaJSON := []byte(`{"ts":"2026-12-16T12:30:00+08:00","method":"POST","uri":"/v1/responses","status":200,"rt":1.0}`)
	m, _, err := assembleEntry(metaJSON, []byte(`{"model":"m","input":"hi"}`), []byte(raw), "127.0.0.1")
	if err != nil {
		t.Fatal(err)
	}
	if got, _ := m["resp_body"].(string); got == raw {
		t.Errorf("fell back to the raw body although custom_tool_call is mapped")
	}
	b, _ := json.Marshal(buildRespMeta(rf))
	var got struct {
		ToolCalls []struct {
			ID       string `json:"id"`
			Function struct {
				Name string `json:"name"`
				Args string `json:"arguments"`
			} `json:"function"`
		} `json:"tool_calls"`
	}
	if err := json.Unmarshal(b, &got); err != nil {
		t.Fatal(err)
	}
	if len(got.ToolCalls) != 1 {
		t.Fatalf("tool_calls = %d, want 1: %s", len(got.ToolCalls), b)
	}
	tc := got.ToolCalls[0]
	if tc.ID != "call_ct" || tc.Function.Name != "run_python" || tc.Function.Args != "print(1)" {
		t.Errorf("tool_call = %+v, want call_ct/run_python/print(1)", tc)
	}
}

// A truncated capture is the dangerous case: the deltas still yield text, so the record
// looks whole, while the completed frame -- the ONLY one carrying usage, and the last on the
// wire -- is gone. Such a record must keep the raw body, otherwise a partial result is
// indistinguishable from a complete one.
func TestResponsesAPITruncatedStreamKeepsRawBody(t *testing.T) {
	raw := `data: {"type":"response.created","sequence_number":0,"response":{"id":"resp_cut","object":"response","status":"in_progress","model":"m","output":[]}}` + "\n\n" +
		`data: {"type":"response.output_text.delta","sequence_number":3,"delta":"hi"}` + "\n\n" +
		`data: {"type":"response.output_item.done","sequence_number":5,"item":` + responsesFuncCallItem + `}` + "\n\n"
	metaJSON := []byte(`{"ts":"2026-12-16T12:30:00+08:00","method":"POST","uri":"/v1/responses","status":200,"rt":9.0}`)
	m, _, err := assembleEntry(metaJSON, []byte(`{"model":"m","input":"hi"}`), []byte(raw), "127.0.0.1")
	if err != nil {
		t.Fatal(err)
	}
	body, _ := m["resp_body"].(string)
	if body != raw {
		t.Errorf("truncated stream did not keep the raw body; resp_body = %q", body)
	}
}

// ...but a stream that DID reach a terminal frame must not be flagged, or every healthy
// record would carry a redundant copy of the wire.
func TestResponsesAPICompleteStreamDoesNotKeepRawBody(t *testing.T) {
	raw := responsesStreamWithReasoning()
	metaJSON := []byte(`{"ts":"2026-12-16T12:30:00+08:00","method":"POST","uri":"/v1/responses","status":200,"rt":9.0}`)
	m, _, err := assembleEntry(metaJSON, []byte(`{"model":"m","input":"hi"}`), []byte(raw), "127.0.0.1")
	if err != nil {
		t.Fatal(err)
	}
	if body, _ := m["resp_body"].(string); body != "hello" {
		t.Errorf("resp_body = %q, want the extracted text \"hello\"", body)
	}
}

// A long stream is captured as head + gap marker + tail. The deltas on either side of
// the gap still yield text, but with the middle missing; the completed frame in the tail
// holds the whole reply. The record must keep the complete copy, not the stitched deltas.
func TestResponsesAPIHeadTailCaptureUsesCompletedOutput(t *testing.T) {
	full := "AAAA-middle-ZZZZ"
	item := `{"type":"message","id":"msg_1","status":"completed","role":"assistant","content":[{"type":"output_text","text":"` + full + `","annotations":[]}]}`
	raw := `data: {"type":"response.created","sequence_number":0,"response":{"id":"resp_cut","object":"response","status":"in_progress","model":"m","output":[]}}` + "\n\n" +
		`data: {"type":"response.output_text.delta","sequence_number":1,"delta":"AAAA"}` + "\n\n" +
		"\n[BODYLOG_TRUNCATED 3000000 BYTES MISSING IN MIDDLE]\n" +
		`data: {"type":"response.output_text.delta","sequence_number":9,"delta":"ZZZZ"}` + "\n\n" +
		`data: {"type":"response.completed","sequence_number":10,"response":{"id":"resp_cut","object":"response",` +
		`"status":"completed","model":"m","output":[` + item + `],"usage":` + responsesUsage + `}}` + "\n\n"
	metaJSON := []byte(`{"ts":"2026-12-16T12:30:00+08:00","method":"POST","uri":"/v1/responses","status":200,"rt":9.0}`)
	m, _, err := assembleEntry(metaJSON, []byte(`{"model":"m","input":"hi"}`), []byte(raw), "127.0.0.1")
	if err != nil {
		t.Fatal(err)
	}
	if body, _ := m["resp_body"].(string); body != full {
		t.Errorf("resp_body = %q, want the completed frame's full text %q", body, full)
	}
}

// The event type alone marks a response as finished. A backend whose response.completed
// frame leaves the nested status out must still get its output and usage recorded, not be
// flagged incomplete and fall back to storing the whole raw stream on every request.
func TestResponsesAPICompletedFrameWithoutStatus(t *testing.T) {
	raw := strings.Replace(responsesStream(), `"object":"response","status":"completed",`, `"object":"response",`, 1)
	if raw == responsesStream() {
		t.Fatal("fixture did not change: the completed frame no longer spells its status as expected")
	}
	metaJSON := []byte(`{"ts":"2026-12-16T12:30:00+08:00","method":"POST","uri":"/v1/responses","status":200,"rt":9.0}`)
	m, _, err := assembleEntry(metaJSON, []byte(`{"model":"m","input":"hi","stream":true}`), []byte(raw), "127.0.0.1")
	if err != nil {
		t.Fatal(err)
	}
	if body, _ := m["resp_body"].(string); body != "hello" {
		t.Errorf("resp_body = %q, want the extracted text, not the raw stream", body)
	}
	rm, _ := m["resp_meta"].(map[string]any)
	if fr, _ := rm["finish_reason"].(string); fr != "completed" {
		t.Errorf("finish_reason = %q, want completed (from the event type)", fr)
	}
	if u := extractUsage(m); u.prompt != 10883 || u.cached != 7168 {
		t.Errorf("usage = %+v, want prompt 10883 cached 7168", u)
	}
}
