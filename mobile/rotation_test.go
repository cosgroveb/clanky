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

func TestDiscardKeepsActiveCredential(t *testing.T) {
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
	if _, err := session.StageLiveUpdate(server.URL, "fixture-model", "initial", true); err == nil {
		t.Fatal("accepted a key present in the guest startup state")
	}

	discarded, err := session.StageLiveUpdate(server.URL, "fixture-model", "unused-fixture-credential", true)
	if err != nil {
		t.Fatal(err)
	}
	if err := session.Start(1, "during save"); err == nil {
		t.Fatal("started a turn while settings were pending")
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
}

func TestUserTextSurvivesRotation(t *testing.T) {
	const next = "second-fixture-key"
	const prompt = "Keep this text: " + fixtureKey + " and " + next
	network := newFixtureNetwork(t)
	type request struct {
		auth    string
		matches int
	}
	requests := make(chan request, 1)
	server := network.server(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Input []struct {
				Role    string
				Content []struct{ Text string }
			}
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Error(err)
		}
		req := request{auth: r.Header.Get("Authorization")}
		for _, item := range body.Input {
			if item.Role == "user" && len(item.Content) == 1 && item.Content[0].Text == prompt {
				req.matches++
			}
		}
		requests <- req
		reply := fixtureDone
		if req.auth == "Bearer "+next {
			reply = strings.Replace(reply, "Wire exchange complete.", fixtureKey, 1)
		}
		fmt.Fprint(w, responseWithText(reply))
	}), false)
	sink := make(testSink, 10)
	session, err := NewLiveSession(testRunner{}, sink, fixtureState, server.URL, "fixture-model", fixtureKey, true)
	if err != nil {
		t.Fatal(err)
	}
	for index, test := range []struct {
		path, key, text string
		matches         int
	}{
		{"", fixtureKey, prompt, 1},
		{"", next, prompt, 2},
		{"", "third-fixture-key", "keep history", 2},
		{"/other", "fourth-fixture-key", "new destination", 0},
	} {
		if index > 0 {
			update, err := session.StageLiveUpdate(server.URL+test.path, "fixture-model", test.key, true)
			if err != nil {
				t.Fatal(err)
			}
			update.Commit()
		}
		id := int64(index + 1)
		if err := session.Start(id, test.text); err != nil {
			t.Fatal(err)
		}
		assertWait(t, sink, id, 1)
		got := receive(t, sink).event
		if got.Kind != "completed" || (test.key == next && got.Text != fixtureKey) {
			t.Fatalf("turn %d: %+v", id, got)
		}
		req := receive(t, requests)
		if req.auth != "Bearer "+test.key || req.matches != test.matches {
			t.Fatalf("turn %d: wrong authorization or user text, got %d matching messages, want %d", id, req.matches, test.matches)
		}
	}
}

func TestRotationProtectsActiveKeyInGuestHistoryAndEvents(t *testing.T) {
	const replacement = "replacement-fixture-credential"
	network := newFixtureNetwork(t)
	var sequence atomic.Int32
	server := network.server(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(r.Body)
		if err != nil || strings.Contains(string(body), replacement) || r.Header.Get("Authorization") != "Bearer "+replacement {
			t.Error("unexpected authorization or body after rotation")
		}
		switch sequence.Add(1) {
		case 1:
			fmt.Fprint(w, `{"output":[`+fixtureCall+`]}`)
		case 2:
			fmt.Fprint(w, responseWithText(fixtureDone))
		case 3:
			echo := strings.Replace(fixtureCall, "printf fixture", "printf "+replacement, 1)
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
		if !ok || string(launch.Command) != "printf fixture" || string(launch.Directory) != "/guest" ||
			len(env) != 1 || env["START"] != "initial" {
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
		if strings.Contains(payload, replacement) {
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
	if got := receive(t, sink).event; got.Kind != "command_finished" || got.Stdout != fixtureKey || got.Stderr != "[redacted]" {
		t.Fatalf("unexpected command output after rotation: %+v", got)
	}
	assertWait(t, sink, 1, 2)
	if got := receive(t, sink).event; got.Kind != "completed" {
		t.Fatalf("completion = %+v", got)
	}
	if session.agent.Cwd() != "/guest" {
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
	if err != nil || strings.Contains(string(history), replacement) || launches.Load() != 1 {
		t.Fatal("a credential reached history or an unsafe command reached the guest")
	}
}
