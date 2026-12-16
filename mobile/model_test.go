package mobile

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
)

const (
	fixtureState = `{"directory":"L2d1ZXN0","environment":[{"name":"U1RBUlQ=","value":"aW5pdGlhbA=="}]}`
	fixtureCall  = `{"type":"function_call","name":"bash","call_id":"call_1","arguments":"{\"command\":\"printf fixture\",\"workdir\":null}"}`
	fixtureDone  = `{"turn":{"type":"done","bash":null,"question":null,"summary":"Wire exchange complete.","verification":{"status":"verified","checks":[{"command":"printf fixture","outcome":"passed","evidence":"The controlled fixture returned the expected result."}]},"known_risks":[],"reasoning":null}}`
)

func responseWithText(parts ...string) string {
	content := make([]map[string]string, 0, len(parts))
	for _, part := range parts {
		content = append(content, map[string]string{"type": "output_text", "text": part})
	}
	body, _ := json.Marshal(map[string]any{"output": []any{
		map[string]any{"type": "message", "role": "assistant", "content": content},
	}})
	return string(body)
}

func TestLiveResponsesExchangeAndRotation(t *testing.T) {
	network := newFixtureNetwork(t)
	type wireRequest struct {
		key  string
		body string
		path string
	}
	requests := make(chan wireRequest, 2)
	var sequence atomic.Int32
	server := network.server(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "POST" {
			t.Errorf("unexpected Responses request %s %s", r.Method, r.URL.Path)
		}
		body, err := io.ReadAll(r.Body)
		if err != nil {
			t.Error(err)
		}
		requests <- wireRequest{r.Header.Get("Authorization"), string(body), r.URL.Path}
		step := sequence.Add(1)
		if step == 1 {
			fmt.Fprint(w, `{"output":[{"type":"reasoning","encrypted_content":"fixture replay token"},`+fixtureCall+`]}`)
			return
		}
		if step%2 == 1 {
			call := strings.Replace(fixtureCall, "call_1", fmt.Sprintf("call_%d", step), 1)
			fmt.Fprint(w, `{"output":[`+call+`]}`)
			return
		}
		fmt.Fprint(w, responseWithText(fixtureDone))
	}), false)

	launches := make(chan string, 1)
	runner := testRunner{launch: func(id int64, request string, completion GuestCompletion) {
		launches <- request
		completion.Complete(id, `{"stdout":"Zml4dHVyZSBvdXQ=","stderr":"Zml4dHVyZSBlcnI=","outcome":{"type":"exit","exit_code":7},"state":{"directory":"L2Nob3Nlbg==","environment":[{"name":"U0FWRUQ=","value":"bGluZQp2YWx1ZQ=="}]}}`)
	}}
	sink := make(testSink, 20)
	if _, err := NewLiveSession(runner, sink, fixtureState, server.URL+"/v1", "fixture-model", fixtureKey, false); err == nil {
		t.Fatal("HTTP session accepted without approval")
	}
	session, err := NewLiveSession(runner, sink, fixtureState, server.URL+"/v1/", "fixture-model", fixtureKey, true)
	if err != nil {
		t.Fatal(err)
	}
	if err := session.Start(1, "first synthetic prompt"); err != nil {
		t.Fatal(err)
	}
	assertWait(t, sink, 1, 1)
	if got := receive(t, sink).event; got.Kind != "command_started" || got.Command != "printf fixture" || string(got.Directory) != "/guest" {
		t.Fatalf("command start = %+v", got)
	}
	if got := receive(t, sink).event; got.Kind != "command_finished" || got.Stdout != "fixture out" || got.Stderr != "fixture err" ||
		got.Outcome == nil || got.Outcome.ExitCode == nil || *got.Outcome.ExitCode != 7 {
		t.Fatalf("command result = %+v", got)
	}
	assertWait(t, sink, 1, 2)
	if got := receive(t, sink).event; got.Kind != "completed" || got.Text != "Wire exchange complete." {
		t.Fatalf("completion = %+v", got)
	}
	var launch guestRequest
	if err := json.Unmarshal([]byte(receive(t, launches)), &launch); err != nil {
		t.Fatal(err)
	}
	env, valid := launch.guestState.decode()
	if !valid || len(env) != 1 || env["START"] != "initial" || string(launch.Command) != "printf fixture" {
		t.Fatalf("unexpected initial guest request: %+v", launch)
	}

	first, second := receive(t, requests), receive(t, requests)
	if first.path != "/v1/responses" || second.path != first.path {
		t.Fatalf("Responses path = %s then %s", first.path, second.path)
	}
	if first.key != "Bearer "+fixtureKey || second.key != "Bearer "+fixtureKey ||
		strings.Contains(first.body, fixtureKey) || strings.Contains(second.body, fixtureKey) {
		t.Fatal("fixture key must appear only in Authorization")
	}
	var request struct {
		Model        string
		Instructions string
		Tools        []struct{ Name string }
	}
	if err := json.Unmarshal([]byte(first.body), &request); err != nil {
		t.Fatal(err)
	}
	if request.Model != "fixture-model" || len(request.Tools) != 1 || request.Tools[0].Name != "bash" ||
		!strings.Contains(request.Instructions, "friendly personal assistant") || strings.Contains(request.Instructions, "expert software engineer") || strings.Contains(request.Instructions, "<file-ops>") || !strings.Contains(request.Instructions, "<protocol>") ||
		strings.Contains(request.Instructions, "clnkr -p") || strings.Contains(request.Instructions, "clnkrd") {
		t.Fatal("first request did not use the mobile tool-call instructions")
	}
	for _, want := range []string{"function_call_output", "call_1", "fixture out", "fixture err", `exit_code\":7`, "fixture replay token", "/chosen"} {
		if !strings.Contains(second.body, want) {
			t.Errorf("follow-up request missing %q: %s", want, second.body)
		}
	}

	const rotatedKey = "second-synthetic-credential"
	const switchedKey = "third-synthetic-credential"
	for index, test := range []struct {
		name, path, model, key string
		keepState              bool
	}{
		{"after rotation", "/v1", "fixture-model", rotatedKey, true},
		{"after model change", "/v1/", "new-fixture-model", rotatedKey, true},
		{"after destination change", "/v2", "new-fixture-model", switchedKey, false},
	} {
		t.Run(test.name, func(t *testing.T) {
			id := int64(index + 2)
			update, err := session.StageLiveUpdate(server.URL+test.path, test.model, test.key, true)
			if err != nil {
				t.Fatal(err)
			}
			defer update.Discard()
			if err := session.Start(id, test.name); err == nil {
				t.Fatal("accepted a turn before committing the settings update")
			}
			update.Commit()
			if err := session.Start(id, "never send "+fixtureKey); err == nil {
				t.Fatal("accepted a prompt containing a former credential")
			}
			if err := session.Start(id, test.name); err != nil {
				t.Fatal(err)
			}
			assertWait(t, sink, id, 1)
			if got := receive(t, sink).event; got.Kind != "command_started" {
				t.Fatalf("command start = %+v", got)
			}
			if got := receive(t, sink).event; got.Kind != "command_finished" {
				t.Fatalf("command finish = %+v", got)
			}
			assertWait(t, sink, id, 2)
			if got := receive(t, sink).event; got.Kind != "completed" {
				t.Fatalf("completion = %+v", got)
			}
			initial, followUp := receive(t, requests), receive(t, requests)
			if err := json.Unmarshal([]byte(receive(t, launches)), &launch); err != nil {
				t.Fatal(err)
			}
			env, ok := launch.guestState.decode()
			dir := "/guest"
			if test.keepState {
				dir = "/chosen"
			}
			if !ok || string(launch.Directory) != dir || len(env) != 1 ||
				(test.keepState && env["SAVED"] != "line\nvalue") || (!test.keepState && env["START"] != "initial") {
				t.Fatalf("guest state: cwd %q (want %q), exports %#v, valid %t", launch.Directory, dir, env, ok)
			}
			if initial.path != strings.TrimSuffix(test.path, "/")+"/responses" || followUp.path != initial.path {
				t.Fatalf("updated Responses path = %s then %s", initial.path, followUp.path)
			}
			if initial.key != "Bearer "+test.key || followUp.key != initial.key {
				t.Fatal("the approved replacement credential was not used")
			}
			if !strings.Contains(initial.body, test.name) || !strings.Contains(initial.body, dir) ||
				!strings.Contains(initial.body, `"model":"`+test.model+`"`) {
				t.Fatal("the request did not use the expected model, prompt and working directory")
			}
			if !test.keepState && strings.Contains(initial.body, "fixture replay token") {
				t.Error("provider replay crossed the destination boundary")
			}
			if test.name != "after rotation" && strings.Contains(initial.body, "after rotation") != test.keepState {
				t.Error("unexpected conversation from the rotated session")
			}
			for _, marker := range []string{"first synthetic prompt", "fixture out", "/chosen"} {
				if strings.Contains(initial.body, marker) != test.keepState {
					t.Errorf("unexpected retained request data for %q", marker)
				}
			}
			for _, key := range []string{fixtureKey, rotatedKey, switchedKey} {
				if strings.Contains(initial.body, key) || strings.Contains(followUp.body, key) {
					t.Error("a key reached a model request body")
				}
			}
		})
	}
}

