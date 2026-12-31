import ApplicationServices
import CoreGraphics
import Foundation
import MacKit

/// Pure checks for general UI discovery: live state/choice evidence, targeted
/// scroll verification, user interruption during synthetic input and element
/// state carried by the store. No Accessibility or live desktop calls happen.
enum DiscoveryChecks {
    @MainActor
    static func register() {
        check("discovery.state.evidence") {
            try expectEqual(
                EffectEvidence.state(expected: true, before: false, after: true).status,
                .verified,
                "specific expected state transition verifies"
            )
            try expectEqual(
                EffectEvidence.state(expected: true, before: true, after: false).status,
                .contradicted,
                "a change away from the expected state is contradicted, never verified"
            )
            try expectEqual(
                EffectEvidence.state(expected: true, before: false, after: false).status,
                .contradicted,
                "unchanged state contradicts an expected-state action"
            )
            try expectEqual(
                EffectEvidence.state(expected: true, before: nil, after: true).status,
                .unknown,
                "unreadable before state stays unknown"
            )
            try expectEqual(
                EffectEvidence.selected(expected: true, before: false, after: true).status,
                .verified,
                "selected=true verified only when AXSelected becomes true"
            )
            try expectEqual(
                EffectEvidence.selected(expected: true, before: true, after: false).status,
                .contradicted,
                "selection flipping to false never verifies selected=true"
            )
            try expectEqual(
                EffectEvidence.expanded(expected: false, before: true, after: false).status,
                .verified,
                "expanded=false verified only on AXExpanded true to false"
            )
            try expectEqual(
                EffectEvidence.expanded(expected: false, before: true, after: true).status,
                .contradicted,
                "expanded=true contradicts expanded=false"
            )
            try expectEqual(
                EffectEvidence.choice(wanted: "Large", available: ["Small", "Large"], observed: "Large").status,
                .verified,
                "observed choice matches requested option from live labels"
            )
            try expectEqual(
                EffectEvidence.choice(wanted: "Large", available: ["Small", "Large"], observed: "Small").status,
                .contradicted,
                "observed different live option contradicts"
            )
            try expectEqual(
                EffectEvidence.choice(wanted: "Large", available: ["Small", "Large"], observed: "Other").status,
                .unknown,
                "unknown observed label is not forced into a contradiction"
            )
        }

        check("discovery.scroll.evidence") {
            try expectEqual(
                ScrollVerifier.evidence(before: 0.2, after: 0.5, direction: .down).status,
                .verified,
                "down increases vertical scroller"
            )
            try expectEqual(
                ScrollVerifier.evidence(before: 0.5, after: 0.2, direction: .up).status,
                .verified,
                "up decreases vertical scroller"
            )
            try expectEqual(
                ScrollVerifier.evidence(before: 0.2, after: 0.5, direction: .up).status,
                .contradicted,
                "wrong direction contradicts"
            )
            try expectEqual(
                ScrollVerifier.evidence(before: 0.4, after: 0.4, direction: .right).status,
                .contradicted,
                "unchanged scroller contradicts"
            )
            try expectEqual(
                ScrollVerifier.evidence(before: nil, after: 0.4, direction: .down).status,
                .unknown,
                "missing scroller stays unknown"
            )
            try expectEqual(
                ScrollVerifier.evidence(before: 0.1, after: 0.6, direction: .right).status,
                .verified,
                "right increases horizontal scroller"
            )
        }

        check("discovery.input.interruption") {
            try expect(
                !InputInterruptionPolicy.interrupted(
                    now: 10.05,
                    ownEventAt: 10.0,
                    newestForeignEventAge: 0.05,
                    pointerDistance: 0
                ),
                "own event echo is never treated as foreign"
            )
            try expect(
                InputInterruptionPolicy.interrupted(
                    now: 10.004,
                    ownEventAt: 10.0,
                    newestForeignEventAge: 0.001,
                    pointerDistance: 0
                ),
                "rapid typing loop detects a user key between chunks"
            )
            try expect(
                InputInterruptionPolicy.interrupted(
                    now: 10.5,
                    ownEventAt: 10.0,
                    newestForeignEventAge: 0.1,
                    pointerDistance: 0
                ),
                "fresh foreign key or click interrupts"
            )
            try expect(
                InputInterruptionPolicy.interrupted(
                    now: 10.5,
                    ownEventAt: 10.0,
                    newestForeignEventAge: 0.8,
                    pointerDistance: 40
                ),
                "pointer moved away from last programmatic point interrupts"
            )
            try expect(
                !InputInterruptionPolicy.interrupted(
                    now: 10.5,
                    ownEventAt: 0,
                    newestForeignEventAge: 0.01,
                    pointerDistance: 100
                ),
                "no synthetic input yet means no interruption"
            )
            try expect(
                !InputInterruptionPolicy.interrupted(
                    now: 10.5,
                    ownEventAt: 10.0,
                    newestForeignEventAge: 1.2,
                    pointerDistance: 0
                ),
                "older events before our input do not interrupt"
            )
        }

        check("discovery.element.state") {
            let store = ElementStore()
            let element = AXUIElementCreateSystemWide()
            store.replace(
                entries: [
                    ElementStore.Entry(
                        id: 1,
                        element: element,
                        role: "menu item",
                        axRole: "AXMenuItem",
                        title: "Any live label",
                        value: "",
                        frame: .zero,
                        isSecure: false,
                        window: nil,
                        pid: 42,
                        state: "checked",
                        actions: ["AXPress", "AXShowMenu"],
                        selected: true,
                        expanded: false
                    ),
                ],
                pid: 42,
                appName: "Example",
                windowTitle: "Example",
                window: nil,
                generation: 3
            )
            try expectEqual(store.resolve("#1")?.state, "checked", "entry keeps live menu state")
            try expectEqual(store.resolve("#1")?.actions, ["AXPress", "AXShowMenu"], "entry keeps AX actions")
            try expectEqual(store.resolve("#1")?.selected, true, "entry keeps AXSelected")
            try expectEqual(store.resolve("#1")?.expanded, false, "entry keeps AXExpanded")
            try expectEqual(store.resolve("#1")?.currentValue, "", "entry exposes current AX value")
            try expectEqual(store.generation, 3, "observation generation retained")
            store.invalidate()
            try expect(store.resolve("#1") == nil, "failed read invalidates state entries")
        }

        check("discovery.window.identity") {
            let a = WindowIdentity.make(pid: 42, windowHash: 0x1234)
            let b = WindowIdentity.make(pid: 42, windowHash: 0x1234)
            let otherPid = WindowIdentity.make(pid: 43, windowHash: 0x1234)
            let otherWindow = WindowIdentity.make(pid: 42, windowHash: 0x1235)
            try expectEqual(a, b, "window identity stable for same pid and CFHash")
            try expect(a != otherPid, "window identity differs across processes")
            try expect(a != otherWindow, "window identity differs across windows")
            try expect(a.hasPrefix("win_"), "window identity is opaque and prefixed")
            let digest = a.dropFirst(4)
            try expectEqual(digest.count, 16, "opaque window identity is a 64-bit digest")
            try expect(digest.allSatisfy { $0.isHexDigit }, "opaque window identity is hex, not raw pid")
        }

        check("discovery.target.token") {
            let issued = TargetTokenPolicy.issue(
                nonce: 7,
                readSerial: 1,
                processID: 42,
                windowIdentity: "win_abc",
                observationGeneration: 9
            )
            try expect(issued.token.hasPrefix("tt_"), "target token opaque prefix")
            try expect(
                TargetTokenPolicy.matches(
                    issued,
                    token: issued.token,
                    processID: 42,
                    windowIdentity: "win_abc",
                    observationGeneration: 9
                ),
                "issued token matches its read binding"
            )
            try expect(
                !TargetTokenPolicy.matches(issued, token: issued.token, processID: 43),
                "token rejects another process"
            )
            try expect(
                !TargetTokenPolicy.matches(issued, token: issued.token, observationGeneration: 10),
                "token rejects another observation generation"
            )
            let nextRead = TargetTokenPolicy.issue(
                nonce: 7,
                readSerial: 2,
                processID: 42,
                windowIdentity: "win_abc",
                observationGeneration: 9
            )
            try expect(
                !TargetTokenPolicy.matches(nextRead, token: issued.token),
                "older read token is rejected after a new read"
            )

            let store = ElementStore()
            let element = AXUIElementCreateSystemWide()
            store.replace(
                entries: [
                    ElementStore.Entry(
                        id: 1,
                        element: element,
                        role: "checkbox",
                        axRole: "AXCheckBox",
                        title: "Example",
                        value: "1",
                        frame: .zero,
                        isSecure: false,
                        window: nil,
                        pid: 42,
                        checked: true
                    ),
                ],
                pid: 42,
                appName: "Example",
                windowTitle: "Example",
                window: nil,
                generation: 9,
                issuedTargetToken: issued
            )
            try expect(store.validateTargetToken(issued.token, pid: 42, generation: 9), "store validates current token")
            try expect(!store.validateTargetToken(issued.token, pid: 43), "store rejects token for another pid")
            try expectEqual(store.resolve("#1")?.checked, true, "entry keeps checked boolean")
            try expectEqual(store.windowIdentity, "win_abc", "store exposes window identity")
            store.invalidate()
            try expect(!store.validateTargetToken(issued.token), "failed read or invalidation expires token")
            try expect(store.windowIdentity == nil, "invalidated store has no window identity")
        }

        check("discovery.roles") {
            try expect(AX.isTransientContainerRole("AXMenu"), "menu is transient container")
            try expect(AX.isTransientContainerRole("AXPopover"), "popover is transient container")
            try expect(!AX.isTransientContainerRole("AXButton"), "button is not container")
            try expectEqual(AX.shortRole(role: "AXMenu", subrole: nil), "menu", "menu role name derived")
        }
    }
}
