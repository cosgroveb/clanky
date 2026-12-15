//go:build bridge_test

package mobile

import (
	"context"
	"errors"
	"strings"

	"github.com/clnkr-ai/clnkr"
)

// NewBridgeTestSession binds a synthetic model to the native protocol test.
func NewBridgeTestSession(runner GuestRunner, sink EventSink) *Session {
	return newSession(bridgeTestModel{}, &guestExecutor{runner: runner}, sink, "/guest\xff", map[string]string{
		"BYTE\xff": "line\n\xfe",
		"EMPTY":    "",
	})
}

type bridgeTestModel struct{}

func (bridgeTestModel) Query(_ context.Context, messages []clnkr.Message) (clnkr.Response, error) {
	var firstResult, secondResult bool
	for _, message := range messages {
		firstResult = firstResult || strings.Contains(message.Content, "fixture first stdout")
		secondResult = secondResult || (strings.Contains(message.Content, "fixture second stdout") &&
			strings.Contains(message.Content, "fixture stderr") && strings.Contains(message.Content, `"exit_code":7`))
	}
	if secondResult {
		return clnkr.Response{Turn: clnkr.DoneTurn{
			Summary: "Synthetic exchange complete",
			Verification: clnkr.CompletionVerification{
				Status: clnkr.VerificationVerified,
				Checks: []clnkr.VerificationCheck{{
					Command: "fixture-second", Outcome: "passed", Evidence: "Received both streams and exit status 7.",
				}},
			},
		}}, nil
	}

	command := "fixture-first"
	if firstResult {
		command = "fixture-second"
	} else if messages[0].Content != "synthetic prompt" {
		return clnkr.Response{}, errors.New("unexpected test prompt")
	}
	return clnkr.Response{Turn: clnkr.ActTurn{
		Bash: clnkr.BashBatch{Commands: []clnkr.BashAction{{Command: command}}},
	}}, nil
}
