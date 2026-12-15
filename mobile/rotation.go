package mobile

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"slices"
	"strings"

	"github.com/clnkr-ai/clnkr"
)

type liveSession struct {
	destination string
	startupDir  string
	startupEnv  map[string]string
	pending     *LiveUpdate
}

// LiveUpdate reserves an idle session until Commit or Discard.
type LiveUpdate struct {
	session     *Session
	destination string
	model       waitModel
	agent       *clnkr.Agent
}

// StageLiveUpdate validates a replacement without changing the active session.
// Only a different canonical destination starts a fresh agent.
func (s *Session) StageLiveUpdate(baseURL, modelID, apiKey string, allowHTTP bool) (*LiveUpdate, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.live == nil || s.live.pending != nil || s.cancel != nil || s.unusable {
		return nil, errors.New("the live session is unavailable for a settings update")
	}

	credentials := s.model.credentials.including(apiKey)
	base, model, err := prepareLiveModel(baseURL, modelID, apiKey, allowHTTP, credentials)
	if err != nil {
		return nil, err
	}
	// The startup state remains available for subsequent destination changes.
	if credentials.inGuestState(s.live.startupDir, s.live.startupEnv) {
		return nil, errors.New("the API key appears in the guest startup state")
	}
	update := &LiveUpdate{session: s, destination: base.String(), model: model}
	if update.destination == s.live.destination {
		history, err := json.Marshal(s.agent.Messages())
		if err != nil || credentials.inJSON(history) || credentials.inGuestState(s.agent.Cwd(), s.agent.Env()) {
			return nil, errors.New("the API key conflicts with the retained conversation or guest state")
		}
	} else {
		update.agent = clnkr.NewAgent(s.model, s.guest, s.live.startupDir)
		update.agent.SetEnv(s.live.startupEnv)
		update.agent.ActProtocol = clnkr.ActProtocolToolCalls
		update.agent.AllowDirectReplies = true
		update.agent.MaxSteps = s.agent.MaxSteps
	}
	s.live.pending = update
	return update, nil
}

// Commit activates the staged update after settings persistence succeeds.
func (u *LiveUpdate) Commit() { u.finish(true) }

// Discard releases the reservation and leaves the session usable as before.
func (u *LiveUpdate) Discard() { u.finish(false) }

func (u *LiveUpdate) finish(commit bool) {
	s := u.session
	if s == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.live.pending != u {
		return
	}
	if commit {
		*s.model = u.model
		s.guest.credentials = u.model.credentials
		if u.agent != nil {
			s.agent = u.agent
		}
		s.live.destination = u.destination
	}
	u.model = waitModel{}
	u.agent = nil
	s.live.pending = nil
}

// Credentials remain blocked for the lifetime of the live session after rotation.
type credentialSet []string

func (keys credentialSet) including(key string) credentialSet {
	if key == "" || slices.Contains(keys, key) {
		return keys
	}
	return append(slices.Clone(keys), key)
}

func (keys credentialSet) contains(value string) bool {
	for _, key := range keys {
		if strings.Contains(value, key) {
			return true
		}
	}
	return false
}

func (keys credentialSet) inJSON(data []byte) bool {
	for _, key := range keys {
		if screenModelJSON(data, key, 0) != nil {
			return true
		}
	}
	return false
}

func (keys credentialSet) inGuestState(dir string, env map[string]string) bool {
	if keys.contains(dir) {
		return true
	}
	for name, value := range env {
		if keys.contains(name + "=" + value) {
			return true
		}
	}
	return false
}

func (keys credentialSet) redact(value string) string {
	for _, key := range keys {
		value = strings.ReplaceAll(value, key, "[redacted]")
	}
	if keys.contains(value) {
		return ""
	}
	return value
}

type screenedModelTransport struct {
	next        http.RoundTripper
	credentials credentialSet
}

var errModelPreflight = errors.New("model request passed local validation")

func checkLiveRequests(model clnkr.Model) error {
	// The screening transport has no network delegate during validation.
	ctx := context.Background()
	_, queryErr := model.Query(ctx, nil)
	_, finalErr := model.(clnkr.FinalSummaryModel).QueryFinal(ctx, nil)
	if !errors.Is(queryErr, errModelPreflight) || !errors.Is(finalErr, errModelPreflight) {
		return errors.New("the API key conflicts with the model request fields")
	}
	return nil
}

func (t *screenedModelTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	safe := t.safeRequest(req)
	if !safe || t.next == nil {
		if req.Body != nil {
			req.Body.Close()
		}
		if safe {
			return nil, errModelPreflight
		}
		return nil, errModelRequest
	}
	return t.next.RoundTrip(req)
}

func (t *screenedModelTransport) safeRequest(req *http.Request) bool {
	// The Responses provider constructs each request from a replayable JSON body.
	if req.GetBody == nil || t.credentials.contains(req.URL.String()) {
		return false
	}
	replay, err := req.GetBody()
	if err != nil {
		return false
	}
	defer replay.Close()
	body, err := io.ReadAll(replay)
	return err == nil && !t.credentials.inJSON(body)
}
