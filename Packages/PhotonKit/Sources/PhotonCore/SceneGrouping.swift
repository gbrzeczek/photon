import Accelerate
import Foundation
import Synchronization

/// Feature prints as the library stores them: unit vectors in 16-bit floats, with a short random
/// projection beside each for finding candidates across a whole library without loading every print.
public enum ScenePrints {
    /// The projection's length. Distances between sketches estimate distances between prints, to within
    /// about 18% of the squared distance, which is plenty for choosing pairs to compare exactly.
    public static let sketchLength = 64

    /// The vector scaled to unit length, or nil when it's empty, zero or not finite.
    public static func normalized(_ vector: [Float]) -> [Float]? {
        guard !vector.isEmpty else { return nil }
        let length = sqrt(vector.reduce(0) { $0 + $1 * $1 })
        guard length.isFinite, length > 0 else { return nil }
        return vector.map { $0 / length }
    }

    /// IEEE half floats, converted by vImage rather than Swift's `Float16`, which doesn't exist on Intel
    /// Macs. The bytes are the same on both.
    static func encode(_ vector: [Float]) -> Data {
        var halves = [UInt16](repeating: 0, count: vector.count)
        vector.withUnsafeBufferPointer { source in
            halves.withUnsafeMutableBufferPointer { target in
                var from = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: source.baseAddress), height: 1,
                    width: vImagePixelCount(vector.count), rowBytes: vector.count * MemoryLayout<Float>.size)
                var to = vImage_Buffer(
                    data: target.baseAddress, height: 1, width: vImagePixelCount(vector.count),
                    rowBytes: vector.count * MemoryLayout<UInt16>.size)
                _ = vImageConvert_PlanarFtoPlanar16F(&from, &to, vImage_Flags(kvImageNoFlags))
            }
        }
        return halves.withUnsafeBytes { Data($0) }
    }

    static func decode(_ data: Data) -> [Float] {
        let count = data.count / MemoryLayout<UInt16>.size
        guard count > 0 else { return [] }
        var halves = [UInt16](repeating: 0, count: count)
        _ = halves.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        var floats = [Float](repeating: 0, count: count)
        halves.withUnsafeMutableBufferPointer { source in
            floats.withUnsafeMutableBufferPointer { target in
                var from = vImage_Buffer(
                    data: source.baseAddress, height: 1, width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<UInt16>.size)
                var to = vImage_Buffer(
                    data: target.baseAddress, height: 1, width: vImagePixelCount(count),
                    rowBytes: count * MemoryLayout<Float>.size)
                _ = vImageConvert_Planar16FtoPlanarF(&from, &to, vImage_Flags(kvImageNoFlags))
            }
        }
        return floats
    }

    /// A fixed Gaussian projection, the same in every library and every run, so stored sketches stay
    /// comparable. Entries have variance 1/`sketchLength`, so a sketch keeps its print's length on average.
    static func sketch(of vector: [Float]) -> [Float] {
        let matrix = projection(dimension: vector.count)
        var output = [Float](repeating: 0, count: sketchLength)
        // (sketchLength × dimension) · (dimension × 1).
        vDSP_mmul(matrix, 1, vector, 1, &output, 1, vDSP_Length(sketchLength), 1, vDSP_Length(vector.count))
        return output
    }

    private static let projections = Mutex<[Int: [Float]]>([:])

    private static func projection(dimension: Int) -> [Float] {
        if let existing = projections.withLock({ $0[dimension] }) { return existing }
        // SplitMix64 and Box–Muller, written out so that no library's generator can change the result.
        var state: UInt64 = 0x5CE7_E5A1_0000_0000 &+ UInt64(dimension)
        func next() -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            value ^= value >> 31
            return (Double(value >> 11) + 0.5) / Double(1 << 53)
        }
        let scale = 1 / Double(sketchLength).squareRoot()
        var matrix = [Float](repeating: 0, count: sketchLength * dimension)
        var index = 0
        while index < matrix.count {
            let radius = (-2 * log(next())).squareRoot()
            let angle = 2 * Double.pi * next()
            matrix[index] = Float(radius * cos(angle) * scale)
            if index + 1 < matrix.count { matrix[index + 1] = Float(radius * sin(angle) * scale) }
            index += 2
        }
        return projections.withLock { cache in
            if let raced = cache[dimension] { return raced }
            cache[dimension] = matrix
            return matrix
        }
    }

    /// Squared Euclidean distance between two prints of the same length.
    static func distanceSquared(_ a: ArraySlice<Float>, _ b: ArraySlice<Float>) -> Float {
        guard a.count == b.count else { return .infinity }
        var sum: Float = 0
        var i = a.startIndex
        var j = b.startIndex
        while i < a.endIndex {
            let difference = a[i] - b[j]
            sum += difference * difference
            i += 1
            j += 1
        }
        return sum
    }
}

