import Foundation
import Testing
@testable import NotTennaPodCore

/// The chunked ordered storage against a plain sorted `Array` over random operations at three chunk capacities (100,000
/// in the full set, 20,000 in the short one) and through a merge, and the bound that makes it worth having: an insert or
/// removal at the front of a 100,000-member list moves at most one chunk, not the whole list.
@Suite struct ChunkedOrderedListTests {
    struct Item: Equatable { let key: Int; let id: Int }
    static func precedes(_ a: Item, _ b: Item) -> Bool { a.key != b.key ? a.key < b.key : a.id < b.id }

    /// The full set runs 100,000 operations at each capacity, the short set 20,000 of the same sequence. Both split chunks at
    /// every capacity; at capacity 16 removals also merge small chunks with a neighbour, at capacity 4 they empty chunks (a
    /// merge needs a non-empty chunk below a quarter of the capacity, which capacity 4 cannot have), and at capacity 256 the
    /// growing list reaches no merge, which `aSmallChunkMergesWithItsNeighbour` makes.
    @Test(arguments: TestSeeds.pick([(4, 100_000), (16, 100_000), (256, 100_000)], short: [(4, 20_000), (16, 20_000), (256, 20_000)]))
    func randomOperationsMatchASortedArray(capacity: Int, steps: Int) {
        var random = LargeAndroidLibrary.Random(state: 0xC4_0000 + UInt64(capacity))
        var reference: [Item] = []
        var list = ChunkedOrderedList<Item>(sorted: [], capacity: capacity, by: Self.precedes)
        var nextID = 0
        for step in 0..<steps {
            switch random.int(0...9) {
            case 0...4:
                // Keys collide often: ties are broken by ID.
                let item = Item(key: random.int(0...200), id: nextID); nextID += 1
                let rank = list.insert(item)
                var low = 0, high = reference.count
                while low < high { let middle = (low + high) / 2; if Self.precedes(reference[middle], item) { low = middle + 1 } else { high = middle } }
                let expected = low
                reference.insert(item, at: expected)
                if rank != expected { Issue.record("insert rank at step \(step)"); return }
            case 5...7:
                guard !reference.isEmpty else { continue }
                let index = random.int(0...(reference.count - 1))
                let rank = list.remove(reference[index])
                reference.remove(at: index)
                if rank != index { Issue.record("remove rank at step \(step)"); return }
            case 8:
                // An element not present is neither found nor removed; one present is not inserted twice.
                #expect(list.remove(Item(key: -1, id: -1)) == nil)
                if let present = reference.first { #expect(list.insert(present) == nil) }
            default:
                guard !reference.isEmpty else { continue }
                let lower = random.int(0...(reference.count - 1)), upper = min(reference.count, lower + random.int(0...300))
                #expect(list.elements(lower..<upper) == Array(reference[lower..<upper]))
                let index = random.int(0...(reference.count - 1))
                #expect(list.element(at: index) == reference[index])
                #expect(list.rank(of: reference[index]) == index)
            }
            if step % 5_000 == 0 {
                #expect(list.all == reference)
                #expect(list.chunkSizes.allSatisfy { $0 >= 1 && $0 <= capacity })
            }
            if list.count != reference.count { Issue.record("count at step \(step)"); return }
        }
        #expect(list.all == reference)
        #expect(list.chunkSizes.allSatisfy { $0 >= 1 && $0 <= capacity })
        let metrics = list.metrics
        print("ChunkedOrderedList capacity \(capacity), \(steps) operations: \(metrics.splits) splits, \(metrics.merges) merges, \(metrics.chunksEmptied) emptied, \(reference.count) members")
        #expect(metrics.splits > 0, "splits at capacity \(capacity)")
        if capacity == 16 { #expect(metrics.merges > 0, "merges at capacity 16") }
        if capacity == 4 { #expect(metrics.chunksEmptied > 0, "emptied chunks at capacity 4") }
    }

    /// A chunk that falls below a quarter of its capacity joins a neighbour it fits in: removals from the first of four half
    /// full chunks, checked against the sorted array after each, merge it with the second once, and nothing else.
    @Test(arguments: [16, 256])
    func aSmallChunkMergesWithItsNeighbour(capacity: Int) {
        var reference = (0..<(capacity * 2)).map { Item(key: $0, id: $0) }
        var list = ChunkedOrderedList<Item>(sorted: reference, capacity: capacity, by: Self.precedes)
        #expect(list.chunkSizes == Array(repeating: capacity / 2, count: 4))
        list.metrics = .init()
        for _ in 0..<(capacity / 2 - capacity / 4 + 1) {
            #expect(list.remove(reference[0]) == 0)
            reference.removeFirst()
            #expect(list.all == reference)
        }
        #expect(list.metrics.merges == 1 && list.metrics.chunksEmptied == 0 && list.metrics.splits == 0, "\(list.metrics)")
        #expect(list.chunkSizes == [capacity / 4 - 1 + capacity / 2, capacity / 2, capacity / 2])
        #expect(list.element(at: 0) == reference[0] && list.rank(of: reference.last!) == reference.count - 1)
    }

    /// A newest-episode insert and a front removal at 10k, 54k and 100k members move at most one chunk (256) of elements
    /// plus a split; the directory work is reported and stays below N/64.
    @Test(arguments: [10_000, 54_000, 100_000])
    func frontChangesMoveOneChunk(size: Int) {
        var list = ChunkedOrderedList<Item>(sorted: (0..<size).map { Item(key: $0, id: $0) }, capacity: 256, by: Self.precedes)
        list.metrics = .init()
        list.insert(Item(key: -1, id: -1))
        #expect(list.metrics.elementsMoved <= 256 + 128, "insert moved \(list.metrics.elementsMoved)")
        #expect(list.metrics.directoryVisited <= size / 64 + 32)
        list.metrics = .init()
        list.remove(Item(key: 0, id: 0))
        #expect(list.metrics.elementsMoved <= 256, "remove moved \(list.metrics.elementsMoved)")
        #expect(list.metrics.directoryVisited <= size / 64 + 32)
        #expect(list.element(at: 0) == Item(key: -1, id: -1) && list.count == size)
    }
}
