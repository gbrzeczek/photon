import Foundation
import GRDB
import Testing

@testable import PhotonCore

/// Unit vectors at chosen distances from each other, standing in for Vision's feature prints.
private struct Prints {
    var generator: Generator
    let dimension = 768

    init(seed: UInt64 = 1) { generator = Generator(state: seed) }

    struct Generator {
        var state: UInt64
        mutating func next() -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            value ^= value >> 31
            return (Double(value >> 11) + 0.5) / Double(1 << 53)
        }
        mutating func gaussian() -> Float {
            Float((-2 * log(next())).squareRoot() * cos(2 * .pi * next()))
        }
    }

    /// An unrelated photo. Random directions in 768 dimensions are about 1.41 apart.
    mutating func random() -> [Float] {
        ScenePrints.normalized((0..<dimension).map { _ in generator.gaussian() })!
    }

    /// A photo exactly `distance` from `print`.
    mutating func near(_ print: [Float], distance: Float) -> [Float] {
        var other = random()
        let dot = zip(print, other).reduce(0) { $0 + $1.0 * $1.1 }
        other = ScenePrints.normalized(zip(other, print).map { $0 - dot * $1 })!
        let angle = 2 * asin(distance / 2)
        return zip(print, other).map { cos(angle) * $0 + sin(angle) * $1 }
    }
}

private func distance(_ a: [Float], _ b: [Float]) -> Float {
    zip(a, b).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }.squareRoot()
}

/// Runs the rules on prints held in memory.
private func stacks(_ items: [SceneGrouping.Item], _ prints: [[Float]]) -> [StackPairing.Stack] {
    let sketches = prints.flatMap { ScenePrints.sketch(of: $0) }
    let pairs = SceneGrouping.candidates(items, sketches: sketches)
    return SceneGrouping.stacks(items, pairs: pairs) { distance(prints[$0], prints[$1]) }
}

private func item(
    _ asset: Int64, at seconds: Double? = nil, shape: Float = 1.5, pixels: Int = 12_000_000, favorite: Bool = false,
    aesthetics: Float = 0, utility: Bool = false
) -> SceneGrouping.Item {
    SceneGrouping.Item(
        asset: asset, capture: seconds.map { Int64($0 * 1000) + 1_700_000_000_000 }, shape: shape, pixels: pixels,
        isFavorite: favorite, aesthetics: aesthetics, isUtility: utility)
}

@Suite("Similar scenes and near-duplicates")
struct SceneGroupingTests {
    @Test("A copy anywhere in the library is a near-duplicate, and the largest copy is the cover")
    func nearDuplicateAnywhere() {
        var prints = Prints()
        let original = prints.random()
        let copy = prints.near(original, distance: 0.35)
        let result = stacks(
            [item(1, at: nil, pixels: 3_000_000), item(2, at: 0, pixels: 12_000_000), item(3, at: 0)],
            [copy, original, prints.random()])
        #expect(result == [StackPairing.Stack(kind: .nearDuplicate, members: [2, 1])])
    }

    @Test("A near-duplicate needs the same shape, and the same moment when both say when")
    func nearDuplicateLimits() {
        var prints = Prints()
        let original = prints.random()
        let wide = prints.near(original, distance: 0.3)
        let later = prints.near(original, distance: 0.3)
        let turned = prints.near(original, distance: 0.3)
        let result = stacks(
            [item(1, at: 0), item(2, at: nil, shape: 1.78), item(3, at: 86_400), item(4, at: 1.5, shape: 1.5)],
            [original, wide, later, turned])
        // Another shape with no date, and the next day, match nothing.
        #expect(result == [StackPairing.Stack(kind: .nearDuplicate, members: [1, 4])])
    }

