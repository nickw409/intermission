package posters

import (
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/nickw409/intermission/api/internal/ratelimit"
)

// #85: a TMDB 429 pauses every upstream call (posters and details) for
// what Retry-After asks, within [upstreamPauseMin, upstreamPauseMax], or
// upstreamPauseDefault without a usable header. While paused, callers are
// treated as if the upstream limiter had refused them: placeholder or
// empty details, no-store, nothing remembered.
//
// #86: a movie whose fetch keeps meeting a busy TMDB (5xx, 408, 425) is
// remembered for busyTTL, then twice that, and so on up to negativeTTL; a
// success (or a lasting answer) starts it over. A 429 stays at busyTTL: the
// global pause handles it.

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
	drec := e.details("9")
	if d := decodeDetails(t, drec); !isEmptyDetails(d, 9) {
		t.Fatalf("details fetched during the pause: %+v", d)
	}
	if got := drec.Header().Get("Cache-Control"); got != "no-store" {
		t.Errorf("paused empty details Cache-Control %q, want no-store", got)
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
	if n := pauseLogs(e); n != 1 {
		t.Errorf("pause logged %d times, want once", n)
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
	// A success starts the backoff over: with the cached details gone and
	// TMDB busy again, the movie is remembered for busyTTL only.
	if err := os.Remove(filepath.Join(e.dir, "details", "7.json")); err != nil {
		t.Fatal(err)
	}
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

const pauseMessage = "pausing all TMDB requests"

// pauseLogs counts the log lines saying a pause started.
func pauseLogs(e *env) int { return strings.Count(e.Logs.String(), pauseMessage) }

// warnLogs counts WARN log lines (the access log writes INFO).
func warnLogs(e *env) int { return strings.Count(e.Logs.String(), `"level":"WARN"`) }

// movieBody is the fake TMDB answer for a TMDB id.
func movieBody(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimPrefix(r.URL.Path, "/3/movie/")
	w.Header().Set("Content-Type", "application/json")
	fmt.Fprintf(w, `{"id":%s,"overview":"Movie %s.","poster_path":"/p%s.jpg","credits":{"cast":[],"crew":[]}}`, id, id, id)
}

// Calls held back by the pause take no upstream token.
func TestPausedCallsTakeNoToken(t *testing.T) {
	clk := &testClock{t: time.Unix(clockStart, 0)}
	lim := ratelimit.NewGlobal(ratelimit.Config{Every: time.Hour, Burst: 3})
	e := detailsEnv(t, setup{key: testKey, now: clk.now, limiter: lim}, fellowship)
	e.tmdb.setAPI(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/3/movie/1007" {
			tooMany("10")(w, r)
			return
		}
		movieBody(w, r)
	})
	e.poster("7") // token 1
	for range 5 {
		e.poster("8")
		e.details("9")
	}
	clk.advance(11 * time.Second)
	if rec := e.poster("8"); !isPoster(rec, 8) { // token 2
		t.Fatal("poster 8: a paused call took an upstream token")
	}
	if d := decodeDetails(t, e.details("9")); deref(d.Overview) != "Movie 1009." { // token 3
		t.Fatalf("details 9: a paused call took an upstream token: %+v", d)
	}
}

// Calls held back by the pause take no lookup token either (and so make
// no movie lookup).
func TestPausedCallsTakeNoLookupToken(t *testing.T) {
	clk := &testClock{t: time.Unix(clockStart, 0)}
	lookup := ratelimit.NewGlobal(ratelimit.Config{Every: time.Hour, Burst: 3})
	e := detailsEnv(t, setup{key: testKey, now: clk.now, lookup: lookup}, fellowship)
	e.tmdb.setAPI(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/3/movie/1007" {
			tooMany("10")(w, r)
			return
		}
		movieBody(w, r)
	})
	e.poster("7") // lookup token 1
	for range 5 {
		if rec := e.poster("8"); rec.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("paused poster Cache-Control %q", rec.Header().Get("Cache-Control"))
		}
		if rec := e.details("9"); rec.Header().Get("Cache-Control") != "no-store" {
			t.Fatalf("paused details Cache-Control %q", rec.Header().Get("Cache-Control"))
		}
	}
	clk.advance(11 * time.Second)
	if rec := e.poster("8"); !isPoster(rec, 8) { // lookup token 2
		t.Fatal("poster 8: a paused call took a lookup token")
	}
	if d := decodeDetails(t, e.details("9")); deref(d.Overview) != "Movie 1009." { // lookup token 3
		t.Fatalf("details 9: a paused call took a lookup token: %+v", d)
	}
}

// A pause that starts while a poster fetch is between its API call and
// its image stops the image request; calls held back afterwards log
// nothing.
func TestPauseStopsInFlightFetch(t *testing.T) {
	clk := &testClock{t: time.Unix(clockStart, 0)}
	e := detailsEnv(t, setup{key: testKey, now: clk.now}, fellowship)
	e.tmdb.setAPI(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/3/movie/1007":
			tooMany("20")(w, r)
			return
		case "/3/movie/1008":
			e.poster("7") // starts the pause
		}
		movieBody(w, r)
	})
	rec := e.poster("8")
	if !isPlaceholder(rec) {
		t.Fatal("poster fetched although TMDB paused mid-fetch")
	}
	if got := rec.Header().Get("Cache-Control"); got != "no-store" {
		t.Errorf("Cache-Control %q, want no-store", got)
	}
	if n := e.tmdb.imgHits.Load(); n != 0 {
		t.Fatalf("%d image requests after the pause started", n)
	}
	warns := warnLogs(e)
	for range 5 {
		e.poster("10")
		e.details("11")
	}
	if n := warnLogs(e); n != warns {
		t.Errorf("%d warnings logged by calls held back by the pause", n-warns)
	}
	if n := pauseLogs(e); n != 1 {
		t.Errorf("pause logged %d times, want once", n)
	}
}

