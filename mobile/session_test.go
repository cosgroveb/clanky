package mobile

import (
	"context"
	"encoding/json"
	"testing"
	"time"

	"github.com/clnkr-ai/clnkr"
)

type testModel func(context.Context, []clnkr.Message) (clnkr.Response, error)

func (f testModel) Query(ctx context.Context, messages []clnkr.Message) (clnkr.Response, error) {
	return f(ctx, messages)
}

type receivedEvent struct {
	id    int64
	event bridgeEvent
}

type testSink chan receivedEvent

func (s testSink) Event(id int64, payload string) {
	var event bridgeEvent
	if err := json.Unmarshal([]byte(payload), &event); err != nil {
		panic(err)
	}
	s <- receivedEvent{id, event}
}

func receive[T any](t *testing.T, ch <-chan T) T {
	t.Helper()
	select {
	case value := <-ch:
		return value
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for bridge")
		var zero T
		return zero
	}
}

func testDone() clnkr.Response {
	return clnkr.Response{Turn: clnkr.DoneTurn{
		Summary: "done",
		Verification: clnkr.CompletionVerification{
			Status: clnkr.VerificationVerified,
			Checks: []clnkr.VerificationCheck{{
				Command: "synthetic check", Outcome: "passed", Evidence: "The synthetic check returned the expected result.",
			}},
		},
	}}
}

func TestSessionRunsImportedAgent(t *testing.T) {
	queries := make(chan []clnkr.Message, 2)
	sink := make(testSink, 10)
	model := testModel(func(_ context.Context, messages []clnkr.Message) (clnkr.Response, error) {
		queries <- messages
		return testDone(), nil
	})
	session := newSession(model, &guestExecutor{}, sink, "/guest", nil)

	for id, prompt := range []string{"first prompt", "next prompt"} {
		turnID := int64(id + 1)
		if err := session.Start(turnID, prompt); err != nil {
			t.Fatal(err)
		}
		messages := receive(t, queries)
		seen := make(map[string]bool)
		for _, message := range messages {
			seen[message.Content] = true
		}
		if !seen["first prompt"] || !seen[prompt] {
			t.Fatalf("model did not receive expected conversation: %+v", messages)
		}
		assertWait(t, sink, turnID, 1)
		terminal := receive(t, sink)
		if terminal.id != turnID || terminal.event.Kind != "completed" || terminal.event.Text != "done" {
			t.Fatalf("turn %d event = %+v", turnID, terminal)
		}
	}
	select {
	case extra := <-sink:
		t.Fatalf("unexpected event: %+v", extra)
	default:
	}
}

func TestCancelDuringModelRequest(t *testing.T) {
	waiting := make(chan context.Context, 1)
	unblocked := make(chan bool, 1)
	sink := make(testSink, 10)
	model := testModel(func(ctx context.Context, _ []clnkr.Message) (clnkr.Response, error) {
		waiting <- ctx
		<-ctx.Done()
		unblocked <- true
		return clnkr.Response{}, ctx.Err()
	})
	session := newSession(model, &guestExecutor{}, sink, "/guest", nil)
	t.Cleanup(func() { session.Cancel(10) })
	if err := session.Start(10, "wait"); err != nil {
		t.Fatal(err)
	}
	ctx := receive(t, waiting)
	if err := session.Start(11, "overlap"); err == nil {
		t.Fatal("overlapping Start succeeded")
	}
	session.Cancel(11)
	if ctx.Err() != nil {
		t.Fatal("unmatched ID canceled the running turn")
	}
	session.Cancel(10)
	receive(t, unblocked)
	assertWait(t, sink, 10, 1)
	event := receive(t, sink)
	if event.id != 10 || event.event.Kind != "cancelled" {
		t.Fatalf("terminal event = %+v", event)
	}
	select {
	case extra := <-sink:
		t.Fatalf("unexpected event: %+v", extra)
	default:
	}
}

func assertWait(t *testing.T, sink testSink, turnID, waitID int64) {
	t.Helper()
	for _, kind := range []string{"model_wait_started", "model_wait_finished"} {
		event := receive(t, sink)
		if event.id != turnID || event.event.Kind != kind || event.event.WaitID != waitID {
			t.Fatalf("wait event = %+v; want turn %d, wait %d, %s", event, turnID, waitID, kind)
		}
	}
}

type finalTestModel struct {
	testModel
	final testModel
}

func (m finalTestModel) QueryFinal(ctx context.Context, messages []clnkr.Message) (clnkr.Response, error) {
	return m.final(ctx, messages)
}

func TestModelWaitEventsIncludeFinalSummary(t *testing.T) {
	finalCalled := make(chan bool, 1)
	model := finalTestModel{
		testModel: func(context.Context, []clnkr.Message) (clnkr.Response, error) {
			return clnkr.Response{Turn: clnkr.ActTurn{
				Bash: clnkr.BashBatch{Commands: []clnkr.BashAction{{Command: "check"}}},
			}}, nil
		},
		final: func(context.Context, []clnkr.Message) (clnkr.Response, error) {
			finalCalled <- true
			return testDone(), nil
		},
	}
	guest := &guestExecutor{runner: testRunner{launch: func(id int64, _ string, completion GuestCompletion) {
		completion.Complete(id, `{"outcome":{"type":"exit","exit_code":0}}`)
	}}}
	sink := make(testSink, 10)
	session := newSession(model, guest, sink, "/", nil)
	session.agent.MaxSteps = 1
	if err := session.Start(1, "check"); err != nil {
		t.Fatal(err)
	}
	assertWait(t, sink, 1, 1)
	for _, kind := range []string{"command_started", "command_finished"} {
		if event := receive(t, sink).event; event.Kind != kind {
			t.Fatalf("event = %+v; want %s", event, kind)
		}
	}
	receive(t, finalCalled)
	assertWait(t, sink, 1, 2)
	if event := receive(t, sink).event; event.Kind != "completed" || event.Text != "done" {
		t.Fatalf("terminal event = %+v", event)
	}
}