/// The rules for similar scenes and near-duplicates, from docs/PLAN.md, apart from the database so they
/// can be tested on their own. Distances are Euclidean between unit feature prints of the 320 px
/// thumbnails, so from 0 to 2.
///
/// - A **near-duplicate** is within `nearDuplicate` of another photo with the same shape, taken at the
///   same moment if both say when. Found across the whole library, because a copy can be anywhere.
/// - A **similar scene** is within `similarScene` of another photo taken at most `sceneSeconds` apart.
///   Screenshots and documents never are.
///
/// Links join stacks closest first. A stack holding a scene stays one shot: no two of its photos are
/// further apart than `sceneSpread`, and it spans at most `sceneSpanSeconds`, so a slow drift of poses
/// or a group changing places doesn't chain into one stack. Copies alone join through any link.
enum SceneGrouping {
    struct Item {
        var asset: Int64
        /// Wall-clock milliseconds, as stored.
        var capture: Int64?
        /// Long edge over short edge, so a turned copy has the same shape. Zero when unknown.
        var shape: Float
        var pixels: Int
        var isFavorite: Bool
        var aesthetics: Float
        var isUtility: Bool
    }

    struct Thresholds {
        /// Measured on macOS's own landscape photos: resized, brightened, darkened and lightly cropped
        /// copies stayed under 0.39, and different photos of one place at different times started at 0.50.
        var nearDuplicate: Float = 0.40
        /// Measured on a real library of 23,000 photos: retakes with a slightly different pose or angle
        /// were under 0.40, and from 0.40 people had moved, left or come in, or the framing had changed.
        var similarScene: Float = 0.40
        var sceneSeconds: Int64 = 60
        /// The furthest apart any two photos of a scene may be.
        var sceneSpread: Float = 0.45
        var sceneSpanSeconds: Int64 = 120
        /// Copies keep the original's capture date, to the second.
        var sameMomentMilliseconds: Int64 = 2000
        var shapeTolerance: Float = 0.03
        /// How far a sketch may be from the truth and still find a pair, as a factor on the squared
        /// distance. About five standard deviations of the projection's error.
        var sketchSlack: Float = 1.9
        /// A burst longer than this compares each photo with the next this many only.
        var maximumNeighbors = 256
    }

    struct Pair: Hashable {
        var first: Int32
        var second: Int32
        init(_ a: Int, _ b: Int) {
            first = Int32(min(a, b))
            second = Int32(max(a, b))
        }
    }

    // MARK: Candidates

    /// Pairs worth an exact look, from the sketches alone: close in time and roughly alike, or of the
    /// same shape and roughly identical. `sketches` holds `items.count` rows of `ScenePrints.sketchLength`.
    static func candidates(_ items: [Item], sketches: [Float], thresholds: Thresholds = Thresholds()) -> Set<Pair> {
        let length = ScenePrints.sketchLength
        precondition(sketches.count == items.count * length)
        var pairs = Set<Pair>()
        guard items.count > 1 else { return pairs }
        var norms = [Float](repeating: 0, count: items.count)
        sketches.withUnsafeBufferPointer { buffer in
            for index in items.indices {
                vDSP_svesq(buffer.baseAddress! + index * length, 1, &norms[index], vDSP_Length(length))
            }
        }

        // Close in time.
        let sceneLimit = thresholds.similarScene * thresholds.similarScene * thresholds.sketchSlack
        let dated = items.indices.filter { items[$0].capture != nil && !items[$0].isUtility }
            .sorted { items[$0].capture! < items[$1].capture! }
        sketches.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress!
            for (position, a) in dated.enumerated() {
                let time = items[a].capture!
                for b in dated[(position + 1)...].prefix(thresholds.maximumNeighbors) {
                    guard items[b].capture! - time <= thresholds.sceneSeconds * 1000 else { break }
                    var dot: Float = 0
                    vDSP_dotpr(base + a * length, 1, base + b * length, 1, &dot, vDSP_Length(length))
                    if norms[a] + norms[b] - 2 * dot <= sceneLimit { pairs.insert(Pair(a, b)) }
                }
            }
        }

