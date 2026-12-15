package mobile

import (
	"context"
	"encoding/json"
	"maps"
	"slices"
	"testing"

	"github.com/clnkr-ai/clnkr"
)

type testRunner struct {
	launch func(int64, string, GuestCompletion)
	cancel func(int64)
}

func (r testRunner) Launch(id int64, request string, completion GuestCompletion) {
	r.launch(id, request, completion)
}

func (r testRunner) Cancel(id int64) {
	r.cancel(id)
}

type eventFunc func(int64, string)

func (f eventFunc) Event(id int64, payload string) {
	f(id, payload)
}

func TestSessionGuestStateRoundTrip(t *testing.T) {
	first := true
	model := testModel(func(_ context.Context, _ []clnkr.Message) (clnkr.Response, error) {
		if first {
			first = false
			return clnkr.Response{Turn: clnkr.ActTurn{
				Bash: clnkr.BashBatch{Commands: []clnkr.BashAction{
					{Command: "one"}, {Command: "two"}, {Command: "three"}, {Command: "four"},
				}},
			}}, nil
		}
		return testDone(), nil
	})
	type launch struct {
		request string
		id      int64
	}
	launches := make(chan launch, 4)
	postEnv := map[string]string{"EMPTY": "", "N\xff": "line\n\xfe"}
	count := 0
	runner := testRunner{launch: func(id int64, request string, completion GuestCompletion) {
		count++
		launches <- launch{request, id}
		var state string
		switch count {
		case 1:
			state = `{"directory":"L2d1ZXN0L25ldyD/","environment":[{"name":"RU1QVFk=","value":""},{"name":"Tv8=","value":"bGluZQr+"}]}`
		case 2:
			state = `{"directory":"L3BhcnRpYWw="}`
		default:
			state = `{"directory":"L2NsZWFy","environment":[]}`
		}
		completion.Complete(id, `{"stdout":"b3V0","stderr":"ZXJy","outcome":{"type":"exit","exit_code":0},"state":`+state+`}`)
	}}
	sink := make(testSink, 20)
	initialEnv := map[string]string{"START": "guest"}
	session := newSession(model, &guestExecutor{runner: runner}, sink, "/guest", initialEnv)
	if err := session.Start(1, "state round trip"); err != nil {
		t.Fatal(err)
	}
	var kinds []string
	for {
		event := receive(t, sink).event
		kinds = append(kinds, event.Kind)
		if event.Kind == "command_finished" &&
			(event.Stdout != "out" || event.Stderr != "err" || event.Outcome == nil ||
				event.Outcome.ExitCode == nil || *event.Outcome.ExitCode != 0) {
			t.Fatalf("command result = %+v", event)
		}
		if event.Kind == "completed" || event.Kind == "failed" || event.Kind == "cancelled" {
			break
		}
	}
	want := []string{"model_wait_started", "model_wait_finished", "command_started", "command_finished", "command_started", "command_finished",
		"command_started", "command_finished", "command_started", "command_finished", "model_wait_started", "model_wait_finished", "completed"}
	if !slices.Equal(kinds, want) {
		t.Fatalf("event order = %v, want %v", kinds, want)
	}

	var previousID int64
	for _, want := range []struct {
		command, dir string
		env          map[string]string
	}{
		{"one", "/guest", initialEnv},
		{"two", "/guest/new \xff", postEnv},
		{"three", "/guest/new \xff", postEnv},
		{"four", "/clear", map[string]string{}},
	} {
		launch := receive(t, launches)
		if launch.id <= previousID {
			t.Fatalf("command ID = %d, previous = %d", launch.id, previousID)
		}
		previousID = launch.id
		var request guestRequest
		if err := json.Unmarshal([]byte(launch.request), &request); err != nil {
			t.Fatal(err)
		}
		env, ok := request.guestState.decode()
		if !ok || !maps.Equal(env, want.env) || string(request.Directory) != want.dir ||
			string(request.Command) != want.command {
			t.Fatalf("command %q request = %s, directory = %q, env = %q", want.command, launch.request, request.Directory, env)
		}
	}
}

func TestGuestInvalidSnapshotPreservesBothStateFields(t *testing.T) {
	for _, state := range []string{
		`null`,
		`{"directory":"/invalid base64","environment":[]}`,
		`{"environment":[]}`,
		`{"directory":"L2d1ZXN0","environment":null}`,
		`{"directory":"L2d1ZXN0","environment":[{"name":"Tg=="}]}`,
		`{"directory":"L2d1ZXN0","environment":[{"name":"Tg==","value":""},{"name":"Tg==","value":""}]}`,
	} {
		result := decodeGuestResult(`{"stdout":"b3V0","stderr":"ZXJy","outcome":{"type":"exit","exit_code":7},"state":` + state + `}`)
		if result.PostCwd != "" || result.PostEnv != nil || result.Stdout != "out" || result.Stderr != "err" ||
			result.Outcome.Type != clnkr.CommandOutcomeExit || result.Outcome.ExitCode == nil || *result.Outcome.ExitCode != 7 {
			t.Errorf("state %s: result = %+v", state, result)
		}
	}
}