func TestLiveResponsesFinalSummaryUsesDoneOnlySchema(t *testing.T) {
	network := newFixtureNetwork(t)
	requests := make(chan string, 2)
	var sequence atomic.Int32
	server := network.server(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		requests <- string(body)
		if sequence.Add(1) == 1 {
			fmt.Fprint(w, `{"output":[`+fixtureCall+`]}`)
		} else {
			fmt.Fprint(w, responseWithText(fixtureDone))
		}
	}), false)
	runner := testRunner{launch: func(id int64, _ string, completion GuestCompletion) {
		completion.Complete(id, `{"outcome":{"type":"exit","exit_code":0}}`)
	}}
	sink := make(testSink, 10)
	session, err := NewLiveSession(runner, sink, fixtureState, server.URL, "fixture-model", fixtureKey, true)
	if err != nil {
		t.Fatal(err)
	}
	session.agent.MaxSteps = 1
	update, err := session.StageLiveUpdate(server.URL+"/", "fixture-model", "summary-rotation-fixture", true)
	if err != nil {
		t.Fatal(err)
	}
	update.Commit()
	if err := session.Start(1, "run one command"); err != nil {
		t.Fatal(err)
	}
	assertWait(t, sink, 1, 1)
	receive(t, sink)
	receive(t, sink)
	assertWait(t, sink, 1, 2)
	if got := receive(t, sink).event; got.Kind != "completed" {
		t.Fatalf("final summary event = %+v", got)
	}
	receive(t, requests)
	body := receive(t, requests)
	var final struct {
		Tools json.RawMessage
		Text  struct {
			Format struct {
				Schema json.RawMessage
			}
		}
	}
	if err := json.Unmarshal([]byte(body), &final); err != nil {
		t.Fatal(err)
	}
	schema := string(final.Text.Format.Schema)
	if len(final.Tools) != 0 || !strings.Contains(schema, `"done"`) ||
		strings.Contains(schema, `"act"`) || strings.Contains(schema, `"clarify"`) {
		t.Fatalf("expected done-only schema and no tools, got %s", body)
	}
}

