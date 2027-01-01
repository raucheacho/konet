// Conformance scenario — Go SDK against a real konet-server.
// See ../README.md for the numbered steps.
package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/url"
	"os"
	"strings"
	"sync"
	"time"

	konet "github.com/raucheacho/konet/sdk/go"
)

var failures int

func pass(n int, name string) { fmt.Printf("PASS %d %s\n", n, name) }

func fail(n int, name, why string) {
	failures++
	fmt.Printf("FAIL %d %s: %s\n", n, name, why)
}

func check(n int, name string, ok bool, why string) {
	if ok {
		pass(n, name)
	} else {
		fail(n, name, why)
	}
}

// waiter collects the first payload delivered for an event.
type waiter struct {
	mu   sync.Mutex
	got  chan any
	once sync.Once
}

func newWaiter() *waiter { return &waiter{got: make(chan any, 8)} }

func (w *waiter) deliver(v any) {
	w.mu.Lock()
	defer w.mu.Unlock()
	select {
	case w.got <- v:
	default:
	}
}

func (w *waiter) wait(d time.Duration) (any, bool) {
	select {
	case v := <-w.got:
		return v, true
	case <-time.After(d):
		return nil, false
	}
}

func main() {
	url := env("KONET_URL", "ws://127.0.0.1:4009/socket")
	token := os.Getenv("KONET_TOKEN")
	// A second *identity*, not just a second socket: the floor is keyed on the
	// user id from the "sub" claim, so two connections sharing a token count as
	// one holder.
	tokenB := env("KONET_TOKEN_B", token)
	room := env("KONET_ROOM", fmt.Sprintf("room:conf-go-%d", time.Now().UnixNano()))

	if token == "" {
		fmt.Fprintln(os.Stderr, "KONET_TOKEN is required")
		os.Exit(2)
	}

	ctx := context.Background()
	opts := konet.ClientOptions{
		HeartbeatInterval: 30 * time.Second,
		ReconnectDelay:    time.Second,
		MaxReconnectTries: 3,
	}

	// 1 — connect
	a := konet.New(url, token, opts)
	b := konet.New(url, tokenB, opts)
	if err := a.Connect(ctx); err != nil {
		fail(1, "connect", err.Error())
		finish()
	}
	if err := b.Connect(ctx); err != nil {
		fail(1, "connect", err.Error())
		finish()
	}
	defer a.Disconnect()
	defer b.Disconnect()
	pass(1, "connect")

	chA := a.Channel(room)
	chB := b.Channel(room)

	// Handlers must be registered before the join, or the presence push that
	// immediately follows it is missed.
	presence := newWaiter()
	chA.On("presence_state", func(p any) { presence.deliver(p) })

	// 2 — join
	joinCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	if err := chA.Subscribe(joinCtx); err != nil {
		fail(2, "join", err.Error())
		finish()
	}
	if err := chB.Subscribe(joinCtx); err != nil {
		fail(2, "join", err.Error())
		finish()
	}
	pass(2, "join")

	// 3 — presence
	_, ok := presence.wait(3 * time.Second)
	check(3, "presence_state", ok, "no presence_state within 3s")

	// 4/5 — broadcast to the other client, and the echo to the sender
	onB, onA := newWaiter(), newWaiter()
	chB.On("conf:hello", func(p any) { onB.deliver(p) })
	chA.On("conf:hello", func(p any) { onA.deliver(p) })

	if err := chA.Send("conf:hello", map[string]any{"n": 42}); err != nil {
		fail(4, "broadcast", err.Error())
	}

	gotB, okB := onB.wait(3 * time.Second)
	check(4, "broadcast reaches other client", okB && numField(gotB, "n") == 42, fmt.Sprint(gotB))

	gotA, okA := onA.wait(3 * time.Second)
	check(5, "broadcast echoes to sender", okA && numField(gotA, "n") == 42, fmt.Sprint(gotA))

	// 6/7 — floor granted and announced to everyone
	floorA, floorB := newWaiter(), newWaiter()
	chA.On("konet:floor", func(p any) { floorA.deliver(p) })
	chB.On("konet:floor", func(p any) { floorB.deliver(p) })

	holder, err := chA.AcquireFloor(ctx)
	check(6, "acquire floor", err == nil && holder != "", fmt.Sprint(err))

	annA, okAnnA := floorA.wait(3 * time.Second)
	annB, okAnnB := floorB.wait(3 * time.Second)
	check(7, "floor announced to both",
		okAnnA && okAnnB && strField(annA, "holder") == holder && strField(annB, "holder") == holder,
		fmt.Sprintf("A=%v B=%v", annA, annB))

	// 8 — second holder refused, and told who has it
	_, err = chB.AcquireFloor(ctx)
	check(8, "second holder refused", err != nil && contains(err.Error(), "floor_held"), fmt.Sprint(err))

	// 9/10 — binary reaches B, and must not echo to A
	payload := []byte{1, 2, 3, 250}
	binB := newWaiter()
	var binAReceived bool
	var binAMu sync.Mutex

	chB.OnBinary("audio", func(data []byte) {
		cp := append([]byte(nil), data...)
		binB.deliver(cp)
	})
	chA.OnBinary("audio", func(_ []byte) {
		binAMu.Lock()
		binAReceived = true
		binAMu.Unlock()
	})

	if err := chA.SendBinary("audio", payload); err != nil {
		fail(9, "binary frame round-trips", err.Error())
	}

	gotBin, okBin := binB.wait(3 * time.Second)
	check(9, "binary frame round-trips", okBin && sameBytes(gotBin, payload), fmt.Sprint(gotBin))

	time.Sleep(400 * time.Millisecond)
	binAMu.Lock()
	echoed := binAReceived
	binAMu.Unlock()
	check(10, "binary does not echo to sender", !echoed, "sender received its own audio")

	// 11/21 — a client without the floor is refused, is told so, and the
	// channel survives it
	refused := newWaiter()
	chB.On("binary_error", func(p any) { refused.deliver(p) })
	_ = chB.SendBinary("audio", payload)
	gotRefusal, _ := refused.wait(2 * time.Second)
	refusal, _ := gotRefusal.(konet.BinaryError)
	check(21, "a refused binary frame is reported",
		refusal.Reason == "floor_required" && refusal.Topic == room, fmt.Sprintf("%+v", gotRefusal))

	survive := newWaiter()
	chB.On("conf:after-refusal", func(p any) { survive.deliver(p) })
	_ = chA.Send("conf:after-refusal", map[string]any{"ok": true})
	_, okSurvive := survive.wait(3 * time.Second)
	check(11, "channel survives a refused binary frame", okSurvive, "no traffic after the refusal")

	// 12 — release, then B can take it
	if err := chA.ReleaseFloor(ctx); err != nil {
		fail(12, "floor is transferable", "release: "+err.Error())
	} else {
		newHolder, err := chB.AcquireFloor(ctx)
		check(12, "floor is transferable", err == nil && newHolder != "", fmt.Sprint(err))
		_ = chB.ReleaseFloor(ctx)
	}

	// 15 — a second socket of the *same* user shares the floor rather than being
	// refused. This is what made step 8 pass spuriously when both clients used
	// one token.
	same := konet.New(url, token, opts)
	if err := same.Connect(ctx); err != nil {
		fail(15, "the floor is per user, not per socket", err.Error())
	} else {
		chSame := same.Channel(room)
		sameCtx, cancelSame := context.WithTimeout(ctx, 5*time.Second)
		if err := chSame.Subscribe(sameCtx); err != nil {
			fail(15, "the floor is per user, not per socket", err.Error())
		} else {
			held, err1 := chA.AcquireFloor(ctx)
			alsoHeld, err2 := chSame.AcquireFloor(ctx)
			check(15, "the floor is per user, not per socket",
				err1 == nil && err2 == nil && held == alsoHeld,
				fmt.Sprintf("A=%q other socket=%q err=%v/%v", held, alsoHeld, err1, err2))
			_ = chA.ReleaseFloor(ctx)
		}
		cancelSame()
		same.Disconnect()
	}

	// 13 — a late joiner receives the replay buffer
	c := konet.New(url, token, opts)
	if err := c.Connect(ctx); err != nil {
		fail(13, "konet:history replay", err.Error())
	} else {
		defer c.Disconnect()
		chC := c.Channel(room)
		history := newWaiter()
		chC.On("konet:history", func(p any) { history.deliver(p) })

		joinCtx2, cancel2 := context.WithTimeout(ctx, 5*time.Second)
		defer cancel2()
		if err := chC.Subscribe(joinCtx2); err != nil {
			fail(13, "konet:history replay", err.Error())
		} else {
			h, okH := history.wait(4 * time.Second)
			check(13, "konet:history replay", okH && historyShapeOK(h), fmt.Sprint(h))
		}
	}

	// 14 — the channel is still usable at the end of all that
	final := newWaiter()
	chB.On("conf:final", func(p any) { final.deliver(p) })
	_ = chA.Send("conf:final", map[string]any{"done": true})
	_, okFinal := final.wait(3 * time.Second)
	check(14, "channel survives the whole scenario", okFinal, "no final message")

	multiplex(ctx, url, token, a, b, room+"-call", opts)
	recovery(ctx, url, tokenB, a, room+"-recovery", opts)

	if tokenListener := os.Getenv("KONET_TOKEN_LISTENER"); tokenListener != "" {
		listener(ctx, url, tokenListener, chA, room, opts)
	} else {
		fmt.Println("SKIP 23-26 KONET_TOKEN_LISTENER is not set")
	}

	finish()
}

