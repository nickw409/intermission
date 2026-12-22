package httpx

// Request metrics for Prometheus, served at GET /metrics. It shares recs-api's
// one listener (8081) with the API: what keeps it private is that Caddy refuses
// /metrics from outside (deploy/Caddyfile, tested by deploy/tests/check_edge.sh)
// and that 8081 is published nowhere, so only containers on recs-api's Docker
// networks (Prometheus, on backend) can read it.
//
// The alert rules in deploy/alerts/intermission.yml read:
//
//	recs_api_http_requests_total{route, code}              counter
//	recs_api_http_request_duration_seconds{route}          histogram
//
// route is the ServeMux pattern that matched ("GET /api/movies/{movieId}") or
// "unmatched", so its values are bounded by the registered routes and never
// carry IDs or query strings (a trailing-slash redirect keeps the registered
// pattern too). code is the response status. Prometheus's own scrapes are not
// counted: at one every 15 s they would swamp a quiet site's traffic and dilute
// High5xxRate's error ratio. The Go runtime and
// process collectors add memory, goroutine and file-descriptor gauges.

import (
	"net/http"
	"strconv"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/collectors"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

// metricsRoute is the pattern of the scrape endpoint, whose requests are not counted.
const metricsRoute = "GET /metrics"

// durationBuckets are the histogram's upper bounds in seconds. 0.25 must stay
// a boundary: RecommendP99High alerts on p99 > 250 ms, and histogram_quantile
// is only exact at a bucket boundary.
var durationBuckets = []float64{0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10}

// metrics is one registry with the request metrics. Its own registry (not the
// client library's global one) keeps tests independent.
type metrics struct {
	reg       *prometheus.Registry
	requests  *prometheus.CounterVec
	durations *prometheus.HistogramVec
}

func newMetrics() *metrics {
	m := &metrics{
		reg: prometheus.NewRegistry(),
		requests: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "recs_api_http_requests_total",
			Help: "HTTP requests handled, by matched route pattern and status code.",
		}, []string{"route", "code"}),
		durations: prometheus.NewHistogramVec(prometheus.HistogramOpts{
			Name:    "recs_api_http_request_duration_seconds",
			Help:    "Time to serve a request, by matched route pattern.",
			Buckets: durationBuckets,
		}, []string{"route"}),
	}
	m.reg.MustRegister(m.requests, m.durations,
		collectors.NewGoCollector(),
		collectors.NewProcessCollector(collectors.ProcessCollectorOpts{}))
	return m
}

// defaultMetrics is the registry that Register and Wrap share in the server.
var defaultMetrics = newMetrics()

// observe records one finished request.
func (m *metrics) observe(route string, code int, seconds float64) {
	m.requests.WithLabelValues(route, strconv.Itoa(code)).Inc()
	m.durations.WithLabelValues(route).Observe(seconds)
}

// handler serves the registry in the format the scraper asks for.
func (m *metrics) handler() http.Handler {
	h := promhttp.HandlerFor(m.reg, promhttp.HandlerOpts{})
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		h.ServeHTTP(w, r)
	})
}