func TestLiveResponsesCancelRequest(t *testing.T) {
	network := newFixtureNetwork(t)
	started, canceled := make(chan struct{}), make(chan struct{})
	server := network.server(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) {
		io.Copy(io.Discard, r.Body)
		close(started)
		<-r.Context().Done()
		close(canceled)
	}), false)
	sink := make(testSink, 10)
	session, err := NewLiveSession(testRunner{}, sink, fixtureState, server.URL, "fixture-model", fixtureKey, true)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { session.Cancel(1) })
	if err := session.Start(1, "cancel this wire request"); err != nil {
		t.Fatal(err)
	}
	receive(t, started)
	if _, err := session.StageLiveUpdate(server.URL, "fixture-model", "busy-turn-fixture-key", true); err == nil {
		t.Fatal("staged a key replacement during an active turn")
	}
	session.Cancel(1)
	receive(t, canceled)
	assertWait(t, sink, 1, 1)
	if got := receive(t, sink).event; got.Kind != "cancelled" {
		t.Fatalf("terminal event = %+v", got)
	}
}

func TestLiveResponsesReportsSanitizedRedirect(t *testing.T) {
	network := newFixtureNetwork(t)
	var unapproved atomic.Int32
	target := network.server(http.HandlerFunc(func(_ http.ResponseWriter, _ *http.Request) {
		unapproved.Add(1)
	}), false)
	server := network.server(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Location", strings.Replace(target.URL, "http://", "http://user:secret@", 1)+"/v1/responses?token="+fixtureKey+"#private")
		w.WriteHeader(http.StatusTemporaryRedirect)
	}), false)
	sink := make(testSink, 10)
	session, err := NewLiveSession(testRunner{}, sink, fixtureState, server.URL+"/v1", "fixture-model", fixtureKey, true)
	if err != nil {
		t.Fatal(err)
	}
	if err := session.Start(1, "do not forward this prompt"); err != nil {
		t.Fatal(err)
	}
	assertWait(t, sink, 1, 1)
	if got := receive(t, sink).event; got.Kind != "setup_required" || got.Destination != target.URL+"/v1/responses" {
		t.Fatalf("setup event = %+v", got)
	}
	if unapproved.Load() != 0 {
		t.Fatal("the unapproved target received a redirected request")
	}
}

