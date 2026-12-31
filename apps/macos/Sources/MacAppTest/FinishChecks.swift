import Foundation
import MacKit

/// Pure checks for the voice routing rules and updater presentation used by
/// the coordinator and Settings › About. No engine, windows, audio or Sparkle.
enum FinishChecks {
    @MainActor
    static func register() {
        check("finish.voice-routing.commands") {
            try expectEqual(
                VoiceRouting.action(for: .openApp("Calculator")),
                .openApp("Calculator"),
                "open app keeps the name"
            )
            try expectEqual(VoiceRouting.action(for: .stopListening), .endSession, "stop listening ends the session")
            try expectEqual(VoiceRouting.action(for: .cancel), .interrupt, "cancel interrupts")
            try expectEqual(VoiceRouting.action(for: .hideNotch), .hideNotch, "hide notch")
            try expectEqual(VoiceRouting.action(for: .showNotch), .showNotch, "show notch")
            try expectEqual(
                VoiceRouting.action(for: .scroll(direction: .down)),
                .scroll(.down),
                "scroll keeps direction"
            )
            try expectEqual(VoiceRouting.action(for: .none), .ignore, "none is ignored")
        }

        check("finish.voice-routing.turn-state") {
            for phase in [NotchPhase.thinking, .acting, .speaking] {
                try expect(VoiceRouting.isTurnActive(phase), "\(phase.rawValue) is an active turn")
                try expect(
                    VoiceRouting.shouldSteer(phase: phase, sessionOpen: true),
                    "steering is sent during \(phase.rawValue)"
                )
                try expect(
                    VoiceRouting.shouldInterrupt(phase: phase, sessionOpen: true),
                    "barge-in interrupts \(phase.rawValue)"
                )
                try expect(
                    !VoiceRouting.shouldSteer(phase: phase, sessionOpen: false),
                    "no steering with a closed session"
                )
                try expect(
                    !VoiceRouting.shouldInterrupt(phase: phase, sessionOpen: false),
                    "no interrupt with a closed session"
                )
            }
            for phase in [NotchPhase.idle, .listening, .failed] {
                try expect(!VoiceRouting.isTurnActive(phase), "\(phase.rawValue) is not an active turn")
                try expect(
                    !VoiceRouting.shouldSteer(phase: phase, sessionOpen: true),
                    "no steering during \(phase.rawValue)"
                )
                try expect(
                    !VoiceRouting.shouldInterrupt(phase: phase, sessionOpen: true),
                    "no interrupt during \(phase.rawValue)"
                )
            }
        }

        check("finish.updates.presentation") {
            guard let feed = URL(string: "https://example.com/appcast.xml") else {
                throw CheckFailure("invalid test feed URL")
            }
            let checkedAt = Date(timeIntervalSince1970: 1_800_000_000)

            try expect(!UpdatePresentation.canCheck(feedURL: nil), "no feed disables the check button")
            try expect(UpdatePresentation.canCheck(feedURL: feed), "a validated feed enables the check button")
            try expectEqual(
                UpdatePresentation.status(
                    feedURL: nil,
                    lastCheckedAt: nil,
                    lastError: nil,
                    availableUpdateVersion: nil,
                    lastCheckBlocked: false
                ),
                UpdatePresentation.Status(key: .aboutUpdatesUnavailable),
                "no feed explains that release builds configure updates"
            )
            try expect(
                UpdatePresentation.status(
                    feedURL: feed,
                    lastCheckedAt: nil,
                    lastError: nil,
                    availableUpdateVersion: nil,
                    lastCheckBlocked: false
                ) == nil,
                "no status before the first check"
            )
            try expectEqual(
                UpdatePresentation.status(
                    feedURL: feed,
                    lastCheckedAt: checkedAt,
                    lastError: nil,
                    availableUpdateVersion: nil,
                    lastCheckBlocked: false
                ),
                UpdatePresentation.Status(key: .aboutUpdatesUpToDate),
                "finished cycle without an update is up to date"
            )
            try expectEqual(
                UpdatePresentation.status(
                    feedURL: feed,
                    lastCheckedAt: checkedAt,
                    lastError: nil,
                    availableUpdateVersion: "1.2.0",
                    lastCheckBlocked: false
                ),
                UpdatePresentation.Status(key: .aboutUpdatesAvailable, argument: "1.2.0"),
                "found update shows its version"
            )
            try expectEqual(
                UpdatePresentation.status(
                    feedURL: feed,
                    lastCheckedAt: checkedAt,
                    lastError: "NSURLErrorDomain(-1009)",
                    availableUpdateVersion: nil,
                    lastCheckBlocked: false
                ),
                UpdatePresentation.Status(key: .aboutUpdatesError, argument: "NSURLErrorDomain(-1009)"),
                "error code is shown"
            )
            try expectEqual(
                UpdatePresentation.status(
                    feedURL: feed,
                    lastCheckedAt: checkedAt,
                    lastError: "NSURLErrorDomain(-1009)",
                    availableUpdateVersion: "1.2.0",
                    lastCheckBlocked: false
                ),
                UpdatePresentation.Status(key: .aboutUpdatesError, argument: "NSURLErrorDomain(-1009)"),
                "error wins over a previously found update"
            )
            try expectEqual(
                UpdatePresentation.status(
                    feedURL: feed,
                    lastCheckedAt: checkedAt,
                    lastError: nil,
                    availableUpdateVersion: nil,
                    lastCheckBlocked: true
                ),
                UpdatePresentation.Status(key: .aboutUpdatesBlocked),
                "blocked check is shown"
            )
            try expectEqual(
                UpdatePresentation.status(
                    feedURL: feed,
                    lastCheckedAt: checkedAt,
                    lastError: "",
                    availableUpdateVersion: "1.2.0",
                    lastCheckBlocked: false
                ),
                UpdatePresentation.Status(key: .aboutUpdatesAvailable, argument: "1.2.0"),
                "empty error code is ignored"
            )
        }
    }
}
