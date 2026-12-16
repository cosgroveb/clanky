package mobile

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"strings"

	"github.com/clnkr-ai/clnkr"
	"github.com/clnkr-ai/clnkr/mobileprovider"
)

const assistantPrompt = `You are Clanky, a friendly personal assistant on iOS. Help with everyday questions, plans, decisions, and tasks. Give the useful answer first, in plain language. Match the detail to the request. For advice, suggestions, writing, or conversation, reply directly with a done turn. Do not call Bash to print, compose, or verify a chat reply.

Answer directly when you can. Ask a short question when missing information would materially change the answer. Use Bash when a calculation, a file in your workspace, or another available tool would help. Bash runs inside an Alpine Linux guest. It does not give you access to the person's iPhone apps or accounts. Only claim actions or checks you actually performed.

<protocol>
Messages labeled state or resource_state describe the runtime. Answer the person’s request; these messages do not request an action.
For a command, call the bash tool with command and workdir. Use null for workdir to keep the current directory. Read stdout, stderr, and outcome before continuing.
For a reply, use the supplied response schema. Use done when you have an answer, including conversational answers that need no tool. Put the message for the person in summary. Keep protocol details out of the chat message.
Use clarify only when you need an answer from the person. Put the question in question. If there are a few likely answers, put short replies the person could send in choices. For open questions, use an empty array.
For done, include verification and known_risks. For a direct answer with no command checks, use status not_verified and an empty checks array. For checks you ran, report their actual outcome and evidence. Use an empty known_risks array when none apply. Set reasoning to null.
Example direct reply to "What can I make with eggs?":
{"turn":{"type":"done","summary":"Try scrambled eggs on toast.","verification":{"status":"not_verified","checks":[]},"known_risks":[],"reasoning":null}}
</protocol>`

var (
	errModelRequest    = errors.New("the model request failed")
	errModelCredential = errors.New("the model endpoint rejected the API key")
	errUnsafeResponse  = errors.New("the model returned a response that cannot be retained safely")
)

// NewLiveSession creates a fresh agent and HTTP client for one approved credential.
// initialStateJSON contains a base64 directory and base64 environment names and values.
// Set allowHTTP only after the user approves HTTP for this API base URL.
func NewLiveSession(runner GuestRunner, sink EventSink, initialStateJSON, baseURL, modelID, apiKey string, allowHTTP bool) (*Session, error) {
	var state guestState
	if runner == nil || sink == nil || json.Unmarshal([]byte(initialStateJSON), &state) != nil {
		return nil, errors.New("the initial guest state is invalid")
	}
	credentials := credentialSet(nil).including(apiKey)
	base, model, err := prepareLiveModel(baseURL, modelID, apiKey, allowHTTP, credentials)
	if err != nil {
		return nil, err
	}
	env, ok := state.decode()
	dir := string(state.Directory)
	if !ok || credentials.inGuestState(dir, env) {
		return nil, errors.New("the initial guest state is invalid")
	}
	session := newSessionWithModel(model, &guestExecutor{runner: runner, credentials: credentials}, sink, dir, env)
	session.agent.ActProtocol = clnkr.ActProtocolToolCalls
	session.agent.AllowDirectReplies = true
	session.live = &liveSession{destination: base.String(), startupDir: dir, startupEnv: env}
	return session, nil
}

func prepareLiveModel(baseURL, modelID, apiKey string, allowHTTP bool, credentials credentialSet) (url.URL, waitModel, error) {
	base, err := parseDestination(baseURL)
	if err != nil {
		return url.URL{}, waitModel{}, err
	}
	if base.Scheme == "http" && !allowHTTP {
		return url.URL{}, waitModel{}, errors.New("HTTP requires approval for this model destination")
	}
	if apiKey == "" || strings.ContainsFunc(apiKey, func(char rune) bool { return char < '!' || char > '~' }) {
		return url.URL{}, waitModel{}, errors.New("enter a valid API key")
	}
	modelID = strings.TrimSpace(modelID)
	if modelID == "" || credentials.contains(modelID) || credentials.contains(base.String()) || credentials.contains(baseURL) {
		return url.URL{}, waitModel{}, errors.New("enter a model ID and API base URL without the API key")
	}

	client := scopedModelClient(base, apiKey)
	transport := client.Transport
	screen := &screenedModelTransport{credentials: credentials}
	client.Transport = screen
	model := mobileprovider.NewResponses(base.String(), modelID, apiKey, assistantPrompt, client,
		func(status int, body []byte) error { return validateResponsesBody(status, body, credentials) })
	if err := checkLiveRequests(model); err != nil {
		return url.URL{}, waitModel{}, err
	}
	screen.next = transport
	return base, waitModel{Model: model, credentials: credentials}, nil
}

func validateResponsesBody(status int, body []byte, credentials credentialSet) error {
	if status == http.StatusUnauthorized || status == http.StatusForbidden {
		return errModelCredential
	}
	if credentials.inJSON(body) {
		return errUnsafeResponse
	}
	if status == http.StatusOK && !json.Valid(body) {
		return errUnsafeResponse
	}
	return nil
}

// screenModelJSON visits every string token, including duplicate and unknown fields.
// Responses can also carry JSON inside strings, such as Bash arguments and final turns.
func screenModelJSON(data []byte, key string, depth int) error {
	if bytes.Contains(data, []byte(key)) {
		return errUnsafeResponse
	}
	if !json.Valid(data) {
		return nil
	}
	if depth == 16 {
		return errUnsafeResponse
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	for {
		token, err := decoder.Token()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return errUnsafeResponse
		}
		if value, ok := token.(string); ok {
			if strings.Contains(value, key) {
				return errUnsafeResponse
			}
			trimmed := strings.TrimSpace(value)
			if trimmed != "" && strings.ContainsRune("{[\"", rune(trimmed[0])) {
				if err := screenModelJSON([]byte(trimmed), key, depth+1); err != nil {
					return err
				}
			}
		}
	}
}

// The adapter can join output fragments and normalize fields while parsing.
func screenParsedResponse(response clnkr.Response, key string) error {
	if err := screenModelJSON([]byte(response.Raw), key, 0); err != nil {
		return err
	}
	if response.ProtocolErr != nil && strings.Contains(response.ProtocolErr.Error(), key) {
		return errUnsafeResponse
	}
	if response.Turn == nil {
		return nil
	}
	data, err := json.Marshal(response.Turn)
	if err != nil {
		return errUnsafeResponse
	}
	return screenModelJSON(data, key, 0)
}