// relay forwards TCP connections to the server until cut, which drops them the
// way a network does.
type relay struct {
	net.Listener
	mu    sync.Mutex
	conns []net.Conn
}

func newRelay(target string) (*relay, error) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	r := &relay{Listener: listener}
	go func() {
		for {
			near, err := listener.Accept()
			if err != nil {
				return
			}
			far, err := net.Dial("tcp", target)
			if err != nil {
				near.Close()
				continue
			}
			r.mu.Lock()
			r.conns = append(r.conns, near, far)
			r.mu.Unlock()
			go func() { _, _ = io.Copy(far, near); far.Close() }()
			go func() { _, _ = io.Copy(near, far); near.Close() }()
		}
	}()
	return r, nil
}

func (r *relay) cut() {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, conn := range r.conns {
		conn.Close()
	}
	r.conns = nil
}

// recovery covers steps 27–28: a cut connection gets what it missed, and an
// oversized message is refused without closing the connection.
func recovery(ctx context.Context, serverURL, token string, speaker *konet.Client, room string, opts konet.ClientOptions) {
	target, err := url.Parse(serverURL)
	if err != nil {
		fail(27, "a cut connection gets exactly what it missed", err.Error())
		return
	}
	proxy, err := newRelay(target.Host)
	if err != nil {
		fail(27, "a cut connection gets exactly what it missed", err.Error())
		return
	}
	defer proxy.Close()
	target.Host = proxy.Addr().String()

	client := konet.New(target.String(), token, opts)
	ch, sender := client.Channel(room), speaker.Channel(room)
	var mu sync.Mutex
	var got []string
	record := func(what ...string) {
		mu.Lock()
		defer mu.Unlock()
		got = append(got, what...)
	}
	received := func() string {
		mu.Lock()
		defer mu.Unlock()
		return strings.Join(got, " ")
	}
	refused := newWaiter()
	ch.On("m", func(p any) { record(fmt.Sprint(numField(p, "n"))) })
	ch.On("send_error", func(p any) { refused.deliver(p) })
	ch.On("konet:history", func(p any) {
		replay := p.(map[string]any)
		what := []string{fmt.Sprint(replay["recovered"])}
		for _, m := range replay["messages"].([]any) {
			what = append(what, fmt.Sprint(numField(m.(map[string]any)["payload"], "n")))
		}
		record(what...)
	})

	joinCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	for _, err := range []error{client.Connect(joinCtx), sender.Subscribe(joinCtx), ch.Subscribe(joinCtx)} {
		if err != nil {
			fail(27, "a cut connection gets exactly what it missed", err.Error())
			return
		}
	}
	defer client.Disconnect()

	_ = sender.Send("m", map[string]any{"n": 1})
	time.Sleep(200 * time.Millisecond)
	proxy.cut()
	time.Sleep(100 * time.Millisecond)
	_ = sender.Send("m", map[string]any{"n": 2})
	_ = sender.Send("m", map[string]any{"n": 3})
	for i := 0; i < 50 && !strings.Contains(received(), "3"); i++ {
		time.Sleep(100 * time.Millisecond)
	}
	_ = sender.Send("m", map[string]any{"n": 4})
	time.Sleep(200 * time.Millisecond)
	check(27, "a cut connection gets exactly what it missed", received() == "1 true 2 3 4", received())

	_ = ch.Send("m", map[string]any{"n": 5, "filler": strings.Repeat("x", 300_000)})
	answer, _ := refused.wait(2 * time.Second)
	sendError, _ := answer.(konet.SendError)
	_ = ch.Send("m", map[string]any{"n": 6})
	time.Sleep(200 * time.Millisecond)
	check(28, "an oversized message is refused, the connection survives",
		sendError.Reason == "message_too_large" && received() == "1 true 2 3 4 6",
		fmt.Sprintf("refusal=%+v received=%s", sendError.Reason, received()))

	_ = ch.Send("phx_close", map[string]any{})
	answer, _ = refused.wait(2 * time.Second)
	sendError, _ = answer.(konet.SendError)
	_ = sender.Send("m", map[string]any{"n": 7})
	time.Sleep(200 * time.Millisecond)
	check(29, "a name reserved by Konet is refused",
		sendError.Reason == "reserved_event" && received() == "1 true 2 3 4 6 7",
		fmt.Sprintf("refusal=%+v received=%s", sendError.Reason, received()))
}

