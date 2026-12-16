package mobile

import (
	"context"
	"encoding/json"
	"errors"
	"path/filepath"
	"slices"
	"strings"
	"sync"

	"github.com/clnkr-ai/clnkr"
)

// EventSink receives ordered JSON events from a turn's Go goroutine.
// Terminal kinds are completed, clarification, cancelled, failed, guest_cleanup_failed and setup_required.
// The optional destination in setup_required is a display URL for the redirected request.
// A wait_id pairs model wait events, and directory contains base64 guest path bytes.
type EventSink interface {
	Event(turnID int64, eventJSON string)
}

// Session owns a single agent and accepts one turn at a time.
type Session struct {
	agent *clnkr.Agent
	guest *guestExecutor
	sink  EventSink
	model *waitModel
	live  *liveSession

	mu       sync.Mutex
	lastID   int64
	cancel   context.CancelFunc
	unusable bool
}

type bridgeEvent struct {
	Kind        string                `json:"kind"`
	Text        string                `json:"text,omitempty"`
	Choices     []string              `json:"choices,omitempty"`
	Command     string                `json:"command,omitempty"`
	Directory   []byte                `json:"directory,omitempty"`
	WaitID      int64                 `json:"wait_id,omitempty"`
	Stdout      string                `json:"stdout,omitempty"`
	Stderr      string                `json:"stderr,omitempty"`
	Outcome     *clnkr.CommandOutcome `json:"outcome,omitempty"`
	Destination string                `json:"destination,omitempty"`
}

func newSession(model clnkr.Model, guest *guestExecutor, sink EventSink, directory string, env map[string]string) *Session {
	return newSessionWithModel(waitModel{Model: model}, guest, sink, directory, env)
}

func newSessionWithModel(model waitModel, guest *guestExecutor, sink EventSink, directory string, env map[string]string) *Session {
	agent := clnkr.NewAgent(&model, guest, directory)
	agent.SetEnv(env)
	return &Session{agent: agent, guest: guest, sink: sink, model: &model}
}

// Start accepts a new turn ID and runs the prompt asynchronously.
func (s *Session) Start(turnID int64, prompt string) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	if s.agent == nil || s.sink == nil {
		return errors.New("session is not configured")
	}
	if s.unusable {
		return errors.New("guest cleanup failed; restart the app before starting another turn")
	}
	if s.cancel != nil {
		return errors.New("a turn is already active")
	}
	if s.live != nil && s.live.pending != nil {
		return errors.New("a settings update is pending")
	}
	if s.model.credentials.contains(prompt) {
		return errors.New("the prompt contains a model credential")
	}
	if turnID <= s.lastID {
		return errors.New("turn ID must increase")
	}

	ctx, cancel := context.WithCancel(context.Background())
	s.lastID = turnID
	s.cancel = cancel
	go s.run(ctx, turnID, prompt)
	return nil
}

// Cancel requests cancellation for the matching active turn.
func (s *Session) Cancel(turnID int64) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.cancel != nil && s.lastID == turnID {
		s.cancel()
	}
}

func (s *Session) run(ctx context.Context, turnID int64, prompt string) {
	credentials := s.model.credentials
	emit := func(event bridgeEvent) { s.emit(turnID, event, credentials) }
	var waitID int64
	ctx = context.WithValue(ctx, modelDirectoryKey{}, s.agent.Cwd)
	ctx = context.WithValue(ctx, modelWaitKey{}, modelWait(func() func() {
		waitID++
		id := waitID
		emit(bridgeEvent{Kind: "model_wait_started", WaitID: id})
		return func() {
			emit(bridgeEvent{Kind: "model_wait_finished", WaitID: id})
		}
	}))
	var answer string
	var clarification *clnkr.ClarifyTurn
	var cancelMessage string
	s.agent.Notify = func(event clnkr.Event) {
		switch event := event.(type) {
		case clnkr.EventResponse:
			if done, ok := event.Turn.(*clnkr.DoneTurn); ok {
				answer = done.Summary
			} else if clarify, ok := event.Turn.(*clnkr.ClarifyTurn); ok {
				clarification = clarify
			}
		case clnkr.EventCommandStart:
			emit(bridgeEvent{
				Kind: "command_started", Command: event.Command, Directory: []byte(event.Dir),
			})
		case clnkr.EventCommandDone:
			if s.guest.cleanupFailure != "" {
				s.Cancel(turnID)
			}
			if ctx.Err() != nil {
				cancelMessage = event.Outcome.Message
			}
			emit(bridgeEvent{
				Kind: "command_finished", Command: event.Command,
				Stdout: event.Stdout, Stderr: event.Stderr, Outcome: &event.Outcome,
			})
		case clnkr.EventProtocolFailure:
			reason := event.Reason
			if len(credentials) != 0 {
				reason = "The model sent a response that did not follow the protocol."
			}
			emit(bridgeEvent{Kind: "protocol_failure", Text: reason})
		}
	}
	err := s.agent.Run(ctx, prompt)
	s.agent.Notify = nil

	s.mu.Lock()
	terminal := "completed"
	var redirect *redirectDestinationError
	switch {
	case s.guest.cleanupFailure != "":
		s.unusable = true
		terminal = "guest_cleanup_failed"
	case ctx.Err() != nil || errors.Is(err, context.Canceled):
		terminal = "cancelled"
	case errors.Is(err, clnkr.ErrClarificationNeeded) && clarification != nil && clarification.Question != "":
		terminal = "clarification"
	case errors.As(err, &redirect):
		terminal = "setup_required"
	case err != nil:
		terminal = "failed"
	}
	s.cancel()
	s.cancel = nil
	s.mu.Unlock()

	event := bridgeEvent{Kind: terminal}
	switch terminal {
	case "clarification":
		answer = clarification.Question
		event.Choices = clarification.Choices
	case "guest_cleanup_failed":
		answer = s.guest.cleanupFailure
	case "cancelled":
		answer = cancelMessage
	case "setup_required":
		answer = "Enter the new API base URL and key before submitting again."
		event.Destination = redirect.target
	case "failed":
		answer = "The model could not finish the turn."
		if errors.Is(err, errModelCredential) {
			answer = "The model endpoint rejected the API key."
		}
	}
	event.Text = answer
	emit(event)
}

