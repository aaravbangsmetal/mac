# Security policy

Mac is a local-first computer-use agent. Security reports are taken seriously.

## What Mac promises

- API keys live in the macOS Keychain and in engine memory only. They are never logged, printed, persisted elsewhere or sent anywhere except their configured provider.
- Screen content, speech, typed text and model replies are never logged. Engine and app logs contain event names, IDs, timings and error codes only.
- Screen content, app content, web pages and model output are untrusted. A model can only request tool calls; the deterministic local gate in the engine decides what runs.
- Mac never clicks operating-system security prompts, login windows or Touch ID, and never types passwords.
- The engine never touches the screen, microphone, keyboard or UI. The app never calls a model.

## Reporting a vulnerability

Please do not open a public issue for a security problem. Use GitHub's private vulnerability reporting on this repository. Include a description, reproduction steps and the affected version. We will acknowledge the report and coordinate a fix before any disclosure.

## Out of scope

- Prompt injection that only changes a model's wording, without causing a tool call to run.
- Bugs that require a malicious local administrator or a compromised OS.