// listener covers steps 23–26: a token whose "publish" claim is empty listens
// and never sends.
func listener(ctx context.Context, url, token string, speaker *konet.Channel, room string, opts konet.ClientOptions) {
	client := konet.New(url, token, opts)
	if err := client.Connect(ctx); err != nil {
		fail(23, "the join reply tells who may publish", err.Error())
		return
	}
	defer client.Disconnect()

	ear := client.Channel(room)
	joinCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	if err := ear.Subscribe(joinCtx); err != nil {
		fail(23, "the join reply tells who may publish", err.Error())
		return
	}
	earCan, earKnown := ear.CanPublish()
	speakerCan, speakerKnown := speaker.CanPublish()
	check(23, "the join reply tells who may publish",
		earKnown && !earCan && speakerKnown && speakerCan,
		fmt.Sprintf("listener=%v/%v speaker=%v/%v", earCan, earKnown, speakerCan, speakerKnown))

	leaked, sendError := newWaiter(), newWaiter()
	speaker.On("conf:denied", func(p any) { leaked.deliver(p) })
	ear.On("send_error", func(p any) { sendError.deliver(p) })
	_ = ear.Send("conf:denied", map[string]any{})
	got, _ := sendError.wait(2 * time.Second)
	refused, _ := got.(konet.SendError)
	_, relayed := leaked.wait(300 * time.Millisecond)
	check(24, "a listener's broadcast is refused and not relayed",
		refused.Reason == "publish_denied" && !relayed, fmt.Sprintf("refusal=%+v relayed=%v", got, relayed))

	binaryError := newWaiter()
	ear.On("binary_error", func(p any) { binaryError.deliver(p) })
	_, err := ear.AcquireFloor(ctx)
	var floor *konet.RequestError
	floorDenied := errors.As(err, &floor) && floor.Reason == "publish_denied"
	_ = ear.SendBinary("audio", []byte{1})
	gotFrame, _ := binaryError.wait(2 * time.Second)
	frame, _ := gotFrame.(konet.BinaryError)
	check(25, "a listener gets neither the floor nor binary frames through",
		floorDenied && frame.Reason == "publish_denied", fmt.Sprintf("floor=%v binary=%+v", err, gotFrame))

	heard := newWaiter()
	ear.On("conf:to-listener", func(p any) { heard.deliver(p) })
	_ = speaker.Send("conf:to-listener", map[string]any{"ok": true})
	_, ok := heard.wait(3 * time.Second)
	check(26, "a listener still receives", ok, "nothing received")
}