    @Test("Retakes within a minute make one scene, and the best rated is the cover")
    func similarScene() {
        var prints = Prints()
        let first = prints.random()
        let second = prints.near(first, distance: 0.3)
        let third = prints.near(second, distance: 0.3)
        let result = stacks(
            [
                item(1, at: 0, aesthetics: 0.1), item(2, at: 20, aesthetics: 0.6), item(3, at: 40, aesthetics: 0.2),
                // Alike, but too long after the third.
                item(4, at: 120, aesthetics: 0.9),
            ],
            [first, second, third, prints.near(third, distance: 0.2)])
        #expect(result == [StackPairing.Stack(kind: .similarScene, members: [2, 1, 3])])
    }

    @Test("A slow drift doesn't chain into one scene")
    func drift() {
        var prints = Prints()
        var chain = [prints.random()]
        for _ in 1..<4 { chain.append(prints.near(chain.last!, distance: 0.3)) }
        // Each is close to the next, but the first and last are about 0.52 apart.
        #expect(distance(chain[0], chain[3]) > 0.45)
        let result = stacks((0..<4).map { item(Int64($0 + 1), at: Double($0) * 10) }, chain)
        #expect(result.count == 1)
        #expect(result.first.map { $0.members.count < 4 } == true)
    }

    @Test("A scene spans two minutes at most")
    func span() {
        var prints = Prints()
        let first = prints.random()
        let result = stacks(
            (0..<4).map { item(Int64($0 + 1), at: Double($0) * 50) },
            [first] + (1..<4).map { _ in prints.near(first, distance: 0.1) })
        #expect(result.count == 1)
        #expect(result.first?.members.count == 3)
    }

    @Test("Different photos, undated photos and documents don't make scenes")
    func notScenes() {
        var prints = Prints()
        let photo = prints.random()
        let result = stacks(
            [
                item(1, at: 0), item(2, at: 10), item(3, at: nil), item(4, at: 20, utility: true),
                item(5, at: 25, utility: true),
            ],
            [
                photo, prints.near(photo, distance: 0.7), prints.near(photo, distance: 0.5),
                prints.near(photo, distance: 0.5),
                prints.random(),
            ])
        #expect(result.isEmpty)
    }

    @Test("A documents' copies are still near-duplicates")
    func utilityCopies() {
        var prints = Prints()
        let page = prints.random()
        let result = stacks([item(1, at: 0, utility: true), item(2, at: 0, utility: true)], [page, prints.near(page, distance: 0.2)])
        #expect(result.map(\.kind) == [.nearDuplicate])
    }

    @Test("A favorite is the cover, whatever Vision thinks of it")
    func favoriteCover() {
        var prints = Prints()
        let first = prints.random()
        let result = stacks(
            [item(1, at: 0, aesthetics: 0.9), item(2, at: 5, favorite: true, aesthetics: -0.5)],
            [first, prints.near(first, distance: 0.35)])
        #expect(result.first?.members == [2, 1])
    }

    @Test("A near-duplicate in a scene makes the whole stack a scene")
    func mixed() {
        var prints = Prints()
        let first = prints.random()
        let result = stacks(
            [item(1, at: 0), item(2, at: 0), item(3, at: 30)],
            [first, prints.near(first, distance: 0.2), prints.near(first, distance: 0.35)])
        #expect(result.map(\.kind) == [.similarScene])
        #expect(result.first?.members.count == 3)
    }

    @Test("Sketches find every planted pair among thousands of photos")
    func candidateRecall() {
        var prints = Prints(seed: 9)
        var items: [SceneGrouping.Item] = []
        var vectors: [[Float]] = []
        var planted = Set<SceneGrouping.Pair>()
        for index in 0..<3000 {
            let shape: Float = [1.333, 1.5, 1.778][index % 3]
            if index % 10 == 1 {
                // A near-duplicate of the previous photo, undated, just inside the limit.
                vectors.append(prints.near(vectors[index - 1], distance: 0.4))
                items.append(item(Int64(index), at: nil, shape: shape * 1.01))
                items[index - 1].shape = shape
                planted.insert(SceneGrouping.Pair(index, index - 1))
            } else if index % 10 == 4 {
                // A scene with the photo before, a minute later.
                vectors.append(prints.near(vectors[index - 1], distance: 0.4))
                items.append(item(Int64(index), at: Double(index - 1) * 1000 + 60))
                planted.insert(SceneGrouping.Pair(index, index - 1))
            } else {
                vectors.append(prints.random())
                items.append(item(Int64(index), at: Double(index) * 1000, shape: shape))
            }
        }
        let pairs = SceneGrouping.candidates(items, sketches: vectors.flatMap { ScenePrints.sketch(of: $0) })
        #expect(planted.isSubset(of: pairs))
        // Unrelated photos are about 1.41 apart, far beyond any limit.
        #expect(pairs.count < planted.count + 30)
    }

