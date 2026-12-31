import Foundation

public struct CheckFailure: Error, CustomStringConvertible {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String { message }
}

@MainActor
public final class CheckRunner {
    public static let shared = CheckRunner()
    private var checks: [(name: String, body: () async throws -> Void)] = []
    private init() {}

    public func add(_ name: String, _ body: @escaping () async throws -> Void) {
        checks.append((name: name, body: body))
    }

    public func runAll() async -> Int32 {
        var failures = 0
        for item in checks {
            do {
                try await item.body()
                print("ok \(item.name)")
            } catch {
                failures += 1
                print("FAIL \(item.name): \(error)")
            }
        }
        if failures == 0 {
            print("mac-app-test: all checks passed (\(checks.count))")
            return 0
        }
        print("mac-app-test: \(failures) failed of \(checks.count)")
        return 1
    }
}

@MainActor
public func check(_ name: String, _ body: @escaping () async throws -> Void) {
    CheckRunner.shared.add(name, body)
}

public func expect(_ condition: Bool, _ message: String) throws {
    if !condition {
        throw CheckFailure(message)
    }
}

public func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) throws {
    if actual != expected {
        throw CheckFailure("\(message): expected \(expected), got \(actual)")
    }
}

public func require<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else {
        throw CheckFailure("missing \(message)")
    }
    return value
}