// multiplex covers steps 16–19: both send at once, there is no floor, and the
// mode belongs to the topic.
func multiplex(ctx context.Context, url, token string, a, b *konet.Client, call string, opts konet.ClientOptions) {
	callA := a.Channel(call, konet.WithBinaryMode(konet.BinaryMultiplex))
	callB := b.Channel(call, konet.WithBinaryMode(konet.BinaryMultiplex))

	joinCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	errA := callA.Subscribe(joinCtx)
	errB := callB.Subscribe(joinCtx)
	check(16, "multiplex join is confirmed",
		errA == nil && errB == nil &&
			callA.BinaryMode() == konet.BinaryMultiplex && callB.BinaryMode() == konet.BinaryMultiplex,
		fmt.Sprintf("A=%q/%v B=%q/%v", callA.BinaryMode(), errA, callB.BinaryMode(), errB))

	const frames = 10
	var mu sync.Mutex
	heard := map[string][][]byte{}
	senders := map[string]map[string]bool{"A": {}, "B": {}}
	listen := func(who string) konet.BinarySenderHandler {
		return func(data []byte, sender string) {
			mu.Lock()
			heard[who] = append(heard[who], append([]byte(nil), data...))
			senders[who][sender] = true
			mu.Unlock()
		}
	}
	callA.OnBinaryFrom("voice", listen("A"))
	callB.OnBinaryFrom("voice", listen("B"))

	// Interleaved, with neither side taking anything first.
	for n := 0; n < frames; n++ {
		_ = callA.SendBinary("voice", []byte{0xa, byte(n)})
		_ = callB.SendBinary("voice", []byte{0xb, byte(n)})
	}
	time.Sleep(500 * time.Millisecond)

	stream := func(got [][]byte, tag byte) bool {
		if len(got) != frames {
			return false
		}
		for n, frame := range got {
			if len(frame) != 2 || frame[0] != tag || frame[1] != byte(n) {
				return false
			}
		}
		return true
	}
	mu.Lock()
	check(17, "two simultaneous streams both relayed",
		stream(heard["A"], 0xb) && stream(heard["B"], 0xa),
		fmt.Sprintf("A heard %v, B heard %v", heard["A"], heard["B"]))

	// 20 — each frame names its sender: one id per stream, and not the same one
	only := func(set map[string]bool) string {
		for id := range set {
			return id
		}
		return ""
	}
	fromB, fromA := only(senders["A"]), only(senders["B"])
	check(20, "multiplex frames carry their sender",
		len(senders["A"]) == 1 && len(senders["B"]) == 1 && fromA != "" && fromB != "" && fromA != fromB,
		fmt.Sprintf("A heard from %v, B heard from %v", senders["A"], senders["B"]))
	mu.Unlock()

	_, err := callA.AcquireFloor(ctx)
	check(18, "multiplex has no floor", err != nil && contains(err.Error(), "floor_disabled"), fmt.Sprint(err))

	walkie := konet.New(url, token, opts)
	if err := walkie.Connect(ctx); err != nil {
		fail(19, "a joiner in the other mode is refused", err.Error())
		return
	}
	defer walkie.Disconnect()
	err = walkie.Channel(call).Subscribe(joinCtx)
	check(19, "a joiner in the other mode is refused",
		err != nil && contains(err.Error(), "binary_mode_mismatch"), fmt.Sprint(err))

	// 22 — the multiplex topic is full at the server's ceiling (2 in this run)
	third := konet.New(url, token, opts)
	if err := third.Connect(ctx); err != nil {
		fail(22, "a multiplex topic has a member ceiling", err.Error())
		return
	}
	defer third.Disconnect()
	err = third.Channel(call, konet.WithBinaryMode(konet.BinaryMultiplex)).Subscribe(joinCtx)
	check(22, "a multiplex topic has a member ceiling",
		err != nil && contains(err.Error(), "topic_full"), fmt.Sprint(err))
}