// A 429 that arrives while a pause runs extends it without logging again.
func TestSecond429LoggedOnce(t *testing.T) {
	clk := &testClock{t: time.Unix(clockStart, 0)}
	e := detailsEnv(t, setup{key: testKey, now: clk.now}, fellowship)
	e.tmdb.setAPI(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/3/movie/1007":
			tooMany("20")(w, r)
		case "/3/movie/1009":
			e.poster("7") // starts the pause
			tooMany("20")(w, r)
		default:
			movieBody(w, r)
		}
	})
	e.poster("9")
	if n := pauseLogs(e); n != 1 {
		t.Errorf("pause logged %d times, want once", n)
	}
}

// Many 429s at once, from posters and details: one pause, logged once, and
// no data race (run with -race).
func TestConcurrent429sOnePause(t *testing.T) {
	clk := &testClock{t: time.Unix(clockStart, 0)}
	e := detailsEnv(t, setup{key: testKey, now: clk.now}, fellowship)
	release := make(chan struct{})
	e.tmdb.setAPI(func(w http.ResponseWriter, r *http.Request) {
		<-release // let the requests pile up, then answer them all at once
		tooMany("20")(w, r)
	})
	// Posters 10-29 and details 30-49: fixture movies, none of them the 8
	// and 9 that pausedFor probes (a movie that got a 429 is remembered).
	const n = 40
	var wg sync.WaitGroup
	for id := 10; id < 30; id++ {
		wg.Add(2)
		go func() { defer wg.Done(); e.poster(strconv.Itoa(id)) }()
		go func() { defer wg.Done(); e.details(strconv.Itoa(id + 20)) }()
	}
	// Nothing is paused before the first answer, so every request reaches
	// TMDB; wait until all of them are there.
	deadline := time.Now().Add(10 * time.Second)
	for e.tmdb.apiHits.Load() < n && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	piled := e.tmdb.apiHits.Load()
	close(release)
	wg.Wait()
	if piled < n {
		t.Fatalf("only %d of %d requests reached TMDB before the deadline", piled, n)
	}
	if n := pauseLogs(e); n != 1 {
		t.Errorf("pause logged %d times, want once", n)
	}
	e.tmdb.setAPI(movieBody)
	pausedFor(t, e, clk, 20*time.Second)
}

// A 429 is handled by the global pause: it is remembered for the movie for
// busyTTL as before, but repeated 429s don't grow the movie's wait.
func TestRepeated429DoesNotBackOff(t *testing.T) {
	clk := &testClock{t: time.Unix(clockStart, 0)}
	e := newEnv(t, setup{key: testKey, now: clk.now})
	e.tmdb.setAPI(tooMany("1"))
	for i := range 5 {
		hits := e.tmdb.apiHits.Load()
		if rec := e.poster("7"); rec.Header().Get("Cache-Control") != "public, max-age=30" {
			t.Fatalf("429 %d: Cache-Control %q", i+1, rec.Header().Get("Cache-Control"))
		}
		if e.tmdb.apiHits.Load() != hits+1 {
			t.Fatalf("429 %d: TMDB not asked", i+1)
		}
		clk.advance(busyTTL - time.Second)
		e.poster("7")
		if e.tmdb.apiHits.Load() != hits+1 {
			t.Fatalf("429 %d: asked again within busyTTL", i+1)
		}
		clk.advance(time.Second)
	}
}

// 5xx, 5xx, 429, 5xx on one movie: the 429 waits busyTTL and leaves the
// streak alone (neither reset nor grown), so the next 5xx continues it.
func TestBusyStreakSurvives429(t *testing.T) {
	clk := &testClock{t: time.Unix(clockStart, 0)}
	e := newEnv(t, setup{key: testKey, now: clk.now})
	busy := func(w http.ResponseWriter, r *http.Request) { http.Error(w, "busy", http.StatusServiceUnavailable) }
	for i, step := range []struct {
		answer http.HandlerFunc
		wait   time.Duration
	}{
		{busy, busyTTL},
		{busy, 2 * busyTTL},
		{tooMany("1"), busyTTL},
		{busy, 4 * busyTTL},
	} {
		e.tmdb.setAPI(step.answer)
		hits := e.tmdb.apiHits.Load()
		e.poster("7")
		if e.tmdb.apiHits.Load() != hits+1 {
			t.Fatalf("answer %d: TMDB not asked", i+1)
		}
		clk.advance(step.wait - time.Second)
		e.poster("7")
		if e.tmdb.apiHits.Load() != hits+1 {
			t.Fatalf("answer %d: asked again within %v", i+1, step.wait-time.Second)
		}
		clk.advance(time.Second)
	}
	// And not longer: had the 429 grown the streak, this would wait 240 s.
	hits := e.tmdb.apiHits.Load()
	e.poster("7")
	if e.tmdb.apiHits.Load() != hits+1 {
		t.Fatal("the 5xx after the 429 waited longer than 120 s")
	}
}
