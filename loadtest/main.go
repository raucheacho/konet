// Load test for a konet-server, through the Go SDK. See README.md.
package main

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	konet "github.com/raucheacho/konet/sdk/go"
)

// scenario is one traffic shape: rooms of roomSize members, of which senders
// each publish rate messages a second carrying size bytes.
type scenario struct {
	about    string
	roomSize int
	senders  int // per room; 0 means every member
	rate     float64
	size     int
	binary   bool
	mode     konet.BinaryMode
}

var scenarios = map[string]scenario{
	"idle":  {about: "connected members that say nothing", roomSize: 10, senders: -1},
	"map":   {about: "live map: everyone shares a position each second", roomSize: 50, rate: 1, size: 120},
	"game":  {about: "game: small rooms, 20 updates a second each", roomSize: 8, rate: 20, size: 80},
	"voice": {about: "push-to-talk: one talker per room, 50 frames a second", roomSize: 10, senders: 1, rate: 50, size: 80, binary: true},
	"call":  {about: "call: everyone talks at once, 50 frames a second", roomSize: 4, rate: 50, size: 80, binary: true, mode: konet.BinaryMultiplex},
	"event": {about: "live event: one sender, a large audience", roomSize: 1000, senders: 1, rate: 10, size: 200},
}

// histogram counts latencies in 100 µs steps up to 10 s, without locks.
type histogram struct {
	buckets [100_001]atomic.Uint64
}

func (h *histogram) add(d time.Duration) {
	i := int(d / (100 * time.Microsecond))
	h.buckets[max(0, min(i, len(h.buckets)-1))].Add(1)
}

func (h *histogram) quantiles(qs ...float64) []time.Duration {
	var total uint64
	for i := range h.buckets {
		total += h.buckets[i].Load()
	}
	out := make([]time.Duration, len(qs))
	for n, q := range qs {
		want, seen := uint64(q*float64(total)), uint64(0)
		for i := range h.buckets {
			seen += h.buckets[i].Load()
			if seen > 0 && seen >= want {
				out[n] = time.Duration(i+1) * 100 * time.Microsecond
				break
			}
		}
	}
	return out
}

type member struct {
	client *konet.Client
	ch     *konet.Channel
	sends  bool
}

