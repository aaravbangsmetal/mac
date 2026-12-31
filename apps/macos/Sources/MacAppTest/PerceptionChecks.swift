import Foundation
import CoreGraphics
import MacKit

/// Deterministic checks for the perception layer. No Accessibility,
/// WindowServer or ScreenCaptureKit calls happen here. Register with
/// `PerceptionChecks.register()` from the test runner.
enum PerceptionChecks {
    @MainActor
    static func register() {
        check("perception.screen.signature") {
            guard let black = grayImage(width: 192, height: 108, gray: 0),
                  let white = grayImage(width: 192, height: 108, gray: 1),
                  let half = halfBlackHalfWhiteImage(width: 192, height: 108),
                  let blackSignature = ScreenSignature.from(cgImage: black),
                  let whiteSignature = ScreenSignature.from(cgImage: white),
                  let halfSignature = ScreenSignature.from(cgImage: half) else {
                throw CheckFailure("could not build synthetic images")
            }

            try expectEqual(blackSignature.cells.count, 48, "48 tiles")
            try expect(abs(blackSignature.meanLuminance) < 0.001, "black luminance near zero")
            try expect(abs(whiteSignature.meanLuminance - 1) < 0.001, "white luminance near one")

            let identical = ScreenSignature.delta(blackSignature, blackSignature)
            try expect(identical < 0.001, "identical signature delta ~0")

            let contrast = ScreenSignature.delta(blackSignature, whiteSignature)
            try expect(contrast > ScreenSignature.noiseThreshold, "black vs white delta above noise threshold")
            try expect(contrast <= 1.0, "delta normalized to 0...1")

            let edge = ScreenSignature.delta(blackSignature, halfSignature)
            try expect(edge > ScreenSignature.noiseThreshold, "black vs half-white delta above noise threshold")
            try expect(abs(halfSignature.meanLuminance - 0.5) < 0.02, "half-white luminance near 0.5")
        }

        check("perception.screen.motion") {
            var state = ScreenWatchState(moveThreshold: 0.05, settleFrames: 3, settleMs: 500)
            try expectEqual(state.motion, .unknown, "initial motion unknown")
            try expectEqual(state.feed(delta: 0.0, at: 0.0), .unknown, "quiet before any motion stays unknown")
            try expectEqual(state.feed(delta: 0.20, at: 0.10), .moving, "high delta moves")
            try expectEqual(state.feed(delta: 0.01, at: 0.20), .moving, "one quiet frame not settled")
            try expectEqual(state.feed(delta: 0.01, at: 0.30), .moving, "two quiet frames not settled")
            try expectEqual(state.feed(delta: 0.01, at: 0.40), .moving, "too early to settle")
            try expectEqual(state.feed(delta: 0.01, at: 0.75), .still, "settles after frames and time")

            try expectEqual(state.feed(delta: 0.30, at: 1.00), .moving, "new motion")
            try expectEqual(state.feed(delta: 0.01, at: 1.10), .moving, "quiet 1")
            try expectEqual(state.feed(delta: 0.01, at: 1.20), .moving, "quiet 2")
            try expectEqual(state.feed(delta: 0.30, at: 1.30), .moving, "single noisy frame resets quiet streak")
            try expectEqual(state.feed(delta: 0.01, at: 1.40), .moving, "quiet 1 after reset")
            try expectEqual(state.feed(delta: 0.01, at: 1.50), .moving, "quiet 2 after reset")
            try expectEqual(state.feed(delta: 0.01, at: 1.60), .moving, "quiet 3 after reset but no time yet")
            try expectEqual(state.feed(delta: 0.01, at: 2.00), .still, "settles after reset streak and time")

            var quietStart = ScreenWatchState(moveThreshold: 0.05, settleFrames: 2, settleMs: 200)
            try expectEqual(quietStart.feed(delta: 0, at: 0), .unknown, "quiet start unknown")
            try expectEqual(quietStart.feed(delta: 0, at: 0.25), .still, "quiet start settles")
        }

        check("perception.ocr.geometry") {
            let retina = OCRGeometry.globalRect(
                normalizedBox: CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.25),
                imageWidth: 2000,
                imageHeight: 1000,
                scale: 2,
                imageOrigin: CGPoint(x: 100, y: 50)
            )
            try expectRect(retina, CGRect(x: 200, y: 325, width: 500, height: 125), accuracy: 0.001, "retina scale and origin")

            let full = OCRGeometry.globalRect(
                normalizedBox: CGRect(x: 0, y: 0, width: 1, height: 1),
                imageWidth: 1000,
                imageHeight: 800,
                scale: 2
            )
            try expectRect(full, CGRect(x: 0, y: 0, width: 500, height: 400), accuracy: 0.001, "full frame with zero origin")

            let bottom = OCRGeometry.globalRect(
                normalizedBox: CGRect(x: 0.25, y: 0, width: 0.5, height: 0.25),
                imageWidth: 400,
                imageHeight: 200,
                scale: 1,
                imageOrigin: CGPoint(x: 10, y: 20)
            )
            try expectRect(bottom, CGRect(x: 110, y: 170, width: 200, height: 50), accuracy: 0.001, "bottom-left normalized box")

            let invalid = OCRGeometry.globalRect(
                normalizedBox: CGRect(x: 0, y: 0, width: 1, height: 1),
                imageWidth: 100,
                imageHeight: 100,
                scale: 0
            )
            try expectEqual(invalid, .zero, "invalid scale yields zero")
        }

