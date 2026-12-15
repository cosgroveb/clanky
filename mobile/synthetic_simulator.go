//go:build clanky_simulator && (iossimulator || !ios)

package mobile

import (
	"context"
	"encoding/json"
	"errors"
	"runtime/debug"
	"syscall"
	"time"

	"github.com/clnkr-ai/clnkr"
)

const (
	statePrompt   = "Check guest state"
	cancelPrompt  = "Start guest child"
	cleanupPrompt = "Check guest cleanup"

	writeState = `/bin/busybox mkdir -p '/tmp/clanky state' && cd '/tmp/clanky state' || exit 1
export CLANKY_FIXTURE=$'first\nsecond'
printf 'state saved'`
	readState = `[[ $PWD == '/tmp/clanky state' && $CLANKY_FIXTURE == $'first\nsecond' ]] || exit 8
printf 'guest stdout: %s\n%s' "$PWD" "$CLANKY_FIXTURE"
printf 'guest stderr' >&2
exit 7`
	startChild = `/bin/busybox rm -f /tmp/clanky-child.pid
/bin/busybox sleep 120 &
child=$!
kill -0 "$child" || exit 1
printf '%s %s\n' "$$" "$child" >/tmp/clanky-child.pid
printf 'guest child started'
wait "$child"`
	checkCleanup = `read -r parent child </tmp/clanky-child.pid || exit 8
if kill -0 "$parent" 2>/dev/null || kill -0 "$child" 2>/dev/null; then
    printf 'guest process still alive' >&2
    exit 9
fi
printf 'guest parent and child stopped'`
)

// NewSimulatorSession wires the real agent to an offline model and native iSH.
func NewSimulatorSession(runner GuestRunner, sink EventSink, initialStateJSON string) *Session {
	var state guestState
	if runner == nil || sink == nil || json.Unmarshal([]byte(initialStateJSON), &state) != nil {
		return nil
	}
	env, ok := state.decode()
	if !ok {
		return nil
	}
	return newSession(simulatorModel{}, &guestExecutor{runner: runner}, sink, string(state.Directory), env)
}

// SimulatorGoFaultRecovers checks Go's signal handler after iSH installs its own.
func SimulatorGoFaultRecovers() (recovered bool) {
	page, err := syscall.Mmap(-1, 0, syscall.Getpagesize(), syscall.PROT_NONE, syscall.MAP_PRIVATE|syscall.MAP_ANON)
	if err != nil {
		return false
	}
	defer syscall.Munmap(page)
	defer debug.SetPanicOnFault(debug.SetPanicOnFault(true))
	defer func() { recovered = recover() != nil }()
	page[0] = 1
	return false
}

type simulatorModel struct{}

func (simulatorModel) Query(ctx context.Context, messages []clnkr.Message) (clnkr.Response, error) {
	for i := len(messages) - 1; i >= 0; i-- {
		if messages[i].Role != "user" {
			continue
		}
		results := messages[i+1:]
		switch messages[i].Content {
		case statePrompt:
			return stateScenario(ctx, results)
		case cancelPrompt:
			if result := lastResult(results); result != nil {
				return clnkr.Response{}, errors.New("guest child exited before cancellation")
			}
			return syntheticCommand("start-child", startChild, "/")
		case cleanupPrompt:
			result := lastResult(results)
			if result == nil {
				return syntheticCommand("check-cleanup", checkCleanup, "/")
			}
			if result.matches("guest parent and child stopped", "", 0) {
				return syntheticDone("Guest cleanup verified.", checkCleanup, "Both guest PIDs disappeared.")
			}
			return clnkr.Response{}, errors.New("guest cleanup check failed")
		}
	}
	return clnkr.Response{}, errors.New("unknown simulator scenario")
}

func stateScenario(ctx context.Context, messages []clnkr.Message) (clnkr.Response, error) {
	result := lastResult(messages)
	if result != nil {
		switch {
		case result.matches("state saved", "", 0):
			return syntheticCommand("read-state", readState, "")
		case result.matches("guest stdout: /tmp/clanky state\nfirst\nsecond", "guest stderr", 7):
			return syntheticDone("Guest state verified.", readState, "The next Bash process read the directory and export.")
		default:
			return clnkr.Response{}, errors.New("guest state check failed")
		}
	}
	timer := time.NewTimer(4 * time.Second)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return clnkr.Response{}, ctx.Err()
	case <-timer.C:
		return syntheticCommand("write-state", writeState, "/")
	}
}

type simulatorResult struct {
	Stdout  string
	Stderr  string
	Outcome clnkr.CommandOutcome
}

func lastResult(messages []clnkr.Message) *simulatorResult {
	for i := len(messages) - 1; i >= 0; i-- {
		tool := messages[i].BashToolResult
		if tool == nil {
			continue
		}
		var result simulatorResult
		if json.Unmarshal([]byte(tool.Content), &result) != nil {
			return &simulatorResult{}
		}
		return &result
	}
	return nil
}

func (r simulatorResult) matches(stdout, stderr string, exitCode int) bool {
	return r.Stdout == stdout && r.Stderr == stderr && r.Outcome.Type == clnkr.CommandOutcomeExit &&
		r.Outcome.ExitCode != nil && *r.Outcome.ExitCode == exitCode
}

func syntheticCommand(id, command, directory string) (clnkr.Response, error) {
	return clnkr.Response{Turn: clnkr.ActTurn{Bash: clnkr.BashBatch{Commands: []clnkr.BashAction{{
		ID: id, Command: command, Workdir: directory,
	}}}}}, nil
}

func syntheticDone(summary, command, evidence string) (clnkr.Response, error) {
	return clnkr.Response{Turn: clnkr.DoneTurn{Summary: summary, Verification: clnkr.CompletionVerification{
		Status: clnkr.VerificationVerified,
		Checks: []clnkr.VerificationCheck{{Command: command, Outcome: "passed", Evidence: evidence}},
	}}}, nil
}
