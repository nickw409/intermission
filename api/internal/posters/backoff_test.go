package posters

import (
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"testing"
	"time"
)

// #85: a TMDB 429 pauses every upstream call (posters and details) for
// what Retry-After asks, within [upstreamPauseMin, upstreamPauseMax], or
// upstreamPauseDefault without a usable header. While paused, callers are
// treated as if the upstream limiter had refused them: placeholder or
// empty details, no-store, nothing remembered.
//
// #86: a movie whose fetch keeps meeting a busy TMDB is remembered for
// busyTTL, then twice that, and so on up to negativeTTL; a success (or a
// lasting answer) starts it over.

const clockStart = 1_800_000_000

// tooMany answers 429 with Retry-After set to retry ("" sends none).
func tooMany(retry string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if retry != "" {
			w.Header().Set("Retry-After", retry)
		}
		http.Error(w, "slow down", http.StatusTooManyRequests)
	}
}

// pausedFor checks that after the 429 every other movie is held back for
// exactly want: no TMDB request, a no-store placeholder, then a fetch once
// the pause is over.
func pausedFor(t *testing.T, e *env, clk *testClock, want time.Duration) {
	t.Helper()
	hits := e.tmdb.apiHits.Load() + e.tmdb.imgHits.Load()
	clk.advance(want - time.Second)
	rec := e.poster("8")
	if !isPlaceholder(rec) {
		t.Fatalf("poster fetched %v into a %v pause", want-time.Second, want)
	}
	if got := rec.Header().Get("Cache-Control"); got != "no-store" {
		t.Errorf("paused placeholder Cache-Control %q, want no-store", got)
	}
	if d := decodeDetails(t, e.details("9")); !isEmptyDetails(d, 9) {
		t.Fatalf("details fetched during the pause: %+v", d)
	}
	if got := e.tmdb.apiHits.Load() + e.tmdb.imgHits.Load(); got != hits {
		t.Fatalf("%d TMDB requests during the pause", got-hits)
	}
	clk.advance(2 * time.Second)
	if rec := e.poster("8"); !isPoster(rec, 8) {
		t.Fatalf("no poster after the %v pause (paused answer was remembered?)", want)
	}
	if d := decodeDetails(t, e.details("9")); deref(d.Overview) != "Movie 1009." {
		t.Fatalf("no details after the %v pause: %+v", want, d)
	}
}

// pauseEnv is a details env whose API answers 429 (with retry) for
// TMDB id 1007 only, and the usual fake data otherwise.
func pauseEnv(t *testing.T, retry func(now time.Time) string) (*env, *testClock) {
	t.Helper()
	clk := &testClock{t: time.Unix(clockStart, 0)}
	e := detailsEnv(t, setup{key: testKey, now: clk.now}, func(id string) string {
		return fmt.Sprintf(`{"id":%s,"overview":"Movie %s.","poster_path":"/p%s.jpg","credits":{"cast":[],"crew":[]}}`, id, id, id)
	})
	ok := e.tmdb.apiHandler
	e.tmdb.setAPI(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/3/movie/1007" {
			tooMany(retry(clk.now()))(w, r)
			return
		}
		ok(w, r)
	})
	return e, clk
}

func TestUpstream429PausesEveryMovie(t *testing.T) {
	e, clk := pauseEnv(t, func(time.Time) string { return "20" })
	if rec := e.poster("7"); !isPlaceholder(rec) {
		t.Fatal("429 gave a poster")
	}
	pausedFor(t, e, clk, 20*time.Second)
	if e.Logs.String() == "" {
		t.Error("pause not logged")
	}
}

func TestUpstream429FromDetailsPausesPosters(t *testing.T) {
	e, clk := pauseEnv(t, func(time.Time) string { return "15" })
	e.details("7")
	pausedFor(t, e, clk, 15*time.Second)
}

