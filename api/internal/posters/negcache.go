package posters

import (
	"container/list"
	"sync"
	"time"
)

// negCache remembers, for a short time, movie IDs that have no poster to
// fetch: unknown to recs-model, no TMDB id, no TMDB poster, or a failed
// TMDB fetch. Those requests get the placeholder without another lookup.
// It holds at most max IDs; the oldest additions go first.
//
// It also counts, per movie, how many fetches in a row met a busy TMDB
// (5xx, 408 or 425; a 429 pauses all of TMDB instead; see addBusy), so a movie that keeps failing is retried less
// and less often. Those counts are bounded by max too, oldest-updated
// first.
type negCache struct {
	mu    sync.Mutex
	ttl   time.Duration
	max   int
	now   func() time.Time
	until map[int64]*list.Element // values are *negItem
	order *list.List              // front = oldest addition

	busy      map[int64]*list.Element // values are *busyItem
	busyOrder *list.List              // front = oldest update
}

type negItem struct {
	id      int64
	expires time.Time
}

// busyItem is one movie's run of busy failures: how many, and when the
// entry the last one added runs out.
type busyItem struct {
	id      int64
	streak  int
	expires time.Time
}

// maxBusyStreak caps a streak's count; the wait stops growing long
// before (it reaches the cache's ttl after a few doublings).
const maxBusyStreak = 32

func newNegCache(limit int, ttl time.Duration, now func() time.Time) *negCache {
	if now == nil {
		now = time.Now
	}
	return &negCache{
		ttl: ttl, max: max(limit, 1), now: now,
		until: map[int64]*list.Element{}, order: list.New(),
		busy: map[int64]*list.Element{}, busyOrder: list.New(),
	}
}

// has reports whether id is remembered and not yet expired.
func (n *negCache) has(id int64) bool {
	_, ok := n.remaining(id)
	return ok
}

// add remembers id for the cache's ttl: a lasting answer, which also ends
// any busy streak.
func (n *negCache) add(id int64) {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.dropStreakLocked(id)
	n.addLocked(id, n.ttl, n.now())
}

// addBusy remembers id after a fetch that met a busy TMDB, and returns for
// how long: base for the first failure in a row, then twice the previous
// wait, at most the cache's ttl. A streak ends with forget (a success) or
// add (a lasting answer), and fades if the movie doesn't fail again within
// ttl of its last entry running out.
func (n *negCache) addBusy(id int64, base time.Duration) time.Duration {
	n.mu.Lock()
	defer n.mu.Unlock()
	now := n.now()
	streak := 1
	if el, ok := n.busy[id]; ok {
		if b := el.Value.(*busyItem); now.Sub(b.expires) <= n.ttl {
			streak = min(b.streak+1, maxBusyStreak)
		}
		n.dropStreakLocked(id)
	}
	ttl := min(base, n.ttl)
	for i := 1; i < streak && ttl < n.ttl; i++ {
		ttl *= 2
	}
	ttl = min(ttl, n.ttl)
	n.addLocked(id, ttl, now)
	n.busy[id] = n.busyOrder.PushBack(&busyItem{id: id, streak: streak, expires: now.Add(ttl)})
	for n.busyOrder.Len() > n.max {
		n.dropStreakLocked(n.busyOrder.Front().Value.(*busyItem).id)
	}
	return ttl
}

// forget drops id and its busy streak: its fetch succeeded.
func (n *negCache) forget(id int64) {
	n.mu.Lock()
	defer n.mu.Unlock()
	if el, ok := n.until[id]; ok {
		n.order.Remove(el)
		delete(n.until, id)
	}
	n.dropStreakLocked(id)
}

func (n *negCache) dropStreakLocked(id int64) {
	if el, ok := n.busy[id]; ok {
		n.busyOrder.Remove(el)
		delete(n.busy, id)
	}
}

// streaks returns the number of busy streaks held.
func (n *negCache) streaks() int {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.busyOrder.Len()
}

// remaining reports whether id is remembered and, if so, for how much
// longer.
func (n *negCache) remaining(id int64) (time.Duration, bool) {
	n.mu.Lock()
	defer n.mu.Unlock()
	el, ok := n.until[id]
	if !ok {
		return 0, false
	}
	left := el.Value.(*negItem).expires.Sub(n.now())
	if left <= 0 {
		n.order.Remove(el)
		delete(n.until, id)
		return 0, false
	}
	return left, true
}

// addFor remembers id for ttl. Entries are dropped oldest-added first when
// the cache is full, whatever their ttl.
func (n *negCache) addFor(id int64, ttl time.Duration) {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.addLocked(id, ttl, n.now())
}

func (n *negCache) addLocked(id int64, ttl time.Duration, now time.Time) {
	if el, ok := n.until[id]; ok {
		n.order.Remove(el)
	}
	n.until[id] = n.order.PushBack(&negItem{id: id, expires: now.Add(ttl)})
	for n.order.Len() > n.max {
		oldest := n.order.Front()
		n.order.Remove(oldest)
		delete(n.until, oldest.Value.(*negItem).id)
	}
}

func (n *negCache) len() int {
	n.mu.Lock()
	defer n.mu.Unlock()
	return n.order.Len()
}