func main() {
	url := flag.String("url", "ws://127.0.0.1:4000/socket", "socket URL of the server")
	name := flag.String("scenario", "map", "one of: "+strings.Join(names(), ", "))
	clients := flag.Int("clients", 500, "number of connections")
	duration := flag.Duration("duration", 20*time.Second, "how long to send")
	settle := flag.Duration("settle", 3*time.Second, "pause after connecting: every join is announced to the whole room")
	connectors := flag.Int("connect-concurrency", 50, "connections opened at once")
	flag.Parse()

	sc, ok := scenarios[*name]
	if !ok {
		fatal("unknown scenario %q, expected one of: %s", *name, strings.Join(names(), ", "))
	}
	secret := os.Getenv("KONET_JWT_SECRET")
	if secret == "" {
		fatal("KONET_JWT_SECRET is required: every member gets its own token")
	}

	var (
		latency                       histogram
		sent, received, refused, lost atomic.Uint64
		measuring                     atomic.Bool
		run                           = time.Now().UnixNano()
		start                         = time.Now()
	)
	record := func(at time.Duration) {
		if measuring.Load() {
			received.Add(1)
			latency.add(time.Since(start) - at)
		}
	}

	fmt.Printf("%s: %s\n", *name, sc.about)

	// ── Connect ──
	members := make([]*member, *clients)
	slots := make(chan struct{}, *connectors)
	var wg sync.WaitGroup
	var failed atomic.Uint64
	var firstError sync.Once
	for i := range members {
		wg.Add(1)
		slots <- struct{}{}
		go func() {
			defer func() { <-slots; wg.Done() }()
			room := i / sc.roomSize
			ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
			defer cancel()

			client := konet.New(*url, token(secret, fmt.Sprintf("load-%d", i)), konet.ClientOptions{
				OnStatus: func(s konet.Status) {
					// MaxReconnectTries is 0: a lost connection stays lost, and shows.
					if s.State == konet.StatusFailed {
						lost.Add(1)
					}
				},
			})
			var opts []konet.ChannelOption
			if sc.mode != "" {
				opts = append(opts, konet.WithBinaryMode(sc.mode))
			}
			ch := client.Channel(fmt.Sprintf("room:load-%d-%d", run, room), opts...)
			if sc.binary {
				ch.OnBinary("m", func(data []byte) {
					record(time.Duration(binary.BigEndian.Uint64(data)))
				})
			} else {
				ch.On("m", func(payload any) {
					if m, ok := payload.(map[string]any); ok {
						if at, ok := m["at"].(float64); ok {
							record(time.Duration(at))
						}
					}
				})
			}
			refuse := func(any) { refused.Add(1) }
			ch.On("send_error", refuse)
			ch.On("binary_error", refuse)

			err := client.Connect(ctx)
			if err == nil {
				err = ch.Subscribe(ctx)
			}
			if err != nil {
				failed.Add(1)
				firstError.Do(func() { fmt.Fprintln(os.Stderr, "first connection error:", err) })
				client.Disconnect()
				return
			}
			members[i] = &member{client, ch, sc.senders == 0 || i%sc.roomSize < sc.senders}
		}()
	}
	wg.Wait()
	fmt.Printf("  connections   %d open, %d failed, in %s\n",
		uint64(*clients)-failed.Load(), failed.Load(), time.Since(start).Round(time.Millisecond))

	time.Sleep(*settle)

	// ── Send ──
	// Room sizes as they really are, so a failed connection is not counted as
	// lost messages.
	inRoom := map[int]int{}
	for i, m := range members {
		if m != nil {
			inRoom[i/sc.roomSize]++
		}
	}
	var expected atomic.Uint64
	filler := strings.Repeat("x", sc.size)
	measuring.Store(true)
	deadline := time.Now().Add(*duration)
	for i, m := range members {
		if m == nil || !m.sends || sc.rate <= 0 {
			continue
		}
		// A binary frame is not sent back to its sender, a broadcast is.
		receivers := uint64(inRoom[i/sc.roomSize])
		if sc.binary {
			receivers--
			if sc.mode != konet.BinaryMultiplex {
				if _, err := m.ch.AcquireFloor(context.Background()); err != nil {
					fatal("acquire floor: %v", err)
				}
			}
		}
		wg.Add(1)
		go func() {
			defer wg.Done()
			interval := time.Duration(float64(time.Second) / sc.rate)
			// Spread the senders over one interval rather than in step.
			time.Sleep(interval * time.Duration(i%97) / 97)
			tick := time.NewTicker(interval)
			defer tick.Stop()
			frame := make([]byte, max(8, sc.size))
			for time.Now().Before(deadline) {
				<-tick.C
				at := time.Since(start)
				var err error
				if sc.binary {
					binary.BigEndian.PutUint64(frame, uint64(at))
					err = m.ch.SendBinary("m", frame)
				} else {
					err = m.ch.Send("m", map[string]any{"at": at, "x": filler})
				}
				if err == nil {
					sent.Add(1)
					expected.Add(receivers)
				}
			}
		}()
	}
	if sc.rate <= 0 {
		time.Sleep(*duration)
	}
	wg.Wait()

	// Let what is still on its way arrive, for at most five seconds.
	for i := 0; i < 50 && received.Load() < expected.Load(); i++ {
		time.Sleep(100 * time.Millisecond)
	}
	measuring.Store(false)

	// ── Report ──
	secs := duration.Seconds()
	if sc.rate > 0 {
		q := latency.quantiles(0.50, 0.95, 0.99, 1)
		missing := 0.0
		if e := expected.Load(); e > 0 {
			missing = 100 * (1 - float64(received.Load())/float64(e))
		}
		fmt.Printf("  sent          %d (%.0f/s)\n", sent.Load(), float64(sent.Load())/secs)
		fmt.Printf("  delivered     %d (%.0f/s), %.2f%% missing\n", received.Load(), float64(received.Load())/secs, missing)
		fmt.Printf("  latency       p50 %s  p95 %s  p99 %s  max %s\n", q[0], q[1], q[2], q[3])
	}
	fmt.Printf("  refused       %d\n", refused.Load())
	fmt.Printf("  disconnected  %d\n", lost.Load())
	serverMetrics(*url, secret)

	for _, m := range members {
		if m != nil {
			wg.Add(1)
			go func() { defer wg.Done(); m.client.Disconnect() }()
		}
	}
	wg.Wait()
}

// serverMetrics prints the server's own view of the run, when it exposes one.
func serverMetrics(socketURL, secret string) {
	base := strings.TrimSuffix(strings.Replace(socketURL, "ws", "http", 1), "/socket")
	req, err := http.NewRequest("GET", base+"/metrics", nil)
	if err != nil {
		return
	}
	req.Header.Set("Authorization", "Bearer "+sign(secret, map[string]any{"role": "service"}))
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		return
	}
	defer res.Body.Close()
	body, _ := io.ReadAll(res.Body)
	for _, line := range strings.Split(string(body), "\n") {
		for _, want := range []string{"konet_connections ", "konet_memory_bytes", "konet_refusals_total"} {
			if strings.HasPrefix(line, want) {
				fmt.Println("  server        " + line)
			}
		}
	}
}

func token(secret, sub string) string {
	return sign(secret, map[string]any{"role": "anon", "sub": sub})
}

func sign(secret string, claims map[string]any) string {
	claims["iat"] = time.Now().Unix()
	body, _ := json.Marshal(claims)
	enc := base64.RawURLEncoding
	head := enc.EncodeToString([]byte(`{"alg":"HS256","typ":"JWT"}`)) + "." + enc.EncodeToString(body)
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(head))
	return head + "." + enc.EncodeToString(mac.Sum(nil))
}

func names() []string {
	out := make([]string, 0, len(scenarios))
	for name := range scenarios {
		out = append(out, name)
	}
	sort.Strings(out)
	return out
}

func fatal(format string, args ...any) {
	fmt.Fprintf(os.Stderr, format+"\n", args...)
	os.Exit(2)
}
