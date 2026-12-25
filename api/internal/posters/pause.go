package posters

import (
	"context"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/nickw409/intermission/api/internal/reqid"
)

// When TMDB answers 429 Too Many Requests, every TMDB request stops for a
// while, not just the one movie's: the upstream limiter alone would keep
// sending at its full rate for other movies, straight into the limit. The
// pause is what Retry-After asks (seconds or an HTTP date), kept within
// [upstreamPauseMin, upstreamPauseMax], or upstreamPauseDefault when the
// header is missing or unreadable. While it lasts, posters and details
// answer as if the upstream limiter had refused them (errLimited: the
// placeholder or empty details, no-store, nothing remembered), and the
// pause is logged once when it starts, not for every refused call.
const (
	upstreamPauseDefault = 30 * time.Second
	upstreamPauseMax     = 60 * time.Second
	upstreamPauseMin     = time.Second
)

// parseRetryAfter turns a Retry-After value into a pause length. A
// non-negative integer is seconds; anything else must be an HTTP date. A
// value that is neither (including a negative or fractional number) gives
// upstreamPauseDefault; "0" or a past date gives upstreamPauseMin, as TMDB
// did just refuse us; a too-large or overflowing value gives
// upstreamPauseMax.
func parseRetryAfter(v string, now time.Time) time.Duration {
	v = strings.TrimSpace(v)
	var d time.Duration
	switch {
	case v == "":
		return upstreamPauseDefault
	case strings.Trim(v, "0123456789") == "":
		secs, err := strconv.ParseUint(v, 10, 64)
		// Only digits, so err means the number is out of range.
		if err != nil || secs > uint64(upstreamPauseMax/time.Second) {
			return upstreamPauseMax
		}
		d = time.Duration(secs) * time.Second
	default:
		t, err := http.ParseTime(v)
		if err != nil {
			return upstreamPauseDefault
		}
		d = t.Sub(now) // saturates rather than overflows
	}
	return min(max(d, upstreamPauseMin), upstreamPauseMax)
}

// upstreamPause is the time until which no TMDB request is sent.
type upstreamPause struct {
	mu    sync.Mutex
	until time.Time
}

// extend pauses until at least now+d; a running pause is never shortened.
// It reports whether this started a pause (none was running).
func (p *upstreamPause) extend(now time.Time, d time.Duration) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	started := !now.Before(p.until)
	if end := now.Add(d); end.After(p.until) {
		p.until = end
	}
	return started
}

// active reports whether TMDB requests are paused at now.
func (p *upstreamPause) active(now time.Time) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return now.Before(p.until)
}

// pauseUpstream pauses every TMDB request for d, logging only when a new
// pause starts.
func (h *handler) pauseUpstream(ctx context.Context, d time.Duration) {
	if h.pause.extend(h.now(), d) {
		h.logger.WarnContext(ctx, "posters: TMDB answered 429, pausing all TMDB requests",
			"request_id", reqid.FromContext(ctx), "pause_seconds", int(d/time.Second))
	}
}

// allowUpstream reports whether one TMDB exchange may start now: no pause
// is running and the upstream limiter has a token. A paused call takes no
// token.
func (h *handler) allowUpstream() bool {
	if h.pause.active(h.now()) {
		return false
	}
	allowed, _ := h.limiter.Allow()
	return allowed
}
