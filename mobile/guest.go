package mobile

import (
	"context"
	"encoding/json"
	"path"
	"strings"
	"sync"
	"sync/atomic"

	"github.com/clnkr-ai/clnkr"
)

// GuestRunner schedules a native command and returns promptly. It must call
// completion once per launch, including after cancellation or failure.
type GuestRunner interface {
	Launch(commandID int64, requestJSON string, completion GuestCompletion)
	Cancel(commandID int64)
}

// GuestCompletion accepts the result after the native runner finishes cleanup.
type GuestCompletion interface {
	Complete(commandID int64, resultJSON string)
}

type guestExecutor struct {
	runner         GuestRunner
	env            map[string]string
	cleanupFailure string
	credentials    credentialSet
}

var (
	_             clnkr.Executor            = (*guestExecutor)(nil)
	_             clnkr.ExecutorStateSetter = (*guestExecutor)(nil)
	nextCommandID atomic.Int64
)

const guestCleanupDeadline = "Guest process cleanup did not finish before the deadline."

// JSON represents byte slices as base64 strings.
type guestVariable struct {
	Name  []byte `json:"name"`
	Value []byte `json:"value"`
}

type guestState struct {
	Directory   []byte          `json:"directory"`
	Environment []guestVariable `json:"environment"`
}

type guestRequest struct {
	Command []byte `json:"command"`
	guestState
}

type guestResult struct {
	Stdout  []byte               `json:"stdout"`
	Stderr  []byte               `json:"stderr"`
	Outcome clnkr.CommandOutcome `json:"outcome"`
	State   json.RawMessage      `json:"state"`
}

func (g *guestExecutor) SetEnv(env map[string]string) {
	// The agent calls SetEnv and Execute serially and owns the snapshot.
	g.env = env
}

func (g *guestExecutor) Execute(ctx context.Context, command string, dir string) clnkr.CommandResult {
	if ctx.Err() != nil {
		return cancelledCommand(clnkr.CommandResult{})
	}
	if g.runner == nil {
		return guestFailure("guest runner is not configured")
	}
	if g.credentials.contains(command) || g.credentials.inGuestState(dir, g.env) {
		return guestFailure("the guest command contains a model credential")
	}
	state := guestState{Directory: []byte(dir)}
	if g.env != nil {
		state.Environment = make([]guestVariable, 0, len(g.env))
	}
	for name, value := range g.env {
		state.Environment = append(state.Environment, guestVariable{[]byte(name), []byte(value)})
	}
	request, err := json.Marshal(guestRequest{Command: []byte(command), guestState: state})
	if err != nil {
		return guestFailure("could not encode guest request")
	}
	if ctx.Err() != nil {
		return cancelledCommand(clnkr.CommandResult{})
	}

	id := nextCommandID.Add(1)
	completion := &guestCompletion{id: id, result: make(chan string, 1)}
	g.runner.Launch(id, string(request), completion)

	select {
	case payload := <-completion.result:
		result := g.decodeCompletion(payload)
		if ctx.Err() != nil {
			return cancelledCommand(result)
		}
		return result
	case <-ctx.Done():
		g.runner.Cancel(id)
		return cancelledCommand(g.decodeCompletion(<-completion.result))
	}
}

type guestCompletion struct {
	id     int64
	once   sync.Once
	result chan string
}

func (c *guestCompletion) Complete(commandID int64, resultJSON string) {
	if commandID == c.id {
		c.once.Do(func() { c.result <- resultJSON })
	}
}

func cancelledCommand(result clnkr.CommandResult) clnkr.CommandResult {
	switch result.Outcome.Type {
	case clnkr.CommandOutcomeCancelled, clnkr.CommandOutcomeError, clnkr.CommandOutcomeTimeout:
	default:
		result.Outcome = clnkr.CommandOutcome{Type: clnkr.CommandOutcomeCancelled}
	}
	result.PostCwd, result.PostEnv = "", nil
	return result
}

func (g *guestExecutor) decodeCompletion(payload string) clnkr.CommandResult {
	result := decodeGuestResult(payload)
	message := result.Outcome.Message
	// GuestRunner puts its cleanup deadline in the message for all three outcomes.
	if message == guestCleanupDeadline {
		g.cleanupFailure = message
	}
	// clnkr drops messages from cancellation outcomes.
	if g.cleanupFailure != "" || (result.Outcome.Type == clnkr.CommandOutcomeCancelled && message != "") {
		result.Outcome.Type = clnkr.CommandOutcomeError
	}
	if g.credentials.inGuestState(result.PostCwd, result.PostEnv) {
		result.PostCwd, result.PostEnv = "", nil
	}
	result.Stdout = g.credentials.redact(result.Stdout)
	result.Stderr = g.credentials.redact(result.Stderr)
	result.Outcome.Message = g.credentials.redact(result.Outcome.Message)
	result.Outcome.Reason = g.credentials.redact(result.Outcome.Reason)
	return result
}

func guestFailure(message string) clnkr.CommandResult {
	return clnkr.CommandResult{
		Outcome: clnkr.CommandOutcome{Type: clnkr.CommandOutcomeError, Message: message},
	}
}

func decodeGuestResult(payload string) clnkr.CommandResult {
	var reply guestResult
	if err := json.Unmarshal([]byte(payload), &reply); err != nil {
		return guestFailure("invalid guest result")
	}
	switch reply.Outcome.Type {
	case clnkr.CommandOutcomeExit:
		if reply.Outcome.ExitCode == nil {
			reply.Outcome = guestFailure("guest exit result has no status").Outcome
		}
	case clnkr.CommandOutcomeTimeout, clnkr.CommandOutcomeCancelled, clnkr.CommandOutcomeError:
	default:
		reply.Outcome = guestFailure("invalid guest outcome").Outcome
	}
	result := clnkr.CommandResult{
		Stdout: string(reply.Stdout), Stderr: string(reply.Stderr), Outcome: reply.Outcome,
	}
	if result.Outcome.Type != clnkr.CommandOutcomeExit {
		return result
	}
	var state guestState
	if err := json.Unmarshal(reply.State, &state); err == nil {
		if env, ok := state.decode(); ok {
			result.PostCwd, result.PostEnv = string(state.Directory), env
		}
	}
	return result
}

func (s guestState) decode() (map[string]string, bool) {
	dir := string(s.Directory)
	if !path.IsAbs(dir) || strings.ContainsRune(dir, 0) || s.Environment == nil {
		return nil, false
	}
	env := make(map[string]string, len(s.Environment))
	for _, variable := range s.Environment {
		name, value := string(variable.Name), string(variable.Value)
		if name == "" || strings.ContainsAny(name, "=\x00") ||
			variable.Value == nil || strings.ContainsRune(value, 0) {
			return nil, false
		}
		if _, exists := env[name]; exists {
			return nil, false
		}
		env[name] = value
	}
	return env, true
}