        check("perception.ocr.windowGeometry") {
            let window = CGRect(x: -1200, y: -100, width: 600, height: 400)
            let converted = OCRGeometry.globalRect(
                normalizedBox: CGRect(x: 0.125, y: 0.25, width: 0.5, height: 0.125),
                imageFrame: window
            )
            try expectRect(converted, CGRect(x: -1125, y: 150, width: 300, height: 50),
                           accuracy: 0.001, "window-relative boxes become global points")

            let clipped = OCRGeometry.globalRect(
                normalizedBox: CGRect(x: -0.125, y: 0.75, width: 0.25, height: 0.5),
                imageFrame: window
            )
            try expectRect(clipped, CGRect(x: -1200, y: -100, width: 75, height: 100),
                           accuracy: 0.001, "boxes cannot extend beyond the captured frame")
        }

        check("perception.ocr.text") {
            let lines = [
                PerceptionOCRLine(text: "right", x: 50, y: 10, w: 40, h: 12, confidence: 0.9),
                PerceptionOCRLine(text: "below", x: 10, y: 60, w: 40, h: 12, confidence: 0.9),
                PerceptionOCRLine(text: "left", x: 10, y: 10, w: 30, h: 12, confidence: 0.9),
            ]
            try expectEqual(OCRBridge.sorted(lines).map(\.text), ["left", "right", "below"], "sorted order")
            try expectEqual(OCRBridge.text(from: lines), "left\nright\nbelow", "sorted and joined text")
            try expectEqual(OCRBridge.text(from: []), "", "empty text")
        }