func TestCancelAfterFirstCommandPreventsSecondNativeLaunch(t *testing.T) {
	launched := make(chan int64, 2)
	runner := testRunner{launch: func(id int64, _ string, completion GuestCompletion) {
		launched <- id
		completion.Complete(id, `{"outcome":{"type":"exit","exit_code":0}}`)
	}}
	model := testModel(func(_ context.Context, _ []clnkr.Message) (clnkr.Response, error) {
		return clnkr.Response{Turn: clnkr.ActTurn{
			Bash: clnkr.BashBatch{Commands: []clnkr.BashAction{{Command: "first"}, {Command: "never launch"}}},
		}}, nil
	})
	sink := make(testSink, 20)
	var session *Session
	session = newSession(model, &guestExecutor{runner: runner}, eventFunc(func(id int64, payload string) {
		var event bridgeEvent
		if err := json.Unmarshal([]byte(payload), &event); err != nil {
			panic(err)
		}
		if event.Kind == "command_finished" && event.Command == "first" {
			session.Cancel(id)
		}
		sink <- receivedEvent{id, event}
	}), "/guest", nil)
	if err := session.Start(1, "cancel batch"); err != nil {
		t.Fatal(err)
	}
	for {
		event := receive(t, sink).event
		if event.Kind == "cancelled" {
			break
		}
		if event.Kind == "failed" || event.Kind == "completed" {
			t.Fatalf("unexpected terminal event: %+v", event)
		}
	}
	if len(launched) != 1 {
		t.Fatalf("native launch count = %d", len(launched))
	}
}

func TestGuestCancelWaitsForMatchingCompletion(t *testing.T) {
	type launch struct {
		id         int64
		completion GuestCompletion
	}
	launched := make(chan launch, 1)
	cancelled := make(chan int64, 1)
	executor := guestExecutor{runner: testRunner{
		launch: func(id int64, _ string, completion GuestCompletion) { launched <- launch{id, completion} },
		cancel: func(id int64) { cancelled <- id },
	}}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	finished := make(chan clnkr.CommandResult, 1)
	go func() { finished <- executor.Execute(ctx, "blocking", "/guest") }()
	command := receive(t, launched)
	cancel()
	if id := receive(t, cancelled); id != command.id {
		t.Fatalf("cancel ID = %d, want %d", id, command.id)
	}
	command.completion.Complete(command.id+1, "{}")
	select {
	case result := <-finished:
		t.Fatalf("execute finished before matching completion: %+v", result)
	default:
	}
	command.completion.Complete(command.id, `{"stdout":"cGFydGlhbA==","outcome":{"type":"cancelled"}}`)
	command.completion.Complete(command.id, "{}")
	result := receive(t, finished)
	if result.Outcome.Type != clnkr.CommandOutcomeCancelled || result.Stdout != "partial" {
		t.Fatalf("result = %+v", result)
	}
}

func TestGuestInitialEnvironmentNilAndEmpty(t *testing.T) {
	for _, test := range []struct {
		name string
		env  map[string]string
		wire string
	}{
		{"native defaults", nil, "null"},
		{"replace with empty", map[string]string{}, "[]"},
	} {
		t.Run(test.name, func(t *testing.T) {
			runner := testRunner{launch: func(id int64, payload string, completion GuestCompletion) {
				var request map[string]json.RawMessage
				if err := json.Unmarshal([]byte(payload), &request); err != nil {
					t.Error(err)
				}
				if got := string(request["environment"]); got != test.wire {
					t.Errorf("environment on wire = %q; want %q", got, test.wire)
				}
				completion.Complete(id, `{"outcome":{"type":"exit","exit_code":0}}`)
			}}
			executor := guestExecutor{runner: runner, env: test.env}
			executor.Execute(context.Background(), "test", "/")
		})
	}
}

func TestSessionReportsCleanupFailureAfterCancel(t *testing.T) {
	launched := make(chan int64, 1)
	var complete GuestCompletion
	runner := testRunner{
		launch: func(id int64, _ string, completion GuestCompletion) {
			complete = completion
			launched <- id
		},
		cancel: func(id int64) {
			complete.Complete(id, `{"stdout":"cGFydGlhbA==","outcome":{"type":"cancelled","message":"Guest process cleanup did not finish before the deadline."}}`)
		},
	}
	model := testModel(func(context.Context, []clnkr.Message) (clnkr.Response, error) {
		return clnkr.Response{Turn: clnkr.ActTurn{
			Bash: clnkr.BashBatch{Commands: []clnkr.BashAction{{Command: "wait"}}},
		}}, nil
	})
	sink := make(testSink, 10)
	session := newSession(model, &guestExecutor{runner: runner}, sink, "/", nil)
	if err := session.Start(1, "cancel"); err != nil {
		t.Fatal(err)
	}
	receive(t, launched)
	session.Cancel(1)
	assertWait(t, sink, 1, 1)
	if event := receive(t, sink).event; event.Kind != "command_started" {
		t.Fatalf("command start = %+v", event)
	}
	finished := receive(t, sink).event
	if finished.Kind != "command_finished" || finished.Stdout != "partial" ||
		finished.Outcome == nil || finished.Outcome.Type != clnkr.CommandOutcomeError ||
		finished.Outcome.Message != guestCleanupDeadline {
		t.Fatalf("command finish = %+v", finished)
	}
	if event := receive(t, sink).event; event.Kind != "guest_cleanup_failed" || event.Text != guestCleanupDeadline {
		t.Fatalf("terminal event = %+v", event)
	}
	if err := session.Start(2, "must not run"); err == nil {
		t.Fatal("session accepted another turn after cleanup failed")
	}
}