func TestUpstream429FromImageHostPauses(t *testing.T) {
	clk := &testClock{t: time.Unix(clockStart, 0)}
	e := detailsEnv(t, setup{key: testKey, now: clk.now}, fellowship)
	ok := e.tmdb.imgHandler
	e.tmdb.setImg(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/t/p/w342/p1007.jpg" {
			tooMany("12")(w, r)
			return
		}
		ok(w, r)
	})
	e.poster("7")
	pausedFor(t, e, clk, 12*time.Second)
}

func TestUpstream429RetryAfterDate(t *testing.T) {
	e, clk := pauseEnv(t, func(now time.Time) string {
		return now.Add(45 * time.Second).UTC().Format(http.TimeFormat)
	})
	e.poster("7")
	pausedFor(t, e, clk, 45*time.Second)
}

func TestUpstream429PauseCapped(t *testing.T) {
	for name, retry := range map[string]func(time.Time) string{
		"an hour":   func(time.Time) string { return "3600" },
		"overflows": func(time.Time) string { return "99999999999999999999999" },
		"date next year": func(now time.Time) string {
			return now.AddDate(1, 0, 0).UTC().Format(http.TimeFormat)
		},
	} {
		t.Run(name, func(t *testing.T) {
			e, clk := pauseEnv(t, retry)
			e.poster("7")
			pausedFor(t, e, clk, upstreamPauseMax)
		})
	}
}

func TestUpstream429PauseDefault(t *testing.T) {
	for _, retry := range []string{"", "soon", "-5", "1.5", "Mon, 32 Foo 2026 99:00:00 GMT"} {
		t.Run(strconv.Quote(retry), func(t *testing.T) {
			e, clk := pauseEnv(t, func(time.Time) string { return retry })
			e.poster("7")
			pausedFor(t, e, clk, upstreamPauseDefault)
		})
	}
}

func TestUpstream429PauseFloor(t *testing.T) {
	for name, retry := range map[string]func(time.Time) string{
		"zero":      func(time.Time) string { return "0" },
		"past date": func(now time.Time) string { return now.Add(-time.Hour).UTC().Format(http.TimeFormat) },
	} {
		t.Run(name, func(t *testing.T) {
			e, clk := pauseEnv(t, retry)
			e.poster("7")
			pausedFor(t, e, clk, upstreamPauseMin)
		})
	}
}

func TestParseRetryAfter(t *testing.T) {
	now := time.Unix(clockStart, 0)
	for v, want := range map[string]time.Duration{
		"":                     upstreamPauseDefault,
		"  ":                   upstreamPauseDefault,
		"abc":                  upstreamPauseDefault,
		"-1":                   upstreamPauseDefault,
		"+5":                   upstreamPauseDefault,
		"0x10":                 upstreamPauseDefault,
		"0":                    upstreamPauseMin,
		"1":                    time.Second,
		" 7 ":                  7 * time.Second,
		"59":                   59 * time.Second,
		"60":                   upstreamPauseMax,
		"61":                   upstreamPauseMax,
		"86400":                upstreamPauseMax,
		"18446744073709551616": upstreamPauseMax, // overflows int64 and uint64
		now.Add(10 * time.Second).UTC().Format(http.TimeFormat): 10 * time.Second,
		now.Add(-time.Second).UTC().Format(http.TimeFormat):     upstreamPauseMin,
		now.Add(48 * time.Hour).UTC().Format(http.TimeFormat):   upstreamPauseMax,
	} {
		if got := parseRetryAfter(v, now); got != want {
			t.Errorf("Retry-After %q: %v, want %v", v, got, want)
		}
	}
}

