import Foundation

/// Why running tool work was cancelled. Kept structural so it can be logged
/// as an ID/code without any content.
public enum CancellationTrigger: String, Sendable, Equatable {
    case interrupt
    case newRequest
    case sessionStop
    case turnDone
    case shutdown
}

/// Lifecycle state of one dispatched tool call. A call cancelled while it was
/// still queued never ran; one cancelled while running may already have had an
/// effect, so it becomes `uncertain`.
public enum ToolExecutionState: String, Sendable, Equatable {
    case queued
    case running
    case cancelled
    case uncertain
}

/// What the coordinator should do with a task that just returned.
public enum ToolFinishOutcome: Equatable, Sendable {
    /// Still the current execution: deliver the result.
    case deliver
    /// Cancelled before it ran; drop the result.
    case cancelled
    /// Cancelled or interrupted after it started: drop the result and treat
    /// the effect as uncertain.
    case uncertain
    /// The id was replaced or already finished; reject the late result.
    case stale
}

/// One owner for executing tool tasks. Tracks tasks by action id, cancels
/// them on interrupt/replacement/session stop and rejects late results, so a
/// cancelled turn can never deliver a result or let a stale task finish into
/// a newer turn.
@MainActor
public final class ToolExecutionRegistry {
    private struct Slot {
        let token: UInt64
        let name: String
        var state: ToolExecutionState
        var task: Task<Void, Never>?
    }

    private var slots: [String: Slot] = [:]
    private var nextToken: UInt64 = 1
    private var nextGeneration: UInt64 = 1

    public init() {}

    /// Monotonic id for the whole registry. Incremented on every cancellation
    /// sweep; callers can compare it around asynchronous work.
    public private(set) var generation: UInt64 = 0

    public var activeIDs: [String] {
        slots.keys.sorted()
    }

    public var uncertainIDs: [String] {
        slots.filter { $0.value.state == .uncertain }.map(\.key).sorted()
    }

    public var queuedIDs: [String] {
        slots.filter { $0.value.state == .queued }.map(\.key).sorted()
    }

    public func state(for id: String) -> ToolExecutionState? {
        slots[id]?.state
    }

    public func name(for id: String) -> String? {
        slots[id]?.name
    }

    /// Registers a new execution for `id`. Registering an id that is already
    /// active cancels the older task and makes its token stale.
    @discardableResult
    public func register(id: String, name: String) -> UInt64 {
        if let existing = slots[id] {
            existing.task?.cancel()
            if let slot = slots[id] {
                slots[id]?.state = slot.state == .running ? .uncertain : .cancelled
            }
        }
        let token = nextToken
        nextToken &+= 1
        slots[id] = Slot(token: token, name: name, state: .queued, task: nil)
        return token
    }

    /// Attaches the task that performs the call. If the slot is already gone
    /// or cancelled, the task is cancelled immediately.
    public func attachTask(id: String, token: UInt64, task: Task<Void, Never>) {
        guard var slot = slots[id], slot.token == token else {
            task.cancel()
            return
        }
        slot.task = task
        slots[id] = slot
    }

    /// Marks the call as started. Returns false when it was cancelled before
    /// it began; the caller must then exit without touching anything.
    @discardableResult
    public func markRunning(id: String, token: UInt64) -> Bool {
        guard var slot = slots[id], slot.token == token, slot.state == .queued else {
            return false
        }
        slot.state = .running
        slots[id] = slot
        return true
    }

    /// Finishes an execution. Only an active, matching token can deliver;
    /// cancelled/uncertain runs and stale tokens are rejected.
    @discardableResult
    public func finish(id: String, token: UInt64) -> ToolFinishOutcome {
        guard let slot = slots[id], slot.token == token else { return .stale }
        slots.removeValue(forKey: id)
        switch slot.state {
        case .queued, .running:
            return .deliver
        case .cancelled:
            return .cancelled
        case .uncertain:
            return .uncertain
        }
    }

    /// Cancels one execution. Returns true when something was active.
    @discardableResult
    public func cancel(id: String) -> Bool {
        guard var slot = slots[id] else { return false }
        slot.task?.cancel()
        slot.task = nil
        if slot.state == .running {
            slot.state = .uncertain
        } else if slot.state == .queued {
            slot.state = .cancelled
        }
        slots[id] = slot
        generation &+= 1
        return true
    }

    /// Cancels every active tool task (interrupt, replacement, stop, close),
    /// returns their ids and marks the running ones uncertain. Records remain
    /// until their tasks return so late results can be rejected.
    @discardableResult
    public func cancelAll(trigger: CancellationTrigger = .interrupt) -> [String] {
        _ = trigger
        var cancelled: [String] = []
        for (id, var slot) in slots {
            if slot.state == .queued || slot.state == .running {
                slot.task?.cancel()
                slot.task = nil
                slot.state = slot.state == .running ? .uncertain : .cancelled
                slots[id] = slot
                cancelled.append(id)
            }
        }
        generation &+= 1
        return cancelled.sorted()
    }

    /// Drops finished/cancelled bookkeeping. Called when a new turn starts so
    /// stale ids from earlier turns cannot deliver.
    public func clearFinished() {
        slots = slots.filter { $0.value.state == .queued || $0.value.state == .running }
    }
}
