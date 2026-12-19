# Clanky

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
