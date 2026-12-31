# Native macOS guide

Read this before writing any SwiftUI or AppKit surface. It is the checklist of patterns that make a Mac app feel native — and the mistakes that make it feel like a web page in a window.

## Windows and panels

- **Notch, cursor and overlays are `NSPanel`s, never SwiftUI `Window` scenes.** A panel uses `styleMask: [.borderless, .nonactivatingPanel]`, `isOpaque = false`, `backgroundColor = .clear`, `hasShadow = false`, `hidesOnDeactivate = false`, `isFloatingPanel = true`, and `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]`.
- **Click-through by default.** The cursor and drawing overlay sets `ignoresMouseEvents = true`. Only real controls (Allow/Deny, close) flip it for their own area.
- **Notch geometry:** position from `NSScreen.main.frame` (not `visibleFrame`) so the panel sits at the physical top edge; center horizontally. Detect a notch with `screen.safeAreaInsets.top > 0`; on external displays without a notch, draw a compact black pill at the top center.
- **Window level:** notch and cursor use `CGShieldingWindowLevel()` (`NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))`) or `.screenSaver` so they float above the menu bar and fullscreen apps. Settings is a normal window.
- **Screenshots must not include overlays:** set `sharingType = .none` on cursor, drawing and notch panels.
- **Never assume a single display.** Find the screen containing a window (`window.screen`) or the pointer (`NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }`).

## Coordinates

- AppKit is bottom-left origin; Core Graphics / Quartz, Accessibility and `CGWindowList` are top-left origin.
- Convert with the full desktop frame (union of `NSScreen.screens.map(\.frame)`), exactly once per boundary. All protocol coordinates are **global top-left screen points**.
- Retina: ScreenCaptureKit output dimensions are pixels. `pixels = points * scale`; convert back with `points = pixels / scale`.
- For `NSScreen.main.frame` y-flip: `appKitY = desktopMaxY - quartzY - height`.

## Menu bar app

- Start with `NSApp.setActivationPolicy(.accessory)` so the Dock icon is hidden until a regular window (Settings, Onboarding) opens.
- Use `NSStatusItem` + `NSMenu` for full control. Set `button.image?.isTemplate = true` so the icon adapts to light and dark menu bars.
- Use a reference-counted `AppActivationPolicy.enter()/leave()` to switch to `.regular` and call `NSApp.activate(ignoringOtherApps: true)` when Settings or Onboarding shows; return to `.accessory` when they close.
- Single instance: in `init`, find other `NSRunningApplication`s with the same bundle id, activate them and terminate.

## Global shortcuts

- In-app shortcuts: SwiftUI `.keyboardShortcut` or `NSEvent.addLocalMonitorForEvents` (return `nil` to consume).
- System-wide hotkey (for the push-to-talk **⌃⌥**): Carbon `RegisterEventHotKey` / `InstallEventHandler`. The callback runs on an arbitrary thread — dispatch to `@MainActor` before touching state.
- Always keep the `EventHotKeyRef` and unregister on termination.

## Notch motion (Dynamic Island feel)

- Use a custom `NotchShape` with animatable top (concave "ear") and bottom (convex) corner radii. Interpolate both in `animatableData`.
- Spring: `.spring(response: 0.35, dampingFraction: 0.75)` for expansion; a slightly tighter spring for collapse.
- Two-step show: order the window front immediately, then flip `isExpanded` on the next runloop tick so SwiftUI animates from the compact shape.
- Three-step hide: collapse content → after ~0.25 s shrink shape → after ~0.65 s `orderOut`.
- Respect `NSWorkspace.shared.accessibilityDisplayShouldReduceMotion`: replace springs with `withAnimation(.easeOut(duration: 0.15))` or no animation.
- Solid black fill inside the notch shape blends with the hardware cutout. Text and icons are white or system accent; keep content compact. Animate width/height, not opacity alone.
- Use `.contentTransition(.numericText())` or a subtle crossfade for changing status text; never replay the full expand animation on every state change.

## Settings window

