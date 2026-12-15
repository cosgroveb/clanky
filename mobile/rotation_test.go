package mobile

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/clnkr-ai/clnkr"
)

func TestStageRejectsUnsafeStateAndDiscardKeepsLiveSettings(t *testing.T) {
	network := newFixtureNetwork(t)
	auth := make(chan string, 1)
	server := network.server(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		auth <- r.Header.Get("Authorization")
		fmt.Fprint(w, responseWithText(fixtureDone))
	}), false)
	sink := make(testSink, 10)
	session, err := NewLiveSession(testRunner{}, sink, fixtureState, server.URL, "fixture-model", fixtureKey, true)
	if err != nil {
		t.Fatal(err)
	}
	// The actual guest directory need not appear in a state message yet.
	session.agent = clnkr.NewAgent(session.model, session.guest, "/cwd-fixture-key")
	session.agent.ActProtocol = clnkr.ActProtocolToolCalls
	session.agent.SetEnv(map[string]string{"EXPORTED": "export-fixture-key"})
	session.agent.AppendUserMessage("prior message with history-fixture-key")

	for _, candidate := range []string{
		"history-fixture-key", "cwd-fixture-key", "export-fixture-key", "initial", "Clanky", "agent_turn",
	} {
		if _, err := session.StageLiveUpdate(server.URL, "fixture-model", candidate, true); err == nil {
			t.Fatalf("staged a fixture credential present in state or generated request fields: %q", candidate)
		}
	}

	discarded, err := session.StageLiveUpdate(server.URL, "fixture-model", "unused-fixture-credential", true)
	if err != nil {
		t.Fatal(err)
	}
	discarded.Discard()
	discarded.Commit()
	if err := session.Start(1, "after the canceled save"); err != nil {
		t.Fatal(err)
	}
	assertWait(t, sink, 1, 1)
	if got := receive(t, sink).event; got.Kind != "completed" {
		t.Fatalf("completion = %+v", got)
	}
	if receive(t, auth) != "Bearer "+fixtureKey {
		t.Fatal("a discarded update changed the active credential")
	}
	if session.agent.Env()["EXPORTED"] != "export-fixture-key" {
		t.Fatal("a discarded or rejected update changed the guest environment")
	}
}

func TestRotationBlocksBothKeysFromGuestStateHistoryAndEvents(t *testing.T) {
	const replacement = "replacement-fixture-credential"
	network := newFixtureNetwork(t)
	keys := credentialSet{fixtureKey, replacement}
	var sequence atomic.Int32
	server := network.server(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(r.Body)
		if err != nil || keys.inJSON(body) || r.Header.Get("Authorization") != "Bearer "+replacement {
			t.Error("unexpected authorization or body after rotation")
		}
		switch sequence.Add(1) {
		case 1:
			fmt.Fprint(w, `{"output":[`+fixtureCall+`]}`)
		case 2:
			fmt.Fprint(w, responseWithText(fixtureDone))
		case 3:
			echo := strings.Replace(fixtureCall, "printf fixture", "printf "+fixtureKey, 1)
			fmt.Fprint(w, `{"output":[`+echo+`]}`)
		default:
			t.Error("unexpected request after credential echo")
		}
	}), false)

	var launches atomic.Int32
	runner := testRunner{launch: func(id int64, request string, completion GuestCompletion) {
		launches.Add(1)
		var launch guestRequest
		if err := json.Unmarshal([]byte(request), &launch); err != nil {
			t.Error("invalid guest request")
		}
		env, ok := launch.guestState.decode()
		if !ok || keys.contains(string(launch.Command)) || keys.inGuestState(string(launch.Directory), env) {
			t.Error("a credential reached the guest")
		}
		result := guestResult{
			Stdout:  []byte(fixtureKey),
			Stderr:  []byte(replacement),
			Outcome: clnkr.CommandOutcome{Type: clnkr.CommandOutcomeExit, ExitCode: new(int)},
		}
		result.State, _ = json.Marshal(guestState{
			Directory:   []byte("/rejected"),
			Environment: []guestVariable{{Name: []byte("UNSAFE"), Value: []byte(replacement)}},
		})
		data, _ := json.Marshal(result)
		completion.Complete(id, string(data))
	}}
	sink := make(testSink, 16)
	session, err := NewLiveSession(runner, eventFunc(func(id int64, payload string) {
		if keys.contains(payload) {
			t.Error("a credential reached the event sink")
		}
		sink.Event(id, payload)
	}), fixtureState, server.URL, "fixture-model", fixtureKey, true)
	if err != nil {
		t.Fatal(err)
	}
	update, err := session.StageLiveUpdate(server.URL, "fixture-model", replacement, true)
	if err != nil {
		t.Fatal(err)
	}
	update.Commit()

	if err := session.Start(1, "execute the safe fixture"); err != nil {
		t.Fatal(err)
	}
	assertWait(t, sink, 1, 1)
	receive(t, sink)
	receive(t, sink)
	assertWait(t, sink, 1, 2)
	if got := receive(t, sink).event; got.Kind != "completed" {
		t.Fatalf("completion = %+v", got)
	}
	if session.agent.Cwd() != "/guest" || session.agent.Env()["START"] != "initial" {
		t.Fatal("a credential-bearing guest snapshot replaced the prior state")
	}

	if err := session.Start(2, "check whether echoed credentials are blocked"); err != nil {
		t.Fatal(err)
	}
	assertWait(t, sink, 2, 1)
	if got := receive(t, sink).event; got.Kind != "failed" {
		t.Fatalf("terminal event = %+v", got)
	}
	history, err := json.Marshal(session.agent.Messages())
	if err != nil || keys.inJSON(history) || launches.Load() != 1 {
		t.Fatal("a credential reached history or an unsafe command reached the guest")
	}
}
