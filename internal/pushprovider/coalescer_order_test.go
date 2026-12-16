package pushprovider

import (
	"context"
	"errors"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"
)

type activityRoundTripper func(*http.Request) (*http.Response, error)

func (f activityRoundTripper) RoundTrip(req *http.Request) (*http.Response, error) {
	return f(req)
}

func TestActivityCoalescerUrgentEventSupersedesDequeuedUpdate(t *testing.T) {
	for _, tc := range []struct {
		name   string
		event  string
		status string
	}{
		{"end", liveActivityEventEnd, liveActivityStatusCompleted},
		{"needs you", liveActivityEventUpdate, liveActivityStatusNeedsYou},
	} {
		t.Run(tc.name, func(t *testing.T) {
			clock := &testClock{now: time.Unix(100, 0)}
			scheduler := &manualScheduler{}
			dequeued := make(chan struct{})
			resume := make(chan struct{})
			flush := make(chan bool, 1)
			pushes := make(chan string, 2)
			client := NewAPNsClient("https://apns.example.invalid", APNsCredentials{})
			client.now = clock.Now
			client.token = "fixture-token"
			client.tokenIssued = clock.Now()
			client.http.Transport = activityRoundTripper(func(req *http.Request) (*http.Response, error) {
				body, err := io.ReadAll(req.Body)
				if err != nil {
					return nil, err
				}
				pushes <- string(body)
				return &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(strings.NewReader(""))}, nil
			})
			server := &Server{now: clock.Now, metrics: &metrics{}}
			coalescer := newActivityCoalescer(liveActivityMinInterval, clock.Now, func(job liveActivityJob) {
				close(dequeued)
				<-resume
				_, admitted, err := server.pushLiveActivity(t.Context(), client, job, APNsRequest{Payload: []byte("old update")})
				if err != nil {
					t.Errorf("begin selected update: %v", err)
				}
				flush <- admitted
			})
			server.activities = coalescer
			coalescer.schedule = scheduler.schedule

			first := liveActivityJob{notification: LiveActivityNotification{Event: liveActivityEventUpdate}}
			if !coalescer.submit("ticket", &first) {
				t.Fatal("first update should be selected")
			}
			coalescer.finishDispatch(first)
			clock.Advance(time.Second)
			if coalescer.submit("ticket", &liveActivityJob{notification: first.notification}) {
				t.Fatal("update in the window should be queued")
			}

			clock.Advance(liveActivityMinInterval - time.Second)
			done := make(chan struct{})
			go func() {
				defer close(done)
				scheduler.runPending()
			}()
			t.Cleanup(func() { close(resume); <-done })
			select {
			case <-dequeued:
			case <-time.After(time.Second):
				t.Fatal("timer did not select an update")
			}

			urgent := liveActivityJob{notification: LiveActivityNotification{
				Event: tc.event, ContentState: LiveActivityContentState{Status: tc.status},
			}}
			if !coalescer.submit("ticket", &urgent) {
				t.Fatal("urgent event should be selected immediately")
			}
			defer coalescer.finishDispatch(urgent)
			ctx, cancel := context.WithTimeout(t.Context(), time.Second)
			defer cancel()
			result, admitted, err := server.pushLiveActivity(ctx, client, urgent, APNsRequest{Payload: []byte(tc.event)})
			if err != nil || !admitted || !result.OK() {
				t.Fatalf("urgent event should be admitted while update is still preparing, err=%v", err)
			}

			// Let the deferred timer attempt admission only after the urgent Push.
			resume <- struct{}{}
			if <-flush {
				t.Fatal("superseded update entered the local Push lane after the urgent event")
			}
			if got := len(pushes); got != 1 {
				t.Fatalf("expected only the urgent request at the transport, got %d requests", got)
			}
			if got := <-pushes; got != tc.event {
				t.Fatalf("transport got %q, want %q", got, tc.event)
			}
		})
	}
}

func TestActivityCoalescerWaitsOnlyForAnAdmittedSendOnSameTicket(t *testing.T) {
	clock := &testClock{now: time.Unix(100, 0)}
	coalescer := newActivityCoalescer(liveActivityMinInterval, clock.Now, func(liveActivityJob) {})
	selectJob := func(id, event string) liveActivityJob {
		t.Helper()
		job := liveActivityJob{notification: LiveActivityNotification{Event: event}}
		if !coalescer.submit(id, &job) {
			t.Fatalf("%s should be selected for %s", event, id)
		}
		t.Cleanup(func() { coalescer.finishDispatch(job) })
		return job
	}
	begin := func(job liveActivityJob) func() {
		t.Helper()
		ctx, cancel := context.WithTimeout(t.Context(), time.Second)
		defer cancel()
		release, err := coalescer.beginPush(ctx, job)
		if err != nil || release == nil {
			t.Fatalf("begin Push: %v", err)
		}
		return release
	}

	old := selectJob("ticket-a", liveActivityEventUpdate)
	releaseOld := begin(old)
	defer func() {
		if releaseOld != nil {
			releaseOld()
		}
	}()

	end := selectJob("ticket-a", liveActivityEventEnd)
	begin(selectJob("ticket-b", liveActivityEventUpdate))()

	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Millisecond)
	defer cancel()
	release, err := coalescer.beginPush(ctx, end)
	if release != nil {
		release()
		t.Fatal("same-ticket end entered Push before the admitted update finished")
	}
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("waiting for the in-flight Push should respect cancellation, got %v", err)
	}

	releaseOld()
	releaseOld = nil
	begin(end)()
}