        check("perception.zoom.geometry") {
            let clamped = PerceptionGeometry.pixelRect(
                for: CGRect(x: -10, y: -10, width: 100, height: 100),
                scale: 2,
                imageSize: CGSize(width: 200, height: 160)
            )
            try expectRect(clamped, CGRect(x: 0, y: 0, width: 180, height: 160), accuracy: 0.001, "clamp negative origin")

            let clipped = PerceptionGeometry.pixelRect(
                for: CGRect(x: 80, y: 60, width: 100, height: 100),
                scale: 2,
                imageSize: CGSize(width: 200, height: 160)
            )
            try expectRect(clipped, CGRect(x: 160, y: 120, width: 40, height: 40), accuracy: 0.001, "clamp far edge")

            let outside = PerceptionGeometry.pixelRect(
                for: CGRect(x: 500, y: 500, width: 20, height: 20),
                scale: 2,
                imageSize: CGSize(width: 200, height: 160)
            )
            try expectRect(outside, .zero, accuracy: 0.001, "outside yields zero")

            let invalid = PerceptionGeometry.pixelRect(
                for: CGRect(x: 0, y: 0, width: 10, height: 10),
                scale: 0,
                imageSize: CGSize(width: 200, height: 160)
            )
            try expectRect(invalid, .zero, accuracy: 0.001, "invalid scale yields zero")

            guard let image = rgbImage(width: 40, height: 20) else {
                throw CheckFailure("could not build synthetic RGB image")
            }

            guard let cropped = PerceptionGeometry.crop(
                image,
                regionInPoints: CGRect(x: 5, y: 2, width: 10, height: 6),
                scale: 2
            ) else {
                throw CheckFailure("crop returned nil")
            }
            try expectEqual(cropped.width, 20, "crop pixel width")
            try expectEqual(cropped.height, 12, "crop pixel height")
            try expect(
                PerceptionGeometry.crop(
                    image,
                    regionInPoints: CGRect(x: 100, y: 100, width: 5, height: 5),
                    scale: 2
                ) == nil,
                "outside crop returns nil"
            )

            guard let zoomed = PerceptionGeometry.zoom(image, factor: 2) else {
                throw CheckFailure("zoom returned nil")
            }
            try expectEqual(zoomed.width, 80, "zoom width")
            try expectEqual(zoomed.height, 40, "zoom height")

            guard let maxZoom = PerceptionGeometry.zoom(image, factor: 9) else {
                throw CheckFailure("max zoom returned nil")
            }
            try expectEqual(maxZoom.width, 160, "zoom clamps to factor 4")

            guard let minZoom = PerceptionGeometry.zoom(image, factor: 0) else {
                throw CheckFailure("min zoom returned nil")
            }
            try expectEqual(minZoom.width, 40, "zoom clamps to factor 1")

            guard let jpeg = PerceptionGeometry.jpegData(image, quality: 0.75) else {
                throw CheckFailure("jpeg encoding returned nil")
            }
            try expect(jpeg.count > 4, "jpeg has bytes")
            try expectEqual(Array(jpeg.prefix(2)), [0xFF, 0xD8], "jpeg magic bytes")

            guard let strip = Filmstrip.compose([image, image, image], maxWidth: 1600) else {
                throw CheckFailure("filmstrip returned nil")
            }
            try expectEqual(strip.height, 180, "filmstrip common height")
            try expectEqual(strip.width, 1096, "filmstrip width")

            guard let narrow = Filmstrip.compose([image, image, image], maxWidth: 200) else {
                throw CheckFailure("narrow filmstrip returned nil")
            }
            try expect(narrow.width <= 200, "filmstrip respects max width")
            try expect(Filmstrip.compose([], maxWidth: 200) == nil, "empty filmstrip returns nil")
        }

        check("perception.tabs.logic") {
            let cats = TabSummary(
                appName: "Browser",
                windowTitle: "Main",
                tabTitle: "Cats",
                isSelected: true,
                pid: 20,
                windowIndex: 0,
                tabIndex: 0
            )
            let api = TabSummary(
                appName: "Browser",
                windowTitle: "Docs",
                tabTitle: "API Reference",
                isSelected: false,
                pid: 20,
                windowIndex: 1,
                tabIndex: 0
            )
            let notes = TabSummary(
                appName: "SecondApp",
                windowTitle: "Home",
                tabTitle: "Todo",
                isSelected: true,
                pid: 10,
                windowIndex: 0,
                tabIndex: 0
            )
            let duplicate = TabSummary(
                appName: "browser",
                windowTitle: "Changed",
                tabTitle: "Duplicate",
                isSelected: false,
                pid: 20,
                windowIndex: 0,
                tabIndex: 0
            )
            let input = [notes, api, cats, duplicate]

            let deduped = TabLogic.deduped(input)
            try expectEqual(deduped.count, 3, "dedupe count")
            try expect(deduped.contains(cats), "dedupe keeps first occurrence")

            let ordered = TabLogic.ordered(deduped)
            try expectEqual(ordered, [cats, api, notes], "ordered by app, pid, window, tab")

            let browserTabs = TabLogic.filter(deduped, appName: " browser ")
            try expectEqual(browserTabs.count, 2, "case-insensitive app filter")

            let selected = TabLogic.filter(deduped, selectedOnly: true)
            try expectEqual(selected, [notes, cats], "selected filter preserves order")

            let byTitle = TabLogic.filter(deduped, tabTitleContains: "api")
            try expectEqual(byTitle.map(\.tabTitle), ["API Reference"], "title substring filter")

            let byWindow = TabLogic.filter(deduped, windowTitleContains: "main")
            try expectEqual(byWindow.map(\.tabTitle), ["Cats"], "window substring filter")

            try expectEqual(
                TabLogic.bestMatch(in: input, appName: "Browser", tabTitleContains: "cAtS")?.tabTitle,
                "Cats",
                "best match"
            )
            try expect(
                TabLogic.bestMatch(in: input, appName: "Browser", tabTitleContains: "missing") == nil,
                "no match returns nil"
            )

            let digest = TabLogic.digest(input, limit: 2)
            try expectEqual(
                digest,
                "Browser — Main: Cats (selected)\nBrowser — Docs: API Reference",
                "digest format and limit"
            )
            try expectEqual(TabLogic.digest([], limit: 5), "", "empty digest")
            try expectEqual(TabLogic.digest(input, limit: 0), "", "zero limit digest")
            try expectEqual(TabLogic.line(for: notes), "SecondApp — Home: Todo (selected)", "line format")
            try expectEqual(TabLogic.clean("  a\n b\tc  ", maxLength: 50), "a b c", "whitespace clean")
            try expectEqual(TabLogic.clean("abcdef", maxLength: 4), "abc…", "length cap")
        }

