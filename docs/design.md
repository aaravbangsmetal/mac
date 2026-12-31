# Design

Mac is quiet, native and fast. It looks like part of macOS, not like a web app in a window.

## The notch

The notch is the single status surface. It lives in a borderless non-activating `NSPanel` at the top center of the active display's full frame, at shielding level, with `sharingType = .none`. On Macs without a hardware notch it renders as a compact black pill at top center; on external displays it sits below the menu bar.

It uses a `NotchShape` with concave top "ears" and convex bottom corners, both animatable, filled with solid black. Motion is a gentle spring (see [native-macos](native-macos.md#notch-motion-dynamic-island-feel)) and respects Reduce Motion.

**States and what the notch shows:**

| Phase | What it shows |
|---|---|
| idle | compact pill with a small spark/⌘-style glyph (or hidden while collapsed) |
| listening | live level bars + phase dot; short transcript partial if available |
| thinking | subtle pulse/dots; current step label |
| acting | active step label + progress dot; stop button on hover |
| speaking | only when **Speak answers** is on: small speaking bars |
| failed / notice | short message (`Add an API key…`) + **Open Settings** button |
| confirm | question line (for example `Press “Send”?`) with native-style **Deny** and **Allow** buttons in the notch |

The notch never shows long answers. The final answer appears on a floating answer card (see below) or, for short results, as one line of text that auto-dismisses; the notch returns to listening/idle.

The notch is click-through except over its buttons. Clicking the notch toggles listening; right-click (or the menu bar item) offers the localized status menu described below.

## Menu bar and typed input

The status item menu is localized through the same catalog as every other surface. Its items are **Start Session** / **Stop Session**, **Type to Mac…**, **Settings…**, **Welcome…**, **Check for Updates…** (only when an update feed is configured) and **Quit Mac**. Left-clicking the status item toggles the session; right-clicking opens the menu. Titles refresh from the active interface language when the menu opens.

**Type to Mac…** opens a small floating panel, 460 pt wide, that brings the app forward only while it is on screen and returns activation to the previous app when it closes. It has one focused request field with a placeholder, a caption that reads `Return to send · Esc to close`, plain **Cancel** and prominent **Send** buttons. Return submits the trimmed request; Esc, Cancel or closing the panel hides it. All of its text, including the accessibility label for the field and the window title, comes from the localization catalog. The application main menu carries localized **Edit** commands (Undo, Redo, Cut, Copy, Paste, Select All) so keyboard editing works in the typed input panel and Settings fields.

## Cursor

Mac's cursor is a visible promise that it is acting on your Mac, not just answering.

- A small, crisp macOS-style pointer rendered in a separate click-through `NSPanel` across all spaces, excluded from captures.
- Default size about 11–13 pt, no text label beside it. It moves to the target before an action with a short, smooth eased glide (about 80–160 ms) — never instant teleport, never sluggish.
- On click: a soft white halo/ripple expands and fades; the pointer scales up ~10% briefly.
- It appears only while a turn is acting (not at rest) and hides after the turn ends.
- `cursor_point` and `draw_mark` reuse the same overlay.

## Drawing and cards

- `draw_mark` draws adaptive ink: circle, box, arrow, underline, highlight wash. Ink color flips light/dark from the luminance behind the mark; strokes are soft, slightly hand-drawn and drawn progressively. Marks fade after a few seconds unless pinned.
- `draw_text` shows a compact answer card — a native floating panel near the pointer or top-right, with regular material, hairline border, system type, markdown-lite, a Copy button and a Close (×) button. It ignores clicks outside its controls and never contains live links.
- Cards are content-sized, animate in with a small scale/opacity spring, and auto-dismiss after enough reading time (paused on hover).
- The engine tells the model what is drawn; screenshots exclude the overlay.

## Notch confirmation (Allow/Deny)

Confirmations are native macOS buttons inside the expanded notch, not a separate modal. The question is one line of text (for example `Send "hello" in Messages?`); below it, **Deny** (plain) and **Allow** (accent/bordered) side by side, with keyboard focus on Deny. `Esc` denies. The notch grows with the same spring.

## Settings

Settings is a real window: `NSWindowController` with `.fullSizeContentView`, `NavigationSplitView` sidebar (`General`, `Brains`, `Voice`, `Memory`, `Skills`, `Connections`, `Permissions`, `About`), grouped `Form` panes with native controls, system materials and sidebar SF Symbol tiles. No custom chrome, no web styling. See [native-macos](native-macos.md#settings-window).

- **General**: interface language (changes the catalog live), reply language, notch visibility and opt-in tool activity.
- **Brains**: provider, endpoint, model and Keychain-backed key.
- **Voice**: spoken replies, voice input, speech language and speech model packs.
- **Memory**: opt-in screen memory retention, status and forget action.
- **Skills**: record a routine, list saved routines, delete one.
- **Connections**: browser bridge extension ID validation, native host install/remove and unpacked-extension steps.
- **Permissions**: live state for Accessibility, Screen Recording, Microphone and Speech Recognition with exact System Settings links.
- **About**: version, update check when a feed is configured, privacy summary and links.

## Onboarding

A single welcoming window, four steps, all native: welcome, permissions (Microphone, Speech Recognition, Accessibility, Screen Recording with live status and buttons), provider setup (pick provider, paste key, pick model, test), done. It opens automatically on first launch and from the menu bar later.

## Tokens and palette

- Surfaces: system materials and window backgrounds; hairline overlay borders from `separatorColor`.
- Text: `labelColor`, `secondaryLabelColor`; never raw hex except notch black/white.
- Accent: system accent color for primary buttons, progress and the listening dot; red only for recording/stop and destructive actions.
- Type: semantic styles (`.headline`, `.callout`, `.body`, `.caption`); monospaced digits for timers.
- Spacing: 4-pt grid; 8–12 pt inner padding; 16–24 pt section spacing; corner radii follow system controls (capsule for pills, `continuous` 12–16 pt for cards).

## Localization

The interface ships in eight languages (English, Hindi, Spanish, French, German, Japanese, Simplified Chinese and Portuguese — Brazil) from one Swift catalog. Every menu title, typed input label, button, notice and accessibility label uses `L10n` keys; speech language is stored separately from the interface language. `scripts/check-strings` reports any hardcoded literal in SwiftUI or AppKit text positions; see [localization](localization.md) for the catalog rules and checks.

## Accessibility

- VoiceOver labels on all icon-only controls and the notch state changes (announce phase and answer once per turn). Labels are localized.
- Full keyboard access: ⌃⌥ toggles listening, Esc cancels, Return sends typed input, Tab reaches every control. The typed input field takes focus when the panel opens, and the main menu supplies standard Edit shortcuts.
- Reduce Motion removes springs; Reduce Transparency replaces materials with solid system backgrounds; Increase Contrast strengthens borders.
- Motion/animation must never gate an action.
- A manual VoiceOver, keyboard-only, Reduce Motion, multi-display and Spaces pass is separate from automatic checks; record real results in [evidence](evidence.md).
