import Foundation

public struct TimeoutError: Error, Sendable {}

/// Runs `operation`, throwing `TimeoutError` if it doesn't complete within `seconds`.
///
/// The caller gets its answer from whichever comes first: the operation, the
/// time limit, or its own cancellation. In the last two cases the operation is
/// told to stop but not waited for. A read from a disconnected disk can block
/// for minutes and can't be interrupted, and waiting for it would leave the
/// whole scan stuck.
public func withTimeout<T: Sendable>(
    _ seconds: TimeInterval,
    _ operation: @Sendable @escaping () async throws -> T
) async throws -> T {
    let race = TimeoutRace<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            race.start(continuation)
            race.track(Task {
                do {
                    race.finish(.success(try await operation()))
                } catch {
                    race.finish(.failure(error))
                }
            })
            // A dispatch timer rather than a sleeping task: it still fires when
            // blocked reads occupy the threads that tasks run on.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, seconds)) {
                race.finish(.failure(TimeoutError()))
            }
        }
    } onCancel: {
        race.finish(.failure(CancellationError()))
    }
}

/// Hands the first result to the waiting caller and ignores later ones.
/// Every stored property is guarded by `lock`.
private final class TimeoutRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var task: Task<Void, Never>?
    private var result: Result<T, any Error>?

    func start(_ continuation: CheckedContinuation<T, any Error>) {
        lock.lock()
        let early = result
        if early == nil { self.continuation = continuation }
        lock.unlock()
        // Cancelled before the race began.
        if let early { continuation.resume(with: early) }
    }

    func track(_ task: Task<Void, Never>) {
        lock.lock()
        let isOver = result != nil
        if !isOver { self.task = task }
        lock.unlock()
        if isOver { task.cancel() }
    }

    func finish(_ result: Result<T, any Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let continuation = self.continuation
        let task = self.task
        self.continuation = nil
        self.task = nil
        lock.unlock()
        task?.cancel()
        continuation?.resume(with: result)
    }
}
