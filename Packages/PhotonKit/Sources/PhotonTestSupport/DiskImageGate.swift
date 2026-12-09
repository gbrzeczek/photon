import Foundation

/// Lets a few tests that use disk images run at once, across every suite in the process, two by default.
///
/// It began as one at a time, when `hdiutil` ran on the cooperative pool and held one of its threads for
/// seconds: a hosted runner has about three, and image suites running side by side held them all, starving
/// unrelated tests until the run hung. `DiskImage` now runs `hdiutil` off the pool, so the limit is only
/// about load. Each image test still keeps a runner's three cores and its disk busy, and several tests act
/// in the middle of an indexing run, so too many at once would make them flaky.
///
/// `PHOTON_DISK_IMAGE_TESTS=<n>` sets the limit, for measuring. Tests waiting here are suspended, not blocked.
///
/// Each test target wraps this in a `usesDiskImages` trait, because this target also builds into
/// `photon-index` and must not import Testing.
public actor DiskImageGate {
    public static let shared = DiskImageGate(
        limit: ProcessInfo.processInfo.environment["PHOTON_DISK_IMAGE_TESTS"].flatMap(Int.init) ?? 2)

    private let limit: Int
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init(limit: Int) { self.limit = max(1, limit) }

    public func run<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await body()
    }

    private func acquire() async {
        if running < limit {
            running += 1
            return
        }
        // The slot passes straight to the waiter, so running stays the same.
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty {
            running -= 1
        } else {
            waiting.removeFirst().resume()
        }
    }
}
