package mobile

import (
	"errors"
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

	base, model, err := prepareLiveModel(baseURL, modelID, apiKey, allowHTTP)
	if err != nil {
		return nil, err
	}
	// The startup state remains available for subsequent destination changes.
	if model.key.inGuestState(s.live.startupDir, s.live.startupEnv) {
		return nil, errors.New("the API key appears in the guest startup state")
	}
	update := &LiveUpdate{session: s, destination: base.String(), model: model}
	if update.destination != s.live.destination {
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
		s.guest.key = u.model.key
		if u.agent != nil {
			s.agent = u.agent
		}
		s.live.destination = u.destination
	}
	u.model = waitModel{}
	u.agent = nil
	s.live.pending = nil
}

type credential string

func (key credential) appearsIn(value string) bool {
	return key != "" && strings.Contains(value, string(key))
}

func (key credential) inGuestState(dir string, env map[string]string) bool {
	if key.appearsIn(dir) {
		return true
	}
	for name, value := range env {
		if key.appearsIn(name + "=" + value) {
			return true
		}
	}
	return false
}

func (key credential) redact(value string) string {
	if key == "" {
		return value
	}
	value = strings.ReplaceAll(value, string(key), "[redacted]")
	if key.appearsIn(value) {
		return ""
	}
	return value
}