// A second 429 (from a request already in flight) never shortens a pause
// already running, and only the start of a pause reports as new (so it is
// logged once, not for every 429).
func TestUpstreamPauseNeverShortened(t *testing.T) {
	now := time.Unix(clockStart, 0)
	var p upstreamPause
	if p.active(now) {
		t.Fatal("paused before any 429")
	}
	if !p.extend(now, 50*time.Second) {
		t.Fatal("first pause not reported as new")
	}
	if p.extend(now.Add(time.Second), 5*time.Second) {
		t.Fatal("a running pause reported as new")
	}
	if !p.active(now.Add(50*time.Second - time.Nanosecond)) {
		t.Fatal("pause shortened by a later, shorter Retry-After")
	}
	if p.active(now.Add(50 * time.Second)) {
		t.Fatal("still paused at its end")
	}
	// A longer one extends it.
	p.extend(now.Add(40*time.Second), 30*time.Second)
	if !p.active(now.Add(69*time.Second)) || p.active(now.Add(70*time.Second)) {
		t.Fatal("pause not extended to the later end")
	}
	if !p.extend(now.Add(80*time.Second), time.Second) {
		t.Fatal("pause after the last one ended not reported as new")
	}
}

// #86: repeated busy answers back off per movie, up to negativeTTL.
func TestPosterBusyBacksOff(t *testing.T) {
	clk := &testClock{t: time.Unix(clockStart, 0)}
	e := newEnv(t, setup{key: testKey, now: clk.now})
	ok := e.tmdb.apiHandler
	busy := func(w http.ResponseWriter, r *http.Request) { http.Error(w, "busy", http.StatusServiceUnavailable) }
	e.tmdb.setAPI(busy)

	steps := []time.Duration{busyTTL, 2 * busyTTL, 4 * busyTTL, 8 * busyTTL, 16 * busyTTL, negativeTTL, negativeTTL, negativeTTL}
	if 16*busyTTL <= negativeTTL/2 || 16*busyTTL >= negativeTTL {
		t.Fatalf("steps assume busyTTL %v, negativeTTL %v", busyTTL, negativeTTL)
	}
	for i, want := range steps {
		hits := e.tmdb.apiHits.Load()
		if rec := e.poster("7"); !isPlaceholder(rec) {
			t.Fatalf("failure %d: poster", i+1)
		}
		if e.tmdb.apiHits.Load() != hits+1 {
			t.Fatalf("failure %d: TMDB not asked", i+1)
		}
		clk.advance(want - time.Second)
		rec := e.poster("7")
		if e.tmdb.apiHits.Load() != hits+1 {
			t.Fatalf("failure %d: asked TMDB again after %v, want a wait of %v", i+1, want-time.Second, want)
		}
		// The browser is never told to keep it past the entry.
		if got := rec.Header().Get("Cache-Control"); got != "public, max-age=1" {
			t.Errorf("failure %d: remembered Cache-Control %q", i+1, got)
		}
		clk.advance(time.Second)
	}

	// A success starts the backoff over.
	e.tmdb.setAPI(ok)
	if rec := e.poster("7"); !isPoster(rec, 7) {
		t.Fatal("no poster once TMDB recovered")
	}
	// Drop the cached poster so the next request goes to TMDB again.
	if err := os.Remove(filepath.Join(e.dir, "7.jpg")); err != nil {
		t.Fatal(err)
	}
	e.tmdb.setAPI(busy)
	e.poster("7")
	hits := e.tmdb.apiHits.Load()
	clk.advance(busyTTL)
	e.poster("7")
	if e.tmdb.apiHits.Load() != hits+1 {
		t.Fatal("backoff not reset by a success")
	}
}

