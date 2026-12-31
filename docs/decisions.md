# Decisions

Short records of choices that shape the code. Numbered; never reuse a number.

## D1 — Zig engine, native Swift app

The agent loop and providers are a Zig static library; the Mac app is Swift 6 with SwiftUI and AppKit. They talk through one C ABI and JSON messages. The engine never touches the OS UI and the app never calls a model.

## D2 — One process, no runtime

No helper daemons, local servers, Electron, Python or Node. The engine is linked statically into the app. Child processes are only allowed for a user-chosen route that needs one.

## D3 — macOS 26 on Apple silicon

Target macOS 26+ and arm64 only. Use SwiftUI and AppKit, system materials, SF Symbols and modern macOS APIs. No cross-platform abstractions.

## D4 — Keys in the Keychain and engine memory only

The app stores the provider key in the Keychain (generic password, `kSecAttrAccessibleAfterFirstUnlock`), sends it once in a `configure` message, and the engine keeps it in memory. Neither side logs, prints or persists it elsewhere.

## D5 — Never log content

Screen content, speech, typed text and model replies are never written to logs. Logs carry event names, IDs, timings and error codes.

## D6 — Deterministic local gate

The model can only request tool calls. `engine/src/gate.zig` returns allow, ask or deny from the tool name, arguments and the latest screen element map. The asking-first list cannot be weakened by settings or prompt text.

## D7 — Notch is one native panel

A single borderless non-activating `NSPanel` with a custom `NotchShape`, shielding window level, all-spaces behaviour and `sharingType = .none`. Long text goes to an answer card, not the notch.

## D8 — SwiftUI + AppKit, no web views

All UI is native SwiftUI and AppKit. Settings uses `NSWindowController` + `NavigationSplitView` + grouped `Form`. No WKWebView, no HTML UI.

## D9 — JSON lines over the C ABI

Every crossing is one UTF-8 JSON object. `mac_core_send` never blocks; the engine worker owns I/O. Events are newline terminated.

## D10 — Silent by default

The app does not speak model replies unless **Speak answers** is enabled. The prompt asks the model to work silently and answer briefly at the end.

## D11 — Mock route for tests

`provider: "mock"` is deterministic, local and needs no key. It exercises the whole session/tool loop in tests and lets the UI be tried without an account.

## D12 — HTTPS only for remote providers

`base_url` must be `https://` unless the host is loopback (`localhost`, `127.0.0.1`) where plain HTTP is allowed for local models.