    @Test("Prints keep their distances through 16-bit storage, and sketches estimate them")
    func storage() {
        var prints = Prints()
        let a = prints.random()
        let b = prints.near(a, distance: 0.4)
        let stored = ScenePrints.decode(ScenePrints.encode(a))
        let other = ScenePrints.decode(ScenePrints.encode(b))
        #expect(abs(ScenePrints.distanceSquared(stored[...], other[...]).squareRoot() - 0.4) < 0.005)
        let sketchDistance = distance(ScenePrints.sketch(of: a), ScenePrints.sketch(of: b))
        #expect(abs(sketchDistance - 0.4) < 0.15)
        #expect(ScenePrints.sketch(of: a) == ScenePrints.sketch(of: a))
        #expect(ScenePrints.normalized([0, 0]) == nil)
    }
}

// MARK: The library

@Suite("Scene stacks in the library")
struct SceneLibraryTests {
    /// Photos with thumbnails and prints, as analysis leaves them.
    private struct Fixture {
        let library: TestLibrary
        var assets: [String: AssetID] = [:]

        init() async throws {
            library = try await TestLibrary()
            try await library.execute(
                "INSERT INTO thumbnail_packs (id, tier, byte_count, last_used_at) VALUES (1, 1, 0, 0)")
        }

        mutating func add(
            _ names: [String], directory: String = "DCIM", seconds: [Double?]? = nil, firstHash: UInt8 = 1
        ) async throws {
            let scanned = names.map {
                ScannedFile(
                    name: $0, kind: MediaKind(fileExtension: String($0.split(separator: ".").last!)) ?? .photo,
                    size: 100, modifiedTime: FileTimestamp(nanoseconds: 1000))
            }
            let existing = try await library.store.instances(volume: library.volume, directory: directory)
                .map { ScannedFile(name: $0.path.name, kind: .photo, size: $0.size, modifiedTime: $0.modifiedTime) }
            _ = try await library.store.applyDirectory(
                volume: library.volume, directory: directory, files: existing + scanned)
            for (offset, name) in names.enumerated() {
                let instance = try #require(
                    try await library.store.instance(
                        volume: library.volume, path: RelativePath(directory: directory, name: name)))
                let seconds: Double? = seconds.map { $0[offset] } ?? Double(offset)
                try await library.index(
                    instance, hash: TestLibrary.hash(firstHash + UInt8(offset)),
                    metadata: MediaMetadata(
                        pixelWidth: 4000, pixelHeight: 3000,
                        captureDate: seconds.map {
                            CaptureDate(wallClockMilliseconds: 1_700_000_000_000 + Int64($0 * 1000))
                        }))
                let asset = try await library.reload(instance).assetID
                assets[name] = asset
                try await library.execute(
                    """
                    INSERT INTO thumbnails (asset_id, tier, pack_id, byte_offset, byte_count, width, height)
                    VALUES (?, 1, 1, ?, 10, 320, 240)
                    """, [asset.rawValue, asset.rawValue * 10])
                try await library.execute("UPDATE assets SET thumbnail_state = 2 WHERE id = ?", [asset.rawValue])
            }
        }

        func record(_ name: String, _ print: [Float], aesthetics: Float = 0) async throws {
            let asset = try #require(assets[name])
            try await library.store.recordScenePrints([
                ScenePrintRecord(
                    assetID: asset,
                    thumbnail: ThumbnailLocation(
                        tier: .small, packID: 1, offset: asset.rawValue * 10, length: 10, width: 320, height: 240),
                    revision: 2, print: print, aesthetics: aesthetics, isUtility: false)
            ])
        }

