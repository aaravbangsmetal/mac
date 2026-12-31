import Foundation

/// The stdio loop used when the app binary is launched with
/// `--native-messaging`.
///
/// stdin carries length-prefixed JSON command objects, stdout carries
/// length-prefixed JSON responses, and nothing else is ever written to stdout.
/// No page content, keys or message bodies are logged; the loop simply counts
/// what it handled.
public enum NativeMessagingHost {
    public static let flag = "--native-messaging"

    /// True when the process was launched for native messaging: either with
    /// the explicit `--native-messaging` flag or by a browser, which passes
    /// the caller origin (`chrome-extension://<id>/`) as the first argument.
    public static func isNativeMessagingInvocation(_ args: [String]) -> Bool {
        if args.contains(flag) {
            return true
        }
        return args.contains { $0.hasPrefix("chrome-extension://") }
    }

    /// Response fields for a successful handler result. The host adds `id`.
    public static func success(_ result: [String: Any] = [:]) -> [String: Any] {
        ["ok": true, "result": result]
    }

    /// Response fields for a failed handler result. The host adds `id`.
    public static func failure(code: String, message: String) -> [String: Any] {
        ["ok": false, "error": ["code": code, "message": message]]
    }

    /// Reads messages until clean EOF, dispatching each valid `DOMCommand` to
    /// `handler`. `handler` returns the response fields (`ok`, plus `result`
    /// or `error`); the host attaches `id`. Returns the number of commands
    /// handled. Malformed framing ends the loop; a malformed command gets a
    /// `bad_request` response and the loop continues.
    @discardableResult
    public static func run(
        read input: FileHandle = .standardInput,
        write output: FileHandle = .standardOutput,
        handler: @escaping @Sendable (DOMCommand) async -> [String: Any]
    ) async -> Int {
        var handled = 0
        while true {
            let body: Data
            do {
                guard let message = try NativeMessagingCodec.readMessage(from: input) else {
                    break
                }
                body = message
            } catch {
                // A framing error leaves the stream out of sync; stop cleanly.
                break
            }

            let reply: [String: Any]
            if let (id, command) = DOMCommand.parse(data: body) {
                var response = await handler(command)
                response["id"] = id
                if response["ok"] == nil {
                    response["ok"] = true
                }
                reply = response
                handled += 1
            } else {
                var response = failure(code: "bad_request", message: "Invalid command message.")
                response["id"] = requestID(in: body) ?? 0
                reply = response
            }

            do {
                let encoded = try NativeMessagingCodec.encode(reply)
                try NativeMessagingCodec.writeMessage(encoded, to: output)
            } catch {
                break
            }
        }
        return handled
    }

    /// Runs `run` only when `arguments` contain `--native-messaging`.
    /// Returns `true` when the process ran as the native host and should exit.
    public static func runIfRequested(
        arguments: [String],
        handler: @escaping @Sendable (DOMCommand) async -> [String: Any]
    ) async -> Bool {
        guard isNativeMessagingInvocation(arguments) else {
            return false
        }
        await run(handler: handler)
        return true
    }

    private static func requestID(in body: Data) -> Int? {
        guard let value = try? JSONDecoder().decode(DOMJSONValue.self, from: body),
              case .object(let fields) = value else {
            return nil
        }
        return fields["id"]?.intValue
    }
}