- Create the window in an `NSWindowController` (not a SwiftUI `Window` scene) with `styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]`, `titlebarAppearsTransparent = true`, `titleVisibility = .hidden`? (Keep a normal title for clarity; `.fullSizeContentView` is what gives the macOS 26 chrome.) Set `frameAutosaveName`, `minSize` and `NSApp.activate(ignoringOtherApps: true)` on show.
- Use `NavigationSplitView(columnVisibility: .constant(.all))` with `.listStyle(.sidebar)` + `.navigationTitle("Settings")` + `.navigationSplitViewStyle(.balanced)`.
- Detail panes use `Form { Section(...) { ... } }.formStyle(.grouped).scrollContentBackground(.hidden).contentMargins(.top, 8, for: .scrollContent)`.
- Use native controls only: `Toggle` (`.switch`), `Picker` (`.menu` / `.segmented`), `LabeledContent`, `TextField`, `SecureField`, `Slider`, `Button` (`.controlSize(.small)` for inline actions).
- Sidebar rows: colored SF Symbol tile (a rounded rect with the symbol in white) + label. Keep icons consistent with the system look.
- Search/filter only if it adds value; keyboard navigation and VoiceOver labels come from native controls automatically.
- Permissions pages show state from the system (`AXIsProcessTrusted()`, `AVCaptureDevice.authorizationStatus`, etc.) and a button that deep-links to the exact System Settings pane via `x-apple.systempreferences:Privacy_*`.

## Materials, color, type

- Prefer system materials (`NSVisualEffectView` / `.background(.regularMaterial)`, `.thinMaterial`) and `NSColor.labelColor`, `secondaryLabelColor`, `separatorColor`, `controlBackgroundColor`. Never hardcode hex colors for surfaces or text.
- The notch is the one exception: solid black background with white text/icons, matching the hardware cutout.
- Use semantic text styles: `.headline`, `.body`, `.callout`, `.caption`, `.caption2`; `.monospacedDigit()` for changing numbers; avoid arbitrary font sizes.
- Check both light and dark appearance and Increase Contrast / Reduce Transparency.

## Accessibility

- Every interactive control gets an accessible label when it has only an icon.
- Respect Reduce Motion and Reduce Transparency.
- The app itself uses Accessibility APIs; its own windows must be excluded from its reads (check `pid != getpid()`).
- Keyboard: Esc cancels a turn, Return sends typed text, Focus traversal works in Settings.

## Permissions

- Accessibility: `AXIsProcessTrusted()`; prompt with `AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt: true] as CFDictionary)`.
- Screen Recording: use ScreenCaptureKit (`SCShareableContent.current` / a tiny capture) so macOS registers the app; check `CGPreflightScreenCaptureAccess()` and link to Privacy screen recording pane.
- Microphone: `AVCaptureDevice.requestAccess(for: .audio)`.
- Speech: `SFSpeechRecognizer.requestAuthorization`.
- Keys: store only in Keychain via `SecItemAdd`/`SecItemCopyMatching` with `kSecClassGenericPassword` and `kSecAttrAccessibleAfterFirstUnlock`; never in UserDefaults.
- Never click TCC prompts, login windows or Touch ID on the user's behalf.

## Concurrency

- UI code is `@MainActor`. `Task { @MainActor in ... }` for UI updates from background readers.
- Blocking engine reads (`mac_core_wait`) happen on a dedicated background thread; never on the main thread.
- `@Observable` model classes are `@MainActor`; use `.task` for async startup work.
- No force unwraps on external data; use `guard let ... else` with safe fallbacks.

## Quick checklist before committing UI

- [ ] Light and dark appearance both look right.
- [ ] Reduce Motion: no spring where motion is disabled.
- [ ] Multi-display: notch/cursor positioned on the right screen.
- [ ] Settings opens in front, stays usable, Esc/close returns activation policy.
- [ ] No hardcoded colors for surfaces/text.
- [ ] No blocking work on the main thread.
- [ ] Overlays excluded from captures (`sharingType = .none`).
- [ ] VoiceOver labels on icon-only buttons.
