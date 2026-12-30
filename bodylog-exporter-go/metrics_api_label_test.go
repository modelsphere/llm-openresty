package main

import (
	"testing"

	"github.com/prometheus/client_golang/prometheus"
	dto "github.com/prometheus/client_model/go"
)

// finishReasonByAPI returns bodylog_finish_reason_total keyed by "<api>/<finish_reason>".
// An API with no finish_reason of its own puts every one of its healthy responses in the
// "none" bucket; without this label that traffic cannot be told apart from a stream the
// engine cut short, and an alert on "none" fires on both.
func finishReasonByAPI(t *testing.T, reg *prometheus.Registry) map[string]float64 {
	t.Helper()
	fams, err := reg.Gather()
	if err != nil {
		t.Fatal(err)
	}
	out := map[string]float64{}
	for _, f := range fams {
		if f.GetName() != "bodylog_finish_reason_total" {
			continue
		}
		for _, m := range f.GetMetric() {
			var api, reason string
			var seenAPI bool
			for _, l := range m.GetLabel() {
				switch l.GetName() {
				case "api":
					api, seenAPI = l.GetValue(), true
				case "finish_reason":
					reason = l.GetValue()
				}
			}
			if !seenAPI {
				t.Fatalf("bodylog_finish_reason_total has no api label; labels = %v", labelNames(m))
			}
			out[api+"/"+reason] += m.GetCounter().GetValue()
		}
	}
	return out
}

func labelNames(m *dto.Metric) []string {
	var out []string
	for _, l := range m.GetLabel() {
		out = append(out, l.GetName())
	}
	return out
}

// Two records that both carry no finish_reason are not the same event, and the api label is
// what separates them. The exporter cannot know why the field is empty -- it files what the
// listener handed it -- so it has to keep them apart by API instead of merging them. Both
// cases exist: a listener older than bodylog/v0.1.21 stores no finish_reason for the
// Responses API (f34b7d1 fixed that by reading response.status), and /v1/messages has none
// to this day, its Anthropic stop_reason being stored under its own resp_meta key and never
// copied across.
func TestFinishReasonCarriesAPILabel(t *testing.T) {
	reg := prometheus.NewRegistry()
	m := newMetrics(reg)
	tl := &tailer{m: m}

	line := func(uri, finish string) string {
		return `{"ts":"2026-12-30T04:00:00Z","ts_end":"2026-12-30T04:00:01Z","request_id":"r",` +
			`"method":"POST","uri":"` + uri + `","stream":true,"status":200,` +
			`"backend":"10.0.0.4:8050","model":"m","finish_reason":"` + finish +
			`","frt":0.5,"lct":1.0,"rt":1.5,"completion_tokens":10}`
	}

	tl.handleLine([]byte(line("/a-route/v1/responses", "") + "\n"))
	tl.handleLine([]byte(line("/a-route/v1/chat/completions", "") + "\n"))
	tl.handleLine([]byte(line("/a-route/v1/chat/completions", "stop") + "\n"))

	got := finishReasonByAPI(t, reg)
	if got["/v1/responses/none"] != 1 {
		t.Fatalf("/v1/responses none = %v, want 1 -- %v", got["/v1/responses/none"], got)
	}
	if got["/v1/chat/completions/none"] != 1 {
		t.Fatalf("/v1/chat/completions none = %v, want 1 -- %v", got["/v1/chat/completions/none"], got)
	}
	if got["/v1/chat/completions/stop"] != 1 {
		t.Fatalf("/v1/chat/completions stop = %v, want 1 -- %v", got["/v1/chat/completions/stop"], got)
	}
}

// A request that is not a POST did not use a generation API, whatever its path ends in.
// bodylog_generation_requests_total already excludes it; the api label must agree, or the
// two metrics disagree about what "/v1/chat/completions" counts.
func TestAPILabelRequiresPost(t *testing.T) {
	reg := prometheus.NewRegistry()
	m := newMetrics(reg)
	tl := &tailer{m: m}

	rec := func(method string) string {
		return `{"ts":"2026-12-30T04:00:00Z","ts_end":"2026-12-30T04:00:01Z","request_id":"r",` +
			`"method":"` + method + `","uri":"/a-route/v1/chat/completions","stream":true,` +
			`"status":200,"backend":"10.0.0.4:8050","model":"m","finish_reason":"",` +
			`"frt":0.5,"lct":1.0,"rt":1.5}`
	}
	tl.handleLine([]byte(rec("GET") + "\n"))
	tl.handleLine([]byte(rec("POST") + "\n"))

	got := finishReasonByAPI(t, reg)
	if got[apiOther+"/none"] != 1 {
		t.Errorf("GET should be %q, got map %v", apiOther, got)
	}
	if got["/v1/chat/completions/none"] != 1 {
		t.Errorf("POST should be /v1/chat/completions, got map %v", got)
	}
}

// The label value must stay bounded: it is attached to a counter that already carries
// service, route, backend and model, so an unbounded value multiplies all of them. A
// request path is unbounded -- it carries the route prefix and any query string -- so the
// label reports which generation API was used, and nothing else.
func TestAPILabelIsBounded(t *testing.T) {
	cases := []struct{ uri, want string }{
		{"/v1/chat/completions", "/v1/chat/completions"},
		{"/a-route/v1/chat/completions", "/v1/chat/completions"},
		{"/a-route/v1/responses", "/v1/responses"},
		{"/v1/messages", "/v1/messages"},
		{"/v1/completions", "/v1/completions"},
		{"/generate", "/generate"},
		{"/a-route/v1/chat/completions?stream=true", "/v1/chat/completions"},
		{"/_route_debug", apiOther},
		{"/healthz", apiOther},
		{"", apiOther},
		{"not a uri", apiOther},
	}
	for _, c := range cases {
		if got := apiLabel(c.uri); got != c.want {
			t.Errorf("apiLabel(%q) = %q, want %q", c.uri, got, c.want)
		}
	}
}