func TestLiveResponsesRejectsCredentialEchoBeforeRetention(t *testing.T) {
	network := newFixtureNetwork(t)
	escapedKey := `\u0066` + fixtureKey[1:]
	args, _ := json.Marshal(`{"command":"echo ` + escapedKey + `","workdir":null}`)
	cleanCall := `{"output":[` + fixtureCall + `]}`
	split := strings.Split(strings.Replace(fixtureDone, "Wire exchange complete.", escapedKey, 1), `\u0066ix`)
	for _, test := range []struct {
		name   string
		status int
		body   string
	}{
		{"authentication", 401, `{"error":{"message":"Invalid credential"}}`},
		{"authentication echo", 401, `{"error":{"message":"` + escapedKey + `"}}`},
		{"executable argument", 200, `{"output":[{"type":"function_call","name":"bash","call_id":"call_1","arguments":` + string(args) + `}]}`},
		{"opaque replay", 200, `{"output":[{"type":"reasoning","encrypted_content":"` + escapedKey + `"},` + fixtureCall + `]}`},
		{"unknown nested string after tool call", 200, cleanCall[:len(cleanCall)-1] + `,"unknown":{"nested":["` + escapedKey + `"]}}`},
		{"duplicate unknown field name", 200, cleanCall[:len(cleanCall)-1] + `,"` + escapedKey + `":0,"` + escapedKey + `":1}`},
		{"suggested reply", 200, responseWithText(`{"turn":{"type":"clarify","question":"Which one?","choices":["` + escapedKey + `"]}}`)},
		{"structured final text", 200, responseWithText(strings.Replace(fixtureDone, "Wire exchange complete.", escapedKey, 1))},
		{"joined final text", 200, responseWithText(split[0]+`\u0066i`, "x"+split[1])},
		{"oversized response", 200, cleanCall + strings.Repeat(" ", 1<<20) + fixtureKey},
	} {
		t.Run(test.name, func(t *testing.T) {
			server := network.server(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				w.WriteHeader(test.status)
				fmt.Fprint(w, test.body)
			}), false)
			var launches atomic.Int32
			runner := testRunner{launch: func(id int64, _ string, completion GuestCompletion) {
				launches.Add(1)
				completion.Complete(id, `{"outcome":{"type":"exit","exit_code":0}}`)
			}}
			sink := make(testSink, 10)
			session, err := NewLiveSession(runner, eventFunc(func(id int64, payload string) {
				if strings.Contains(payload, fixtureKey) || strings.Contains(payload, "Invalid credential") {
					t.Error("the bridge received raw provider data")
				}
				sink.Event(id, payload)
			}), fixtureState, server.URL, "fixture-model", fixtureKey, true)
			if err != nil {
				t.Fatal(err)
			}
			if err := session.Start(1, "synthetic prompt"); err != nil {
				t.Fatal(err)
			}
			assertWait(t, sink, 1, 1)
			got := receive(t, sink).event
			if got.Kind != "failed" {
				t.Fatalf("terminal event = %+v", got)
			}
			if test.status == http.StatusUnauthorized && got.Text != "The model endpoint rejected the API key." {
				t.Fatalf("credential rejection event = %+v", got)
			}
			if launches.Load() != 0 {
				t.Fatal("the model was allowed to launch a command before its response cleared screening")
			}
			for _, message := range session.agent.Messages() {
				if message.Role == "assistant" {
					t.Errorf("clnkr retained a rejected response")
				}
			}
		})
	}
}

