import Foundation

/// Runs blocking work on a thread of its own and suspends until it finishes, so the caller holds no thread
/// of Swift's cooperative pool meanwhile.
///
/// `hdiutil`, waits for the clock and file copies take seconds. Run from an async test directly, each held
/// one of the pool's few threads, about three on a hosted runner, and image tests running side by side
/// starved every other test, as `DiskImageGate` describes. A thread of its own costs nothing that matters here.
public func offThePool<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        let thread = Thread { continuation.resume(with: Result { try body() }) }
        thread.name = "PhotonTestSupport.offThePool"
        thread.start()
    }
}

extension SyntheticLibrary {
    /// `generate(at:)`, on a thread of its own. Writing hundreds of files takes a while.
    public func generateOffThePool(at root: URL) async throws -> Manifest {
        let library = self
        return try await offThePool { try library.generate(at: root) }
    }
}