func finish() {
	if failures == 0 {
		fmt.Println("OK go")
		os.Exit(0)
	}
	fmt.Printf("FAILED go (%d)\n", failures)
	os.Exit(1)
}

func env(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

func numField(v any, key string) int {
	m, ok := v.(map[string]any)
	if !ok {
		return -1
	}
	f, ok := m[key].(float64)
	if !ok {
		return -1
	}
	return int(f)
}

func strField(v any, key string) string {
	m, ok := v.(map[string]any)
	if !ok {
		return ""
	}
	s, _ := m[key].(string)
	return s
}

func sameBytes(v any, want []byte) bool {
	got, ok := v.([]byte)
	if !ok || len(got) != len(want) {
		return false
	}
	for i := range want {
		if got[i] != want[i] {
			return false
		}
	}
	return true
}

// historyShapeOK asserts the replay payload shape, which no SDK's own tests
// cover in any language.
func historyShapeOK(v any) bool {
	m, ok := v.(map[string]any)
	if !ok {
		return false
	}
	messages, ok := m["messages"].([]any)
	if !ok || len(messages) == 0 {
		return false
	}
	for _, raw := range messages {
		entry, ok := raw.(map[string]any)
		if !ok {
			return false
		}
		if _, ok := entry["event"].(string); !ok {
			return false
		}
		if _, ok := entry["timestamp"].(string); !ok {
			return false
		}
		if _, present := entry["payload"]; !present {
			return false
		}
	}
	return true
}

func contains(haystack, needle string) bool {
	return len(haystack) >= len(needle) && (func() bool {
		for i := 0; i+len(needle) <= len(haystack); i++ {
			if haystack[i:i+len(needle)] == needle {
				return true
			}
		}
		return false
	})()
}