func TestLiveResponsesRejectsCredentialInResolvedWorkdir(t *testing.T) {
	network := newFixtureNetwork(t)
	const key = "fixture-key/only-for-wire-tests"
	const workdir = "fixture-key/placeholder/../only-for-wire-tests"
	args, err := json.Marshal(`{"command":"pwd","workdir":"` + workdir + `"}`)
	if err != nil {
		t.Fatal(err)
	}
	server := network.server(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		fmt.Fprint(w, `{"output":[{"type":"function_call","name":"bash","call_id":"call_1","arguments":`+string(args)+`}]}`)
	}), false)
	var launches atomic.Int32
	runner := testRunner{launch: func(id int64, _ string, completion GuestCompletion) {
		launches.Add(1)
		completion.Complete(id, `{"outcome":{"type":"exit","exit_code":0}}`)
	}}
	sink := make(testSink, 10)
	session, err := NewLiveSession(runner, sink, fixtureState, server.URL, "fixture-model", key, true)
	if err != nil {
		t.Fatal(err)
	}
	if err := session.Start(1, "check the guest path"); err != nil {
		t.Fatal(err)
	}
	assertWait(t, sink, 1, 1)
	if got := receive(t, sink).event; got.Kind != "failed" {
		t.Fatalf("terminal event = %+v", got)
	}
	if launches.Load() != 0 {
		t.Error("a credential-bearing directory reached the guest")
	}
	for _, message := range session.agent.Messages() {
		if message.Role == "assistant" {
			t.Error("clnkr retained a command with a credential-bearing resolved directory")
		}
	}
}

func TestConversationWithoutBash(t *testing.T) {
	for _, tc := range []struct {
		name, kind, turn, text string
		choices                []string
	}{
		{"question only", "clarification", `{"turn":{"type":"clarify","question":"How many people?"}}`, "How many people?", nil},
		{"suggestions", "clarification", `{"turn":{"type":"clarify","question":"How many people?","choices":["Two","Four"]}}`, "How many people?", []string{"Two", "Four"}},
		{"empty choices", "clarification", `{"turn":{"type":"clarify","question":"How many people?","choices":[]}}`, "How many people?", nil},
		{"invalid choices", "clarification", `{"turn":{"type":"clarify","question":"How many people?","choices":true}}`, "How many people?", nil},
		{"mixed choices", "clarification", `{"turn":{"type":"clarify","question":"How many people?","choices":[" Two ","",23,"Two",null,"Four"]}}`, "How many people?", []string{"Two", "Four"}},
		{"completed", "completed", `{"turn":{"type":"done","summary":"Try bean tacos.","verification":{"status":"not_verified","checks":[]},"known_risks":[]}}`, "Try bean tacos.", nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var calls atomic.Int32
			server := newFixtureNetwork(t).server(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				fmt.Fprint(w, responseWithText(tc.turn))
			}), false)
			sink := make(testSink, 10)
			session, err := NewLiveSession(testRunner{}, sink, fixtureState, server.URL, "fixture-model", fixtureKey, true)
			if err != nil {
				t.Fatal(err)
			}
			if err := session.Start(1, "Help me plan dinner."); err != nil {
				t.Fatal(err)
			}
			assertWait(t, sink, 1, 1)
			if got := receive(t, sink).event; got.Kind != tc.kind || got.Text != tc.text || !slices.Equal(got.Choices, tc.choices) {
				t.Fatalf("conversation event = %+v", got)
			}
			if n := calls.Load(); n != 1 {
				t.Fatalf("model requests = %d, want 1", n)
			}
		})
	}
}
