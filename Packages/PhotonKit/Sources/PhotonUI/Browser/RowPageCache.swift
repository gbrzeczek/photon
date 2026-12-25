import Foundation
import PhotonCore

/// Full rows, loaded in pages as they're needed, so that the list never asks for more than it shows.
@MainActor
final class RowPageCache {
    static let pageSize = 128
    private static let pageLimit = 48

    private let store: LibraryStore
    private var result = BrowseResult.empty
    private var pages: [Int: [BrowseRow]] = [:]
    private var order: [Int] = []
    private var loading = Set<Int>()
    private var generation = 0
    /// Rows from before the last reset, by instance. They show until their page is read again, so a
    /// reload while indexing doesn't blank the list. Bounded by `pageLimit`.
    private var previous: [Int64: BrowseRow] = [:]

    /// Called when a page arrives, with the rows it covers.
    var onLoaded: ((Range<Int>) -> Void)?

    init(store: LibraryStore) { self.store = store }

    func reset(_ result: BrowseResult) {
        // A reset can come before every page of the last one has, and then older rows are still showing.
        if loading.isEmpty || previous.count >= Self.pageLimit * Self.pageSize {
            previous.removeAll(keepingCapacity: true)
        }
        for row in pages.values.joined() { previous[row.instanceID.rawValue] = row }
        self.result = result
        pages.removeAll(keepingCapacity: true)
        order.removeAll(keepingCapacity: true)
        loading.removeAll(keepingCapacity: true)
        generation += 1
    }

    /// The row, or nil while its page is on its way. After a reset, a row read before it stands in.
    func row(_ index: Int) -> BrowseRow? {
        guard index >= 0, index < result.count else { return nil }
        let page = index / Self.pageSize
        guard let rows = pages[page] else {
            load(page)
            return previous[result.instanceIDs[index]]
        }
        let offset = index % Self.pageSize
        return offset < rows.count ? rows[offset] : nil
    }

    private func load(_ page: Int) {
        guard loading.insert(page).inserted else { return }
        let range = (page * Self.pageSize)..<min((page + 1) * Self.pageSize, result.count)
        let instances = Array(result.instanceIDs[range])
        let generation = generation
        let store = store
        Task {
            let rows = (try? await store.browseRows(instances: instances)) ?? []
            guard generation == self.generation else { return }
            self.loading.remove(page)
            self.pages[page] = rows
            self.order.append(page)
            if self.order.count > Self.pageLimit { self.pages[self.order.removeFirst()] = nil }
            self.onLoaded?(range)
        }
    }
}
