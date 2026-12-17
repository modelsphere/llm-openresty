package main

import (
	"encoding/json"
	"testing"

	"github.com/prometheus/client_golang/prometheus"
)

// /v1/responses is a generation endpoint. It was missing from the whitelist, so even after
// the listener learned to parse its usage, every bodylog_generation_* metric -- requests,
// prompt/completion/cached tokens, TTFT, decode rate -- still excluded this traffic
// (issue #41). The unconditional bodylog_*_tokens_total families sit outside the whitelist
// and recover on their own once the listener fills the fields in.
func TestGenerationRequestAcceptsResponsesAPI(t *testing.T) {
	for _, tc := range []struct {
		method, uri string
		want        bool
	}{
		{"POST", "/v1/responses", true},
		{"POST", "/kimi-k31-pro/v1/responses", true},
		{"POST", "/v1/responses?store=false", true},
		{"GET", "/v1/responses", false},
		{"POST", "/v1/responses/extra", false},
	} {
		if got := generationRequest(detailRecord{Method: tc.method, URI: tc.uri}); got != tc.want {
			t.Errorf("%s %s = %v, want %v", tc.method, tc.uri, got, tc.want)
		}
	}
}

// End to end through observe(): a Responses API record with usage must move the generation
// counters, not just the legacy HTTP ones.
func TestGenerationCountersIncludeResponsesAPI(t *testing.T) {
	reg := prometheus.NewRegistry()
	m := newMetrics(reg)
	raw := `{"method":"POST","uri":"/v1/responses","status":200,"backend":"10.0.0.1:8080",` +
		`"model":"kimi-k3.1-pro","prompt_tokens":10883,"completion_tokens":293,"cached_tokens":7168}`
	var d detailRecord
	if err := json.Unmarshal([]byte(raw), &d); err != nil {
		t.Fatal(err)
	}
	m.observe(d)
	for metric, want := range map[string]float64{
		"bodylog_generation_requests_total":          1,
		"bodylog_generation_prompt_tokens_total":     10883,
		"bodylog_generation_completion_tokens_total": 293,
		"bodylog_generation_cached_tokens_total":     7168,
	} {
		if got := counterSum(t, reg, metric); got != want {
			t.Errorf("%s = %v, want %v", metric, got, want)
		}
	}
}