        // The same shape, anywhere in the library. Sorted by shape, so blocks of different shapes are
        // skipped, and compared a block at a time as matrix products.
        let nearLimit = thresholds.nearDuplicate * thresholds.nearDuplicate * thresholds.sketchSlack
        let order = items.indices.sorted { items[$0].shape < items[$1].shape }
        var sorted = [Float](repeating: 0, count: sketches.count)
        for (row, index) in order.enumerated() {
            for k in 0..<length { sorted[row * length + k] = sketches[index * length + k] }
        }
        let rowBlock = 256
        let columnBlock = 2048
        var transposed = [Float](repeating: 0, count: length * columnBlock)
        var products = [Float](repeating: 0, count: rowBlock * columnBlock)
        var negatedNorms = [Float](repeating: 0, count: columnBlock)
        var scores = [Float](repeating: 0, count: columnBlock)
        var columnStart = 0
        while columnStart < order.count {
            let columnEnd = min(order.count, columnStart + columnBlock)
            let columns = columnEnd - columnStart
            sorted.withUnsafeBufferPointer { buffer in
                vDSP_mtrans(
                    buffer.baseAddress! + columnStart * length, 1, &transposed, 1, vDSP_Length(length),
                    vDSP_Length(columns))
            }
            for column in 0..<columns { negatedNorms[column] = -norms[order[columnStart + column]] }
            var rowStart = 0
            while rowStart < columnEnd {
                let rowEnd = min(columnEnd, rowStart + rowBlock)
                let rows = rowEnd - rowStart
                // Sorted by shape, so when this block's widest is narrower than the columns' narrowest,
                // nothing here can match.
                let widest = items[order[rowEnd - 1]].shape
                let narrowest = items[order[columnStart]].shape
                if narrowest - widest <= thresholds.shapeTolerance * max(widest, narrowest) {
                    sorted.withUnsafeBufferPointer { buffer in
                        // (rows × length) · (length × columns).
                        vDSP_mmul(
                            buffer.baseAddress! + rowStart * length, 1, transposed, 1, &products, 1,
                            vDSP_Length(rows), vDSP_Length(columns), vDSP_Length(length))
                    }
                    for row in 0..<rows {
                        let a = order[rowStart + row]
                        let firstColumn = max(0, rowStart + row + 1 - columnStart)
                        guard firstColumn < columns else { continue }
                        // A pair is close when 2·dot − |b|² ≥ |a|² − limit. Most rows have none, and
                        // one vectorized pass says so.
                        let count = vDSP_Length(columns - firstColumn)
                        var two: Float = 2
                        var best: Float = -.infinity
                        products.withUnsafeBufferPointer { products in
                            negatedNorms.withUnsafeBufferPointer { negated in
                                vDSP_vsma(
                                    products.baseAddress! + row * columns + firstColumn, 1, &two,
                                    negated.baseAddress! + firstColumn, 1, &scores, 1, count)
                            }
                        }
                        vDSP_maxv(scores, 1, &best, count)
                        let floor = norms[a] - nearLimit
                        guard best >= floor else { continue }
                        for offset in 0..<Int(count) where scores[offset] >= floor {
                            let b = order[columnStart + firstColumn + offset]
                            if isSameShape(items[a], items[b], thresholds),
                                isSameMoment(items[a], items[b], thresholds)
                            {
                                pairs.insert(Pair(a, b))
                            }
                        }
                    }
                }
                rowStart = rowEnd
            }
            columnStart = columnEnd
        }
        return pairs
    }

    private static func isSameShape(_ a: Item, _ b: Item, _ thresholds: Thresholds) -> Bool {
        abs(a.shape - b.shape) <= thresholds.shapeTolerance * max(a.shape, b.shape)
    }

    /// Taken at the same moment, or at least one doesn't say when.
    private static func isSameMoment(_ a: Item, _ b: Item, _ thresholds: Thresholds) -> Bool {
        guard let left = a.capture, let right = b.capture else { return true }
        return abs(left - right) <= thresholds.sameMomentMilliseconds
    }

    // MARK: Stacks

    /// Stacks from exact distances between candidate pairs. `distance` returns nil when a print is
    /// missing, and the pair is skipped. Each stack lists its cover first.
    static func stacks(
        _ items: [Item], pairs: Set<Pair>, thresholds: Thresholds = Thresholds(),
        distance: (Int, Int) -> Float?
    ) -> [StackPairing.Stack] {
        var parent = Array(items.indices)
        var hasScene = [Bool](repeating: false, count: items.count)
        var members: [Int: [Int]] = [:]
        func root(_ index: Int) -> Int {
            var index = index
            while parent[index] != index {
                parent[index] = parent[parent[index]]
                index = parent[index]
            }
            return index
        }
        func group(_ index: Int) -> [Int] { members[index] ?? [index] }
        /// Whether two stacks, one of them holding a scene, still make one shot together.
        func staysOneShot(_ a: [Int], _ b: [Int]) -> Bool {
            let captures = (a + b).compactMap { items[$0].capture }
            if let first = captures.min(), let last = captures.max(), last - first > thresholds.sceneSpanSeconds * 1000 {
                return false
            }
            for x in a {
                for y in b {
                    guard let measured = distance(x, y), measured <= thresholds.sceneSpread else { return false }
                }
            }
            return true
        }
        func join(_ a: Int, _ b: Int, scene: Bool) {
            let (ra, rb) = (root(a), root(b))
            guard ra != rb else {
                if scene { hasScene[ra] = true }
                return
            }
            let isScene = scene || hasScene[ra] || hasScene[rb]
            if isScene, !staysOneShot(group(ra), group(rb)) { return }
            let (keep, drop) = ra < rb ? (ra, rb) : (rb, ra)
            parent[drop] = keep
            members[keep] = group(keep) + group(drop)
            members[drop] = nil
            hasScene[keep] = isScene
        }

        // Closest first, in a stable order, so a run gives the same stacks whatever order the set
        // iterates in.
        var measured: [(distance: Float, pair: Pair)] = []
        for pair in pairs {
            if let value = distance(Int(pair.first), Int(pair.second)) { measured.append((value, pair)) }
        }
        measured.sort { ($0.distance, $0.pair.first, $0.pair.second) < ($1.distance, $1.pair.first, $1.pair.second) }
        for (value, pair) in measured {
            let (a, b) = (Int(pair.first), Int(pair.second))
            let (left, right) = (items[a], items[b])
            let apart = left.capture.flatMap { l in right.capture.map { r in abs(l - r) } }
            if value <= thresholds.nearDuplicate, isSameShape(left, right, thresholds),
                isSameMoment(left, right, thresholds)
            {
                join(a, b, scene: false)
            } else if value <= thresholds.similarScene, let apart, apart <= thresholds.sceneSeconds * 1000,
                !left.isUtility, !right.isUtility
            {
                join(a, b, scene: true)
            }
        }

        var groups: [Int: [Int]] = [:]
        for index in items.indices {
            groups[root(index), default: []].append(index)
        }
        var stacks: [StackPairing.Stack] = []
        for (rootIndex, members) in groups where members.count >= 2 {
            let kind: StackKind = hasScene[rootIndex] ? .similarScene : .nearDuplicate
            let cover = members.max { isBetterCover(items[$1], than: items[$0], kind: kind) }!
            let rest = members.filter { $0 != cover }.sorted {
                let (l, r) = (items[$0], items[$1])
                return (l.capture ?? .max, l.asset) < (r.capture ?? .max, r.asset)
            }
            stacks.append(StackPairing.Stack(kind: kind, members: ([cover] + rest).map { items[$0].asset }))
        }
        return stacks.sorted { $0.members[0] < $1.members[0] }
    }

    /// A favorite first, since the user chose it. Then for near-duplicates the largest copy, and for
    /// scenes the one Vision rates best. The earliest asset settles a tie, so a cover doesn't wander.
    static func isBetterCover(_ a: Item, than b: Item, kind: StackKind) -> Bool {
        if a.isFavorite != b.isFavorite { return a.isFavorite }
        if kind == .nearDuplicate, a.pixels != b.pixels { return a.pixels > b.pixels }
        if a.aesthetics != b.aesthetics { return a.aesthetics > b.aesthetics }
        if a.pixels != b.pixels { return a.pixels > b.pixels }
        return a.asset < b.asset
    }
}
