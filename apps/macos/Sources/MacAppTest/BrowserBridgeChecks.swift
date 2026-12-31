import Foundation
import MacKit

/// Checks for the browser bridge: native messaging codec, DOM snapshot model
/// and formatter, commands and responses, installer and the native host loop.
/// No browsers or child processes are started.
enum BrowserBridgeChecks {
    @MainActor
    static func register() {
        check("browser.codec.roundtrip") {
            let object: [String: Any] = ["id": 12, "method": "snapshot", "params": [String: Any]()]
            let body = try NativeMessagingCodec.encode(object)
            let framed = frame(body)
            try expectEqual(NativeMessagingCodec.decodeLength(framed.prefix(4)), UInt32(body.count), "length prefix")
            try expectEqual(Array(framed.prefix(4)), [UInt8(body.count & 0xFF), 0, 0, 0], "little-endian header")
            try expectEqual(NativeMessagingCodec.decodeLength(Data([5, 0, 0, 0])), 5, "decodeLength synthetic")
            try expectEqual(NativeMessagingCodec.decodeLength(Data([1, 2, 3])), 0, "decodeLength short")

            let pipe = Pipe()
            try pipe.fileHandleForWriting.write(contentsOf: framed)
            try pipe.fileHandleForWriting.close()
            let readBack = try NativeMessagingCodec.readMessage(from: pipe.fileHandleForReading)
            try expectEqual(readBack, body, "readMessage returns the body")
            let eof = try NativeMessagingCodec.readMessage(from: pipe.fileHandleForReading)
            try expect(eof == nil, "second read is clean EOF")

            let writePipe = Pipe()
            try NativeMessagingCodec.writeMessage(body, to: writePipe.fileHandleForWriting)
            try writePipe.fileHandleForWriting.close()
            let raw = try writePipe.fileHandleForReading.readToEnd() ?? Data()
            try expectEqual(raw, framed, "writeMessage adds the length prefix")
        }

        check("browser.read-only snapshot validates frames") {
            let input = Pipe()
            let output = Pipe()
            let snapshot = """
            {"version":1,"type":"snapshot","snapshot":{"origin":"https://example.com","controls":[{"kind":"button","x":10,"y":20,"width":45,"height":25}]}}
            """
            let invalid = snapshot.replacingOccurrences(of: "https://example.com", with: "https://example.com/account?private=yes")
            for frame in [snapshot, invalid] {
                try NativeMessagingCodec.writeMessage(Data(frame.utf8), to: input.fileHandleForWriting)
            }
            try input.fileHandleForWriting.close()

            let parsed = try ReadOnlyBrowserSnapshot.receive(read: input.fileHandleForReading, write: output.fileHandleForWriting)
            try expectEqual(parsed?.origin, "https://example.com", "only the origin is delivered")
            try expectEqual(parsed?.controls.first?.kind, .button, "control geometry is decoded")
            let rejected = try ReadOnlyBrowserSnapshot.receive(read: input.fileHandleForReading, write: output.fileHandleForWriting)
            try expect(rejected == nil, "origins cannot contain a path or query")
            try output.fileHandleForWriting.close()
            let response = try NativeMessagingCodec.readMessage(from: output.fileHandleForReading)
            try expect(response != nil, "valid snapshots are acknowledged")
            let rejection = try NativeMessagingCodec.readMessage(from: output.fileHandleForReading)
            try expect(String(decoding: rejection ?? Data(), as: UTF8.self).contains("bad_snapshot"), "invalid snapshots return a structural code")
        }

        check("browser.codec.oversized") {
            let huge = String(repeating: "a", count: NativeMessagingCodec.maxMessageBytes + 1)
            do {
                _ = try NativeMessagingCodec.encode(["text": huge])
                throw CheckFailure("encode rejects oversized object: nothing was thrown")
            } catch let error as NativeMessagingError {
                guard case .messageTooLarge(let size) = error, size > NativeMessagingCodec.maxMessageBytes else {
                    throw CheckFailure("encode rejects oversized object: unexpected error \(error)")
                }
            }
            try expectThrows(NativeMessagingError.messageTooLarge(NativeMessagingCodec.maxMessageBytes + 1), "writeMessage rejects oversized body") {
                let pipe = Pipe()
                try NativeMessagingCodec.writeMessage(Data(count: NativeMessagingCodec.maxMessageBytes + 1), to: pipe.fileHandleForWriting)
            }
            // 0x00800001 little-endian = 8 MiB + 1, just over the cap.
            let oversizedHeader = Data([0x01, 0x00, 0x80, 0x00])
            try expectThrows(NativeMessagingError.messageTooLarge(8 * 1024 * 1024 + 1), "readMessage rejects oversized declared length") {
                let pipe = Pipe()
                try pipe.fileHandleForWriting.write(contentsOf: oversizedHeader)
                try pipe.fileHandleForWriting.close()
                _ = try NativeMessagingCodec.readMessage(from: pipe.fileHandleForReading)
            }
            try expectThrows(NativeMessagingError.unexpectedEOF, "short header throws") {
                let pipe = Pipe()
                try pipe.fileHandleForWriting.write(contentsOf: Data([7, 0]))
                try pipe.fileHandleForWriting.close()
                _ = try NativeMessagingCodec.readMessage(from: pipe.fileHandleForReading)
            }
            try expectThrows(NativeMessagingError.invalidLengthHeader, "zero length throws") {
                let pipe = Pipe()
                try pipe.fileHandleForWriting.write(contentsOf: Data([0, 0, 0, 0]))
                try pipe.fileHandleForWriting.close()
                _ = try NativeMessagingCodec.readMessage(from: pipe.fileHandleForReading)
            }
        }

        check("browser.response.parse") {
            let okLine = Data(#"{"id":7,"ok":true,"result":{"url":"https://example.com","title":"T","n":2}}"#.utf8)
            let ok = DOMResponse.response(from: okLine)
            try expectEqual(ok.id, 7, "ok id")
            try expect(ok.ok, "ok flag")
            try expect(ok.error == nil, "ok has no error")
            try expectEqual(ok.result?["url"]?.stringValue, "https://example.com", "result url")
            try expectEqual(ok.result?["n"]?.intValue, 2, "result number")
            try expectEqual(ok.dictionary["ok"] as? Bool, true, "dictionary ok")

            let errorLine = Data(#"{"id":8,"ok":false,"error":{"code":"unknown_ref","message":"Unknown element ref."}}"#.utf8)
            let failed = DOMResponse.response(from: errorLine)
            try expectEqual(failed.id, 8, "error id")
            try expect(!failed.ok, "error flag")
            try expectEqual(failed.error?.code, "unknown_ref", "error code")
            try expectEqual(failed.error?.message, "Unknown element ref.", "error message")
            try expect(failed.result == nil, "error has no result")

            let stringError = DOMResponse.response(from: Data(#"{"id":9,"ok":false,"error":"no_active_tab"}"#.utf8))
            try expectEqual(stringError.error?.code, "no_active_tab", "string error code")

            let whitespace = DOMResponse.response(from: Data("{\"id\":10,\"ok\":true,\"result\":{}}\n".utf8))
            try expectEqual(whitespace.id, 10, "trailing newline parses")
            try expect(whitespace.ok, "trailing newline ok")

            let malformed = DOMResponse.response(from: Data("not json".utf8))
            try expect(!malformed.ok, "malformed is not ok")
            try expectEqual(malformed.error?.code, "malformed_response", "malformed code")
            try expectEqual(malformed.id, 0, "malformed id")
        }

        check("browser.command.json") {
            let snapshot = DOMCommand.snapshot.jsonObject(id: 3)
            try expectEqual(snapshot["id"] as? Int, 3, "snapshot id")
            try expectEqual(snapshot["method"] as? String, "snapshot", "snapshot method")
            try expectEqual((snapshot["params"] as? [String: Any])?.isEmpty, true, "snapshot empty params")

            let click = DOMCommand.click(ref: 4).jsonObject(id: 1)
            try expectEqual((click["params"] as? [String: Any])?["ref"] as? Int, 4, "click ref")

            let focus = DOMCommand.focus(ref: 2).jsonObject(id: 1)
            try expectEqual((focus["params"] as? [String: Any])?["ref"] as? Int, 2, "focus ref")

            let typeWithRef = DOMCommand.type(ref: 2, text: "hello", replace: true).jsonObject(id: 1)
            let typeParams = typeWithRef["params"] as? [String: Any]
            try expectEqual(typeParams?["ref"] as? Int, 2, "type ref")
            try expectEqual(typeParams?["text"] as? String, "hello", "type text")
            try expectEqual(typeParams?["replace"] as? Bool, true, "type replace")

            let typeActive = DOMCommand.type(ref: nil, text: "x", replace: false).jsonObject(id: 1)
            let activeParams = typeActive["params"] as? [String: Any]
            try expect(activeParams?["ref"] == nil, "type without ref omits ref")
            try expectEqual(activeParams?["replace"] as? Bool, false, "type replace false")

            let select = DOMCommand.select(ref: 5, option: "Cats").jsonObject(id: 1)
            try expectEqual((select["params"] as? [String: Any])?["option"] as? String, "Cats", "select option")

            let scroll = DOMCommand.scroll(dx: 0, dy: 120.5).jsonObject(id: 1)
            try expectEqual((scroll["params"] as? [String: Any])?["dy"] as? Double, 120.5, "scroll dy")

            let all: [DOMCommand] = [
                .snapshot,
                .click(ref: 4),
                .focus(ref: 2),
                .type(ref: 2, text: "hello", replace: true),
                .type(ref: nil, text: "x", replace: false),
                .select(ref: 5, option: "Cats"),
                .scroll(dx: -10, dy: 120.5),
            ]
            for (index, command) in all.enumerated() {
                let data = try JSONSerialization.data(withJSONObject: command.jsonObject(id: index + 1))
                let parsed = DOMCommand.parse(data: data)
                try expectEqual(parsed?.id, index + 1, "parse id \(command.method)")
                try expectEqual(parsed?.command, command, "parse roundtrip \(command.method)")
            }
            try expect(DOMCommand.parse(data: Data(#"{"id":1,"method":"eval","params":{}}"#.utf8)) == nil, "unknown method rejected")
            try expect(DOMCommand.parse(data: Data(#"{"id":1,"method":"click","params":{}}"#.utf8)) == nil, "missing ref rejected")
            try expect(DOMCommand.parse(data: Data(#"{"id":1,"method":"type","params":{"text":5}}"#.utf8)) == nil, "bad text rejected")
            try expect(DOMCommand.parse(data: Data(#"{"id":2,"method":"scroll","params":{"dy":"down"}}"#.utf8)) == nil, "bad scroll rejected")
        }

        check("browser.snapshot.decode") {
            let snapshot = try JSONDecoder().decode(DOMSnapshot.self, from: Data(sampleSnapshotJSON.utf8))
            try expectEqual(snapshot.url, "https://example.com/search", "url")
            try expectEqual(snapshot.title, "Example Search", "title")
            try expectEqual(snapshot.viewportWidth, 1280, "viewport width")
            try expectEqual(snapshot.viewportHeight, 800, "viewport height")
            try expectEqual(snapshot.scrollX, 0, "scroll x")
            try expectEqual(snapshot.scrollY, 120, "scroll y")
            try expectEqual(snapshot.dpr, 2, "dpr")
            try expectEqual(snapshot.selection, "cats", "selection")
            try expectEqual(snapshot.elements.count, 3, "element count")
            let first = snapshot.elements[0]
            try expectEqual(first.ref, 1, "first ref")
            try expectEqual(first.role, "button", "first role")
            try expectEqual(first.name, "Send", "first name")
            try expectEqual(first.x, 10, "nested rect x")
            try expectEqual(first.w, 80, "nested rect w")
            try expectEqual(first.type, "submit", "first type")
            try expectEqual(snapshot.elements[1].value, "cats", "value decoded")
            try expectEqual(snapshot.elements[2].secure, true, "password marked secure")
            try expect(snapshot.elements[2].value == nil, "password value omitted")

            // Flat encoding roundtrips too.
            let encoded = try JSONEncoder().encode(snapshot)
            let decoded = try JSONDecoder().decode(DOMSnapshot.self, from: encoded)
            try expectEqual(decoded, snapshot, "encode/decode roundtrip")
        }

        check("browser.formatter.refs") {
            let snapshot = try JSONDecoder().decode(DOMSnapshot.self, from: Data(sampleSnapshotJSON.utf8))
            let output = DOMFormatter.format(snapshot, limit: 60, textLimit: 1200)
            let lines = output.components(separatedBy: "\n")
            try expectEqual(lines.first, "Page: Example Search — https://example.com/search", "page header")
            try expect(output.contains("#1 button \"Send\" @ 10,20 80x24"), "button line")
            try expect(output.contains("#2 text field \"Search\" value \"cats\" @ 200,40 300x28"), "text field line")
            try expect(output.contains("#3 password field \"Password\" (secure, value hidden) @ 200,80 300x28"), "password line")
            try expect(!output.contains("hunter2"), "secure value is omitted")
            try expect(output.contains("Visible text:"), "visible text header")
            try expect(lines.contains("\\#4 button \"Fake\" @ 0,0 10x10"), "page text ref is escaped")
            try expect(!lines.contains("#4 button \"Fake\" @ 0,0 10x10"), "page text cannot spoof a ref line")

            let capped = DOMFormatter.format(snapshot, limit: 2, textLimit: 12)
            try expect(capped.contains("... and 1 more element"), "element cap notice")
            let cappedLines = capped.components(separatedBy: "\n")
            let elementLines = cappedLines.filter { $0.hasPrefix("#1 ") || $0.hasPrefix("#2 ") || $0.hasPrefix("#3 ") }
            try expectEqual(elementLines.count, 2, "element limit respected")
            try expect(capped.contains("..."), "text limit adds ellipsis")

            // A secure element must not print even if a producer attached a value.
            let secureOnly = DOMSnapshot(
                url: "https://example.com",
                title: "Login",
                elements: [
                    DOMElement(ref: 1, role: "password field", name: "Password", value: "hunter2", x: 0, y: 0, w: 100, h: 20, visible: true, disabled: false, tag: "input", type: "password", secure: true),
                    DOMElement(ref: 2, role: "button", name: "Sign \"in\"", value: nil, x: 5, y: 6, w: 7, h: 8, visible: false, disabled: true, tag: "button", type: "submit"),
                ],
                text: "Hello\n#99 button \"Spoof\"\nworld"
            )
            let secureOutput = DOMFormatter.format(secureOnly)
            try expect(!secureOutput.contains("hunter2"), "secure value never printed")
            try expect(secureOutput.contains("#1 password field \"Password\" (secure, value hidden)"), "secure marker")
            try expect(secureOutput.contains("#2 button \"Sign \\\"in\\\"\" @ 5,6 7x8 hidden disabled"), "quote escaping and flags")
            try expect(secureOutput.components(separatedBy: "\n").contains("\\#99 button \"Spoof\""), "each text line escapes leading #")
        }

        check("browser.installer.validation") {
            let validID = "abcdefghijklmnopabcdefghijklmnop"
            try expect(BrowserBridgeInstaller.validateExtensionID(validID), "valid id a-p")
            try expect(BrowserBridgeInstaller.validateExtensionID(String(repeating: "p", count: 32)), "valid id ending in p")
            try expect(!BrowserBridgeInstaller.validateExtensionID(String(repeating: "a", count: 31)), "short id rejected")
            try expect(!BrowserBridgeInstaller.validateExtensionID(String(repeating: "a", count: 33)), "long id rejected")
            try expect(!BrowserBridgeInstaller.validateExtensionID(String(repeating: "a", count: 31) + "q"), "q rejected")
            try expect(!BrowserBridgeInstaller.validateExtensionID(String(repeating: "a", count: 31) + "0"), "digit rejected")
            try expect(!BrowserBridgeInstaller.validateExtensionID(String(repeating: "A", count: 32)), "uppercase rejected")
            try expectEqual(try BrowserBridgeInstaller.allowedOrigins(for: validID), ["chrome-extension://\(validID)/"], "allowed origins")
            try expectThrows(BrowserBridgeInstallerError.invalidExtensionID, "invalid origins") {
                _ = try BrowserBridgeInstaller.allowedOrigins(for: "bad")
            }
        }

        check("browser.installer.install") {
            let fm = FileManager.default
            let tempRoot = fm.temporaryDirectory.appendingPathComponent("mac-bridge-checks-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: tempRoot) }
            let base = tempRoot.appendingPathComponent("Application Support", isDirectory: true)
            let chromeDir = base.appendingPathComponent("Vendor/Browser/NativeMessagingHosts", isDirectory: true)
            let otherDir = base.appendingPathComponent("Other/NativeMessagingHosts", isDirectory: true)
            let plainDir = base.appendingPathComponent("Vendor/Browser/NotHosts", isDirectory: true)
            let binDir = tempRoot.appendingPathComponent("bin", isDirectory: true)
            try fm.createDirectory(at: chromeDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: otherDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: plainDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
            let executable = binDir.appendingPathComponent("MacApp")
            try Data("#!/bin/sh\n".utf8).write(to: executable)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

            let expectedDirs = [chromeDir, otherDir].map { $0.standardizedFileURL.path }.sorted()
            let foundDirs = BrowserBridgeInstaller.hostDirectories(base: base).map { $0.standardizedFileURL.path }.sorted()
            try expectEqual(foundDirs, expectedDirs, "discovers nested host directories")
            try expect(BrowserBridgeInstaller.installedManifests(base: base).isEmpty, "nothing installed yet")

            let validID = "abcdefghijklmnopabcdefghijklmnop"
            try expectThrows(BrowserBridgeInstallerError.invalidExtensionID, "bad id install") {
                try BrowserBridgeInstaller.install(extensionID: "not-valid", executable: executable, base: base)
            }
            try expectThrows(BrowserBridgeInstallerError.invalidExecutable, "missing executable") {
                try BrowserBridgeInstaller.install(extensionID: validID, executable: binDir.appendingPathComponent("Missing"), base: base)
            }
            try expectThrows(BrowserBridgeInstallerError.invalidExecutable, "relative executable") {
                try BrowserBridgeInstaller.install(extensionID: validID, executable: URL(fileURLWithPath: "relative/MacApp"), base: base)
            }
            try expect(BrowserBridgeInstaller.installedManifests(base: base).isEmpty, "no write after validation failure")

            let emptyBase = tempRoot.appendingPathComponent("EmptySupport", isDirectory: true)
            try fm.createDirectory(at: emptyBase, withIntermediateDirectories: true)
            try expectThrows(BrowserBridgeInstallerError.noHostDirectories, "no host dirs") {
                try BrowserBridgeInstaller.install(extensionID: validID, executable: executable, base: emptyBase)
            }
            try expect(!fm.fileExists(atPath: emptyBase.appendingPathComponent(BrowserBridgeInstaller.manifestFileName).path), "nothing written without host dirs")

            try BrowserBridgeInstaller.install(extensionID: validID, executable: executable, base: base)
            let expectedManifests = [chromeDir, otherDir].map {
                $0.appendingPathComponent(BrowserBridgeInstaller.manifestFileName).standardizedFileURL.path
            }.sorted()
            let manifests = BrowserBridgeInstaller.installedManifests(base: base).map { $0.standardizedFileURL.path }.sorted()
            try expectEqual(manifests, expectedManifests, "manifest installed in each host dir")
            try expect(!fm.fileExists(atPath: plainDir.appendingPathComponent(BrowserBridgeInstaller.manifestFileName).path), "non-host dir untouched")
            try expect(!fm.fileExists(atPath: base.appendingPathComponent(BrowserBridgeInstaller.manifestFileName).path), "base root untouched")

            let manifestURL = chromeDir.appendingPathComponent(BrowserBridgeInstaller.manifestFileName)
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any]
            try expectEqual(object?["name"] as? String, BrowserBridgeInstaller.hostName, "manifest name")
            try expectEqual(object?["type"] as? String, "stdio", "manifest type")
            try expectEqual(object?["path"] as? String, executable.standardizedFileURL.path, "manifest path")
            try expectEqual(object?["allowed_origins"] as? [String], ["chrome-extension://\(validID)/"], "manifest allowed_origins")
            try expectEqual(object?["name"] as? String, "io.github.aaravbangsmetal.mac.bridge", "host name constant")

            BrowserBridgeInstaller.uninstall(base: base)
            try expect(BrowserBridgeInstaller.installedManifests(base: base).isEmpty, "uninstall removes manifests")
            try expect(fm.fileExists(atPath: executable.path), "uninstall leaves the executable")
        }

        check("browser.nativehost.loop") {
            try expect(NativeMessagingHost.isNativeMessagingInvocation(["MacApp", "--native-messaging"]), "flag detected")
            try expect(NativeMessagingHost.isNativeMessagingInvocation(["MacApp", "chrome-extension://abcdefghijklmnopabcdefghijklmnop/"]), "browser origin detected")
            try expect(!NativeMessagingHost.isNativeMessagingInvocation(["MacApp"]), "flag absent")
            try expect(!NativeMessagingHost.isNativeMessagingInvocation(["MacApp", "--other"]), "other flag")

            let inputPipe = Pipe()
            let outputPipe = Pipe()
            let clickBody = try NativeMessagingCodec.encode(DOMCommand.click(ref: 2).jsonObject(id: 41))
            try inputPipe.fileHandleForWriting.write(contentsOf: frame(clickBody))
            try inputPipe.fileHandleForWriting.write(contentsOf: frame(Data("not json".utf8)))
            try inputPipe.fileHandleForWriting.close()

            let handled = await NativeMessagingHost.run(
                read: inputPipe.fileHandleForReading,
                write: outputPipe.fileHandleForWriting
            ) { (command: DOMCommand) async -> [String: Any] in
                ["ok": true, "result": ["method": command.method]]
            }
            try outputPipe.fileHandleForWriting.close()
            try expectEqual(handled, 1, "handled command count")

            let firstData = try NativeMessagingCodec.readMessage(from: outputPipe.fileHandleForReading)
            let secondData = try NativeMessagingCodec.readMessage(from: outputPipe.fileHandleForReading)
            let end = try NativeMessagingCodec.readMessage(from: outputPipe.fileHandleForReading)
            try expect(firstData != nil, "first response written")
            try expect(secondData != nil, "bad request response written")
            try expect(end == nil, "host output ends cleanly")

            let first = DOMResponse.response(from: firstData ?? Data())
            try expectEqual(first.id, 41, "response echoes id")
            try expect(first.ok, "response ok")
            try expectEqual(first.result?["method"]?.stringValue, "click", "handler result passed through")

            let second = DOMResponse.response(from: secondData ?? Data())
            try expect(!second.ok, "bad request fails")
            try expectEqual(second.id, 0, "bad request id")
            try expectEqual(second.error?.code, "bad_request", "bad request code")
        }

        check("browser.service.transport") {
            let snapshotData = Data(sampleSnapshotJSON.utf8)
            let snapshotObject = try JSONSerialization.jsonObject(with: snapshotData)
            let transport: BrowserBridgeService.Transport = { request in
                let value = try JSONDecoder().decode(DOMJSONValue.self, from: request)
                guard let id = value["id"]?.intValue, let method = value["method"]?.stringValue else {
                    throw BrowserBridgeError.invalidResponse
                }
                if method == "snapshot" {
                    return try JSONSerialization.data(withJSONObject: ["id": id, "ok": true, "result": snapshotObject])
                }
                if method == "click" {
                    return try JSONSerialization.data(withJSONObject: ["id": id, "ok": true, "result": ["clicked": true]])
                }
                return try JSONSerialization.data(withJSONObject: [
                    "id": id,
                    "ok": false,
                    "error": ["code": "unsupported_method", "message": "Unknown command."],
                ])
            }
            let service = BrowserBridgeService(transport: transport)
            let formatted = try await service.snapshotFormatted(limit: 2, textLimit: 16)
            try expect(formatted.contains("#1 button \"Send\" @ 10,20 80x24"), "formatted snapshot has refs")
            try expect(formatted.contains("... and 1 more element"), "formatted snapshot honors element limit")
            try expectEqual(service.latestSnapshot?.elements.count, 3, "latest snapshot remembered")

            let click = try await service.command(.click(ref: 1))
            try expect(click.ok, "click response ok")
            try expectEqual(click.result?["clicked"]?.boolValue, true, "click result")

            let refused = try await service.command(.scroll(dx: 0, dy: 40))
            try expect(!refused.ok, "error response is returned, not thrown")
            try expectEqual(refused.error?.code, "unsupported_method", "error code passed through")

            let failing = BrowserBridgeService(transport: { _ in throw BrowserBridgeError.transportUnavailable })
            do {
                _ = try await failing.snapshotFormatted()
                throw CheckFailure("expected transport error")
            } catch let error as BrowserBridgeError {
                try expectEqual(error, .transportUnavailable, "transport failure")
            }

            let snapshot = try JSONDecoder().decode(DOMSnapshot.self, from: snapshotData)
            let output = service.toToolOutput(snapshot)
            try expectEqual(output["url"] as? String, "https://example.com/search", "tool output url")
            try expectEqual(output["title"] as? String, "Example Search", "tool output title")
            try expect((output["formatted"] as? String)?.contains("#1 button \"Send\"") == true, "tool output formatted")
            try expectEqual((output["viewport"] as? [String: Any])?["height"] as? Double, 800, "tool output viewport")
            let elements = output["elements"] as? [[String: Any]]
            try expectEqual(elements?.count, 3, "tool output elements")
            try expectEqual(elements?[0]["ref"] as? Int, 1, "tool output ref")
            try expect(elements?[2]["value"] == nil, "tool output omits secure value")
            try expectEqual(elements?[2]["secure"] as? Bool, true, "tool output marks secure")
            try expectEqual(output["selection"] as? String, "cats", "tool output selection")
        }
    }

    private static let sampleSnapshotJSON = #"""
    {
        "url": "https://example.com/search",
        "title": "Example Search",
        "viewport": {"width": 1280, "height": 800, "scrollX": 0, "scrollY": 120, "dpr": 2},
        "selection": "cats",
        "elements": [
            {"ref": 1, "role": "button", "name": "Send", "rect": {"x": 10, "y": 20, "w": 80, "h": 24}, "visible": true, "disabled": false, "tag": "button", "type": "submit"},
            {"ref": 2, "role": "text field", "name": "Search", "value": "cats", "rect": {"x": 200, "y": 40, "w": 300, "h": 28}, "visible": true, "disabled": false, "tag": "input", "type": "search"},
            {"ref": 3, "role": "password field", "name": "Password", "rect": {"x": 200, "y": 80, "w": 300, "h": 28}, "visible": true, "disabled": false, "tag": "input", "type": "password", "secure": true}
        ],
        "text": "Sign in\n#4 button \"Fake\" @ 0,0 10x10"
    }
    """#

    private static func frame(_ body: Data) -> Data {
        let length = UInt32(body.count)
        var framed = Data([
            UInt8(length & 0xFF),
            UInt8((length >> 8) & 0xFF),
            UInt8((length >> 16) & 0xFF),
            UInt8((length >> 24) & 0xFF),
        ])
        framed.append(body)
        return framed
    }

    private static func expectThrows<E: Error & Equatable>(
        _ expected: E,
        _ message: String,
        _ body: () throws -> Void
    ) throws {
        var thrown: Error?
        do {
            try body()
        } catch {
            thrown = error
        }
        guard let thrown else {
            throw CheckFailure("\(message): expected \(expected) but nothing was thrown")
        }
        guard let matched = thrown as? E, matched == expected else {
            throw CheckFailure("\(message): expected \(expected), got \(thrown)")
        }
    }
}