func TestDetailsBusyBacksOff(t *testing.T) {
	clk := &testClock{t: time.Unix(clockStart, 0)}
	e := detailsEnv(t, setup{key: testKey, now: clk.now}, fellowship)
	ok := e.tmdb.apiHandler
	e.tmdb.setAPI(func(w http.ResponseWriter, r *http.Request) { http.Error(w, "busy", http.StatusBadGateway) })
	for i, want := range []time.Duration{busyTTL, 2 * busyTTL, 4 * busyTTL} {
		hits := e.tmdb.apiHits.Load()
		e.details("7")
		clk.advance(want - time.Second)
		e.details("7")
		if e.tmdb.apiHits.Load() != hits+1 {
			t.Fatalf("failure %d: want one TMDB request in %v", i+1, want-time.Second)
		}
		clk.advance(time.Second)
	}
	e.tmdb.setAPI(ok)
	if d := decodeDetails(t, e.details("7")); deref(d.Overview) != "Movie 1007." {
		t.Fatalf("%+v", d)
	}
	// A success starts the backoff over: once the cached details go stale
	// and TMDB is busy again, the movie is remembered for busyTTL only.
	clk.advance(detailsTTL + time.Second)
	e.tmdb.setAPI(func(w http.ResponseWriter, r *http.Request) { http.Error(w, "busy", http.StatusBadGateway) })
	e.details("7")
	hits := e.tmdb.apiHits.Load()
	clk.advance(busyTTL)
	e.details("7")
	if e.tmdb.apiHits.Load() != hits+1 {
		t.Fatal("backoff not reset by a success")
	}
}

// A lasting answer ("no poster") also ends a busy streak: if the movie
// later meets a busy TMDB again, it starts at busyTTL.
func TestNegCacheBusyStreak(t *testing.T) {
	clk := &testClock{t: time.Unix(clockStart, 0)}
	n := newNegCache(10, negativeTTL, clk.now)
	for _, want := range []time.Duration{busyTTL, 2 * busyTTL, 4 * busyTTL} {
		if got := n.addBusy(1, busyTTL); got != want {
			t.Fatalf("addBusy %v, want %v", got, want)
		}
		if left, _ := n.remaining(1); left != want {
			t.Fatalf("remaining %v, want %v", left, want)
		}
		clk.advance(want)
	}
	n.forget(1)
	if n.has(1) {
		t.Fatal("forget kept the entry")
	}
	if got := n.addBusy(1, busyTTL); got != busyTTL {
		t.Fatalf("after forget: %v", got)
	}
	n.addBusy(1, busyTTL)
	n.add(1)
	if got := n.addBusy(1, busyTTL); got != busyTTL {
		t.Fatalf("after a lasting answer: %v", got)
	}

	// A streak fades: a movie not failing again for negativeTTL after its
	// entry ran out starts over.
	n.addBusy(2, busyTTL)
	clk.advance(busyTTL)
	n.addBusy(2, busyTTL)
	clk.advance(2*busyTTL + negativeTTL + time.Second)
	if got := n.addBusy(2, busyTTL); got != busyTTL {
		t.Fatalf("stale streak kept: %v", got)
	}
}

func TestNegCacheBusyStreakCapped(t *testing.T) {
	clk := &testClock{t: time.Unix(clockStart, 0)}
	n := newNegCache(10, negativeTTL, clk.now)
	for i := range 200 { // a shift by 200 would overflow
		got := n.addBusy(1, busyTTL)
		if got <= 0 || got > negativeTTL {
			t.Fatalf("failure %d: %v", i+1, got)
		}
		clk.advance(got)
	}
	if got := n.addBusy(1, busyTTL); got != negativeTTL {
		t.Fatalf("after 200 failures: %v, want negativeTTL", got)
	}
	if left, _ := n.remaining(1); left != negativeTTL {
		t.Fatalf("remaining %v, want negativeTTL", left)
	}
}

// Busy streaks are bounded like the entries themselves.
func TestNegCacheBusyStreaksBounded(t *testing.T) {
	clk := &testClock{t: time.Unix(clockStart, 0)}
	n := newNegCache(3, negativeTTL, clk.now)
	for id := int64(1); id <= 100; id++ {
		n.addBusy(id, busyTTL)
	}
	if n.len() != 3 || n.streaks() != 3 {
		t.Fatalf("len %d, streaks %d, want 3 and 3", n.len(), n.streaks())
	}
	for id := int64(1); id <= 100; id++ {
		n.forget(id)
	}
	if n.len() != 0 || n.streaks() != 0 {
		t.Fatalf("after forget: len %d, streaks %d", n.len(), n.streaks())
	}
}
