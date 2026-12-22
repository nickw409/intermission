package httpx

import (
	"bufio"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/nickw409/intermission/api/internal/app"
)

// scrape serves GET /metrics through h and returns the body, failing unless the
// response is a 200 in the Prometheus text format.
func scrape(t *testing.T, h http.Handler) string {
	t.Helper()
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, httptest.NewRequest("GET", "/metrics", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /metrics = %d: %s", rec.Code, rec.Body.String())
	}
	if ct := rec.Header().Get("Content-Type"); !strings.HasPrefix(ct, "text/plain") {
		t.Fatalf("Content-Type = %q, want the Prometheus text format", ct)
	}
	if cc := rec.Header().Get("Cache-Control"); cc != "no-store" {
		t.Fatalf("Cache-Control = %q, want no-store", cc)
	}
	return rec.Body.String()
}

// samples parses the exposition into "name{labels}" -> value, failing on any
// line that is neither a comment nor a sample.
func samples(t *testing.T, body string) map[string]float64 {
	t.Helper()
	out := map[string]float64{}
	sc := bufio.NewScanner(strings.NewReader(body))
	for sc.Scan() {
		line := sc.Text()
		if line == "" || strings.HasPrefix(line, "# HELP ") || strings.HasPrefix(line, "# TYPE ") {
			continue
		}
		i := strings.LastIndexByte(line, ' ')
		if i < 0 {
			t.Fatalf("bad sample line %q", line)
		}
		v, err := strconv.ParseFloat(line[i+1:], 64)
		if err != nil {
			t.Fatalf("bad value in %q: %v", line, err)
		}
		out[line[:i]] = v
	}
	return out
}

// newMetricsServer wires a mux the way serve() does (Register, then Wrap) but
// with its own metrics registry, so tests never share counts.
func newMetricsServer(t *testing.T, m *metrics, routes func(*http.ServeMux)) http.Handler {
	t.Helper()
	d := &app.Deps{Logger: slog.New(slog.NewTextHandler(io.Discard, nil))}
	mux := http.NewServeMux()
	registerWith(mux, d, m)
	routes(mux)
	return wrapWith(mux, d, m)
}

// The alert rules (deploy/alerts/intermission.yml) read exactly these series:
// SiteDown needs the scrape to succeed, High5xxRate the counter by code, and
// RecommendP99High the histogram by route with a 0.25 s bucket boundary.
func TestMetricsEndpointCountsRequestsByRouteAndCode(t *testing.T) {
	m := newMetrics()
	h := newMetricsServer(t, m, func(mux *http.ServeMux) {
		mux.HandleFunc("GET /api/recommend", func(w http.ResponseWriter, r *http.Request) {})
		mux.HandleFunc("GET /api/boom", func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusInternalServerError)
		})
		mux.HandleFunc("GET /api/panic", func(w http.ResponseWriter, r *http.Request) { panic("x") })
		mux.HandleFunc("GET /api/late-panic", func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("partial"))
			panic("after the header")
		})
		mux.HandleFunc("GET /api/dir/{id}/", func(w http.ResponseWriter, r *http.Request) {})
		mux.HandleFunc("GET /api/slow", func(w http.ResponseWriter, r *http.Request) { time.Sleep(20 * time.Millisecond) })
	})
	do := func(method, path string) {
		h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest(method, path, nil))
	}
	for _, path := range []string{"/api/recommend", "/api/recommend", "/api/boom", "/api/panic",
		"/api/late-panic", "/api/nope?q=secret42", "/api/dir/secret43", "/api/slow"} {
		do("GET", path)
	}
	do("HEAD", "/api/recommend")
	do("OPTIONS", "/api/recommend") // 405 from the mux, via the JSON fallback (a DELETE would meet CSRF first)

	body := scrape(t, h)
	got := samples(t, body)
	want := map[string]float64{
		`recs_api_http_requests_total{code="500",route="GET /api/boom"}`:                      1,
		`recs_api_http_requests_total{code="500",route="GET /api/panic"}`:                     1,
		`recs_api_http_requests_total{code="500",route="GET /api/late-panic"}`:                1,
		`recs_api_http_requests_total{code="404",route="unmatched"}`:                          1,
		`recs_api_http_requests_total{code="200",route="GET /api/recommend"}`:                 3, // incl. HEAD
		`recs_api_http_requests_total{code="405",route="unmatched"}`:                          1,
		`recs_api_http_requests_total{code="307",route="GET /api/dir/{id}/"}`:                 1,
		`recs_api_http_request_duration_seconds_count{route="GET /api/recommend"}`:            3,
		`recs_api_http_request_duration_seconds_bucket{route="GET /api/recommend",le="+Inf"}`: 3,
	}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("%s = %v, want %v", k, got[k], v)
		}
	}
	// 20 ms is 0.02 s: above 0.01, at or under 0.025 (and nowhere near +Inf, where a
	// millisecond or microsecond value would land).
	slow := func(le string) float64 {
		return got[`recs_api_http_request_duration_seconds_bucket{route="GET /api/slow",le="`+le+`"}`]
	}
	if slow("0.01") != 0 || slow("0.025") != 1 || slow("10") != 1 {
		t.Errorf("a 20 ms request: le=0.01 %v, le=0.025 %v, le=10 %v; want 0, 1, 1 (durations in seconds)",
			slow("0.01"), slow("0.025"), slow("10"))
	}
	// The handler returns at once, so all three land at or under 250 ms: this pins the unit
	// (seconds; milliseconds or microseconds would put them in +Inf and fire RecommendP99High).
	if v := got[`recs_api_http_request_duration_seconds_bucket{route="GET /api/recommend",le="0.25"}`]; v != 3 {
		t.Errorf("le=\"0.25\" bucket = %v, want 3 (RecommendP99High's threshold; durations in seconds)", v)
	}
	// Each request is observed once: per route, the counter total equals the histogram count.
	for k, v := range got {
		route, ok := strings.CutPrefix(k, "recs_api_http_request_duration_seconds_count{")
		if !ok {
			continue
		}
		var total float64
		for k2, v2 := range got {
			if strings.HasPrefix(k2, "recs_api_http_requests_total{") && strings.HasSuffix(k2, ","+route) {
				total += v2
			}
		}
		if total != v {
			t.Errorf("%s: requests_total sums to %v, histogram count is %v", route, total, v)
		}
	}
	if strings.Contains(body, "secret4") || strings.Contains(body, "/api/nope") {
		t.Errorf("a request path or query string reached a label:\n%s", body)
	}
	// Scrapes are not counted (they would dilute High5xxRate on a quiet site).
	if strings.Contains(scrape(t, h), `route="GET /metrics"`) {
		t.Errorf("scrapes of /metrics are counted")
	}
}

