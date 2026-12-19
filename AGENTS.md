# Clanky

Clanky uses the clnkr Go library to run a personal assistant on iOS.

## Where to make a change

- In `App/`, manage model settings, ask for permission to share data and
  show the conversation.
- In `mobile/`, supply the assistant’s system prompt, start and cancel runs,
  translate clnkr events for Swift and implement clnkr’s `Executor`
  interface. Run Bash in the on-device Linux guest through `Guest/`.
- In clnkr, implement the agent loop, transcript, turn validation and
  completion rules. Keep provider requests, response parsing and HTTP
  behavior there, including redirects, proxies and retries.

Use clnkr’s typed events and errors. If a model fails to follow the
protocol, reproduce the failure in clnkr. Do not add a workaround for
that model in Clanky.

During family setup, Clanky refuses redirects and checks that the server
lists the selected model. For live model requests, enforce the approved
destination in clnkr’s provider adapter.

Check the revision and patches in `Scripts/prepare-clnkr.sh`. The adjacent
clnkr checkout can differ from the code Clanky builds. If the public API
lacks a feature, propose the smallest change in clnkr. When Clanky adopts
that change, remove the patch and any code that only supported it.

## Credential handling

Clanky protects credentials that users enter in model settings. Users
decide what to include in their conversations.

- Store API keys in Keychain. Send a key only to the server the user
  approved, through the provider's authentication mechanism.
- Keep keys from settings out of app-generated prompts, logs, diagnostics
  and the Linux guest. Never pass a key to the guest in a command, file
  or environment variable.
- Preserve the text users choose to send. Do not block or rewrite a
  message because it contains a secret or matches a configured key.
- Do not scan serialized model requests for credential matches. Use
  synthetic keys in tests to verify where Clanky puts credentials.