        func browse(
            _ source: BrowseSource = .allItems, open: Set<String> = [], expands: Bool = false
        ) async throws -> [(String, BrowseResult.Flags)] {
            let result = try await library.store.browse(
                source, sort: BrowseSort(key: .name, ascending: true),
                options: BrowseOptions(expandsStacks: expands, openStacks: Set(open.compactMap { assets[$0] })))
            let rows = try await library.store.browseRows(instances: result.instanceIDs)
            return zip(rows, result.flags).map { ($0.path.name, $1) }
        }
    }

    @Test("A burst becomes one tile, which opens to show the rest, and an unchanged run writes nothing")
    func burst() async throws {
        var fixture = try await Fixture()
        try await fixture.add(["a.jpg", "b.jpg", "c.jpg", "other.jpg"], seconds: [0, 5, 10, 15])
        var prints = Prints()
        let a = prints.random()
        try await fixture.record("a.jpg", a)
        try await fixture.record("b.jpg", prints.near(a, distance: 0.3), aesthetics: 0.8)
        try await fixture.record("c.jpg", prints.near(a, distance: 0.25))
        try await fixture.record("other.jpg", prints.random())
        #expect(try await fixture.library.store.pendingSceneAnalysis(revision: 2, after: nil, limit: 10).isEmpty)
        #expect(try await fixture.library.store.sceneAnalysisBacklog(revision: 3) == 4)

        let report = try await fixture.library.store.groupScenes(revision: 2)
        #expect(report.added == 1 && report.stacked == 3)
        let second = try await fixture.library.store.groupScenes(revision: 2)
        #expect(second.added == 0 && second.removed == 0)

        let collapsed = try await fixture.browse()
        #expect(collapsed.map(\.0) == ["b.jpg", "other.jpg"])
        #expect(collapsed[0].1.contains(.similarScenes) && !collapsed[0].1.contains(.openStack))

        let opened = try await fixture.browse(open: ["b.jpg"])
        #expect(opened.map(\.0) == ["a.jpg", "b.jpg", "c.jpg", "other.jpg"])
        #expect(opened[1].1.contains(.openStack))
        #expect(try await fixture.browse(expands: true).count == 4)

        let first = try #require(fixture.assets["a.jpg"])
        let details = try #require(try await fixture.library.store.details(of: first))
        #expect(details.stacks.map(\.kind) == [.similarScene])
        #expect(details.stackMembers.first?.name == "b.jpg")
    }

    @Test("A favorite member shows in Favorites without its cover")
    func favoriteMember() async throws {
        var fixture = try await Fixture()
        try await fixture.add(["a.jpg", "b.jpg"])
        var prints = Prints()
        let a = prints.random()
        try await fixture.record("a.jpg", a, aesthetics: 0.9)
        try await fixture.record("b.jpg", prints.near(a, distance: 0.3))
        try await fixture.library.store.groupScenes(revision: 2)
        try await fixture.library.store.setFavorite([try #require(fixture.assets["b.jpg"])], true)
        #expect(try await fixture.browse(.favorites).map(\.0) == ["b.jpg"])
        // The next grouping makes the favorite the cover.
        try await fixture.library.store.groupScenes(revision: 2)
        #expect(try await fixture.browse().map(\.0) == ["b.jpg"])
    }

    @Test("A RAW+JPEG burst collapses to one tile, and other RAWs stay behind their JPEGs when opened")
    func pairsInScenes() async throws {
        var fixture = try await Fixture()
        try await fixture.add(["a.jpg", "a.nef", "b.jpg", "b.nef"], seconds: [0, 0, 5, 5])
        try await fixture.library.store.pairStacks(volume: fixture.library.volume)
        var prints = Prints()
        let a = prints.random()
        try await fixture.record("a.jpg", a, aesthetics: 0.9)
        try await fixture.record("a.nef", prints.near(a, distance: 0.1))
        try await fixture.record("b.jpg", prints.near(a, distance: 0.35))
        try await fixture.record("b.nef", prints.near(a, distance: 0.35))
        try await fixture.library.store.groupScenes(revision: 2)

        let collapsed = try await fixture.browse()
        #expect(collapsed.map(\.0) == ["a.jpg"])
        #expect(collapsed[0].1.isSuperset(of: [.rawPair, .similarScenes]))
        // Opening it opens everything its cover covers, and b.nef stays behind b.jpg.
        #expect(try await fixture.browse(open: ["a.jpg"]).map(\.0) == ["a.jpg", "a.nef", "b.jpg"])
        #expect(try await fixture.browse(expands: true).count == 4)

        // Pairing again keeps the scene, which holds only the pairs' covers.
        try await fixture.library.store.pairStacks(volume: fixture.library.volume)
        #expect(try await fixture.browse().map(\.0) == ["a.jpg"])
        let first = try #require(fixture.assets["a.jpg"])
        let details = try #require(try await fixture.library.store.details(of: first))
        #expect(details.stacks.map(\.kind) == [.rawAndJPEG, .similarScene])

        // The viewer's strip shows the scene from its photos, the pair from a RAW, and pairs alone when
        // scenes don't stack.
        let names = Dictionary(uniqueKeysWithValues: fixture.assets.map { ($1, $0) })
        let scene = try #require(try await fixture.library.store.stackStrip(of: first, scenes: true))
        #expect(scene.kind == .similarScene && scene.cover == first)
        #expect(scene.members.map { names[$0.asset] } == ["a.jpg", "b.jpg"])
        let raw = try #require(fixture.assets["a.nef"])
        let pair = try #require(try await fixture.library.store.stackStrip(of: raw, scenes: true))
        #expect(pair.kind == .rawAndJPEG && Set(pair.members.map { names[$0.asset] }) == ["a.jpg", "a.nef"])
        #expect(try await fixture.library.store.stackStrip(of: first, scenes: false)?.kind == .rawAndJPEG)
    }

    @Test("A photo whose content changed leaves its scene at the next grouping")
    func changedContent() async throws {
        var fixture = try await Fixture()
        try await fixture.add(["a.jpg", "b.jpg"])
        var prints = Prints()
        let a = prints.random()
        try await fixture.record("a.jpg", a)
        try await fixture.record("b.jpg", prints.near(a, distance: 0.3))
        try await fixture.library.store.groupScenes(revision: 2)
        #expect(try await fixture.browse().count == 1)

        // Edited in place, with a new hash. Its thumbnails and print go with the old content.
        let instance = try #require(
            try await fixture.library.store.instance(
                volume: fixture.library.volume, path: RelativePath(directory: "DCIM", name: "b.jpg")))
        try await fixture.library.index(
            instance, hash: TestLibrary.hash(99),
            metadata: MediaMetadata(
                pixelWidth: 4000, pixelHeight: 3000,
                captureDate: CaptureDate(wallClockMilliseconds: 1_700_000_001_000)))
        #expect(try await fixture.library.store.sceneAnalysisBacklog(revision: 2) == 0)
        let report = try await fixture.library.store.groupScenes(revision: 2)
        #expect(report.removed == 1)
        #expect(try await fixture.browse().count == 2)
    }

    @Test("A print of a thumbnail replaced meanwhile is dropped")
    func staleRecord() async throws {
        var fixture = try await Fixture()
        try await fixture.add(["a.jpg"])
        let asset = try #require(fixture.assets["a.jpg"])
        var prints = Prints()
        let stored = try await fixture.library.store.recordScenePrints([
            ScenePrintRecord(
                assetID: asset,
                thumbnail: ThumbnailLocation(tier: .small, packID: 1, offset: 12345, length: 10, width: 320, height: 240),
                revision: 2, print: prints.random(), aesthetics: 0, isUtility: false)
        ])
        #expect(stored == 0)
        #expect(try await fixture.library.store.sceneAnalysisBacklog(revision: 2) == 1)
    }
}