func TestMetricsHistogramBuckets(t *testing.T) {
	m := newMetrics()
	for _, s := range []float64{0.001, 0.2, 0.25, 0.3, 42} {
		m.observe("GET /x", 200, s)
	}
	got := samples(t, scrape(t, m.handler()))
	bucket := func(le string) float64 {
		k := `recs_api_http_request_duration_seconds_bucket{route="GET /x",le="` + le + `"}`
		v, ok := got[k]
		if !ok {
			t.Fatalf("missing %s", k)
		}
		return v
	}
	// le is inclusive: 0.25 s lands in the 0.25 bucket, not above it.
	for le, want := range map[string]float64{"0.005": 1, "0.1": 1, "0.25": 3, "0.5": 4, "10": 4, "+Inf": 5} {
		if v := bucket(le); v != want {
			t.Errorf("le=%s: %v, want %v", le, v, want)
		}
	}
	if s := got[`recs_api_http_request_duration_seconds_sum{route="GET /x"}`]; s < 42.75 || s > 42.7511 {
		t.Errorf("sum = %v, want 42.751", s)
	}
}

// The default registry is the one the real server uses, and /metrics is
// registered by Register, so the production wiring is covered too.
func TestRegisterServesDefaultMetrics(t *testing.T) {
	d := &app.Deps{Logger: slog.New(slog.NewTextHandler(io.Discard, nil))}
	mux := http.NewServeMux()
	Register(mux, d)
	h := Wrap(mux, d)
	h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", "/api/nope", nil))
	if got := samples(t, scrape(t, h)); got[`recs_api_http_requests_total{code="404",route="unmatched"}`] < 1 {
		t.Fatal("Register/Wrap do not share the default registry")
	}
}

// A request aborted with http.ErrAbortHandler (the handler gave up on the
// connection) is re-panicked for net/http and neither logged nor counted.
func TestMetricsSkipAbortedRequests(t *testing.T) {
	m := newMetrics()
	h := newMetricsServer(t, m, func(mux *http.ServeMux) {
		mux.HandleFunc("GET /api/abort", func(w http.ResponseWriter, r *http.Request) { panic(http.ErrAbortHandler) })
	})
	func() {
		defer func() {
			if v := recover(); v != http.ErrAbortHandler {
				t.Fatalf("recovered %v, want http.ErrAbortHandler re-panicked", v)
			}
		}()
		h.ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", "/api/abort", nil))
	}()
	if body := scrape(t, h); strings.Contains(body, "/api/abort") {
		t.Errorf("an aborted request was counted:\n%s", body)
	}
}