        check("perception.digest.compose") {
            let tabs = [
                TabSummary(
                    appName: "Browser",
                    windowTitle: "Main",
                    tabTitle: "Cats",
                    isSelected: true,
                    pid: 20,
                    windowIndex: 0,
                    tabIndex: 0
                ),
            ]
            let digest = PerceptionDigest.compose(
                appName: "Browser",
                windowTitle: "Main\nWindow",
                focusedRole: "AXTextField",
                focusedTitle: "Search",
                tabs: tabs
            )
            try expect(digest.contains("Front: Browser — Main Window"), "front line")
            try expect(digest.contains("Focus: AXTextField \"Search\""), "focus line")
            try expect(digest.contains("Browser — Main: Cats (selected)"), "tabs included")
            try expect(digest.count <= 600, "digest capped at 600")

            let long = String(repeating: "x", count: 1000)
            let capped = PerceptionDigest.compose(
                appName: long,
                windowTitle: long,
                focusedRole: "",
                focusedTitle: "",
                tabs: []
            )
            try expect(capped.count <= 600, "long digest capped at 600")
        }

        check("perception.ax.events") {
            try expectEqual(
                PerceptionEvent.from(notificationName: "AXFocusedUIElementChanged"),
                .focusedElementChanged,
                "focused element notification"
            )
            try expectEqual(
                PerceptionEvent.from(notificationName: "AXFocusedWindowChanged"),
                .focusedWindowChanged,
                "focused window notification"
            )
            try expectEqual(
                PerceptionEvent.from(notificationName: "AXWindowCreated"),
                .windowCreated,
                "window created notification"
            )
            try expectEqual(
                PerceptionEvent.from(notificationName: "AXTitleChanged"),
                .titleChanged,
                "title changed notification"
            )
            try expectEqual(
                PerceptionEvent.from(notificationName: "AXValueChanged"),
                .valueChanged,
                "value changed notification"
            )
            try expectEqual(
                PerceptionEvent.from(notificationName: "AXUIElementDestroyed"),
                .destroyed,
                "destroyed notification"
            )
            try expect(PerceptionEvent.from(notificationName: "Unknown") == nil, "unknown notification ignored")
            try expectEqual(
                PerceptionEvent.appActivated(appName: "ExampleApp", pid: 42).kind,
                "appActivated",
                "app event kind"
            )
            try expectEqual(PerceptionEvent.focusedElementChanged.kind, "focusedElementChanged", "element kind")
            try expectEqual(PerceptionEvent.destroyed.kind, "destroyed", "destroyed kind")
        }
    }

    // MARK: - Helpers

    private static func expectRect(
        _ actual: CGRect,
        _ expected: CGRect,
        accuracy: CGFloat,
        _ message: String
    ) throws {
        let matches = abs(actual.origin.x - expected.origin.x) <= accuracy
            && abs(actual.origin.y - expected.origin.y) <= accuracy
            && abs(actual.size.width - expected.size.width) <= accuracy
            && abs(actual.size.height - expected.size.height) <= accuracy
        try expect(matches, "\(message): expected \(expected), got \(actual)")
    }

    private static func grayImage(width: Int, height: Int, gray: CGFloat) -> CGImage? {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }
        context.setFillColor(CGColor(gray: gray, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static func halfBlackHalfWhiteImage(width: Int, height: Int) -> CGImage? {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }
        let half = width / 2
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: half, height: height))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: half, y: 0, width: width - half, height: height))
        return context.makeImage()
    }

    private static func rgbImage(width: Int, height: Int) -> CGImage? {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.9, green: 0.7, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: max(1, width / 2), height: max(1, height / 2)))
        return context.makeImage()
    }
}