type modelWaitKey struct{}

type modelDirectoryKey struct{}

type modelWait func() func()

type waitModel struct {
	clnkr.Model
	credentials credentialSet
}

func (m waitModel) Query(ctx context.Context, messages []clnkr.Message) (clnkr.Response, error) {
	return m.query(ctx, m.Model.Query, messages)
}

func (m waitModel) QueryFinal(ctx context.Context, messages []clnkr.Message) (clnkr.Response, error) {
	if final, ok := m.Model.(clnkr.FinalSummaryModel); ok {
		return m.query(ctx, final.QueryFinal, messages)
	}
	return m.Query(ctx, messages)
}

func (m waitModel) query(ctx context.Context, query func(context.Context, []clnkr.Message) (clnkr.Response, error), messages []clnkr.Message) (clnkr.Response, error) {
	begin := ctx.Value(modelWaitKey{}).(modelWait)
	end := begin()
	defer end()
	response, err := query(ctx, messages)
	if len(m.credentials) == 0 {
		return response, err
	}
	if err != nil {
		var redirect *redirectDestinationError
		switch {
		case errors.As(err, &redirect):
			return clnkr.Response{}, redirect
		case errors.Is(err, clnkr.ErrContextLengthExceeded):
			return clnkr.Response{}, clnkr.ErrContextLengthExceeded
		case errors.Is(err, errModelCredential):
			return clnkr.Response{}, errModelCredential
		default:
			return clnkr.Response{}, errModelRequest
		}
	}
	directory := ctx.Value(modelDirectoryKey{}).(func() string)
	for _, key := range m.credentials {
		if err := screenParsedResponse(response, key); err != nil {
			return clnkr.Response{}, err
		}
		if turn, ok := response.Turn.(*clnkr.ActTurn); ok && resolvesToCredential(turn, directory(), key) {
			return clnkr.Response{}, errUnsafeResponse
		}
	}
	return response, nil
}

func resolvesToCredential(turn *clnkr.ActTurn, cwd, key string) bool {
	for _, action := range turn.Bash.Commands {
		workdir := action.Workdir
		if !filepath.IsAbs(workdir) {
			workdir = filepath.Join(cwd, workdir)
		}
		if strings.Contains(filepath.Clean(workdir), key) {
			return true
		}
	}
	return false
}

func (s *Session) emit(turnID int64, event bridgeEvent, credentials credentialSet) {
	if len(credentials) != 0 {
		redact := credentials.redact
		if credentials.contains(event.Destination) {
			event.Destination = ""
		}
		event.Text = redact(event.Text)
		event.Choices = slices.Clone(event.Choices)
		for i, choice := range event.Choices {
			event.Choices[i] = redact(choice)
		}
		event.Command = redact(event.Command)
		event.Stdout = redact(event.Stdout)
		event.Stderr = redact(event.Stderr)
		if len(event.Directory) != 0 {
			event.Directory = []byte(redact(string(event.Directory)))
		}
		if event.Outcome != nil {
			outcome := *event.Outcome
			outcome.Reason = redact(outcome.Reason)
			outcome.Message = redact(outcome.Message)
			event.Outcome = &outcome
		}
	}
	// These fields have fixed, JSON-serializable types.
	payload, _ := json.Marshal(event)
	s.sink.Event(turnID, string(payload))
}
