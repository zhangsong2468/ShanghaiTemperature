import Foundation

/// One shuffled pass through globally unique photo content. The same digest
/// is one photo regardless of its filename, species folder or color/gray mode.
struct NatureGalleryRound: Codable {
    struct Entry: Codable, Hashable {
        let groupID: String
        let photoID: String
    }

    private var catalog: [Entry] = []
    private var remaining: [Entry] = []
    private var consumed: Set<String> = []
    private var last: Entry?

    static func uniqueEntries(_ input: [Entry]) -> [Entry] {
        var seen = Set<String>()
        return input.sorted {
            ($0.groupID, $0.photoID) < ($1.groupID, $1.photoID)
        }.filter { seen.insert($0.photoID).inserted }
    }

    private static func shuffled(_ entries: [Entry], after last: Entry?) -> [Entry] {
        let groups = Dictionary(grouping: entries, by: \.groupID)
        var order = groups.keys.shuffled()
        if order.count > 1, order.first == last?.groupID {
            order.swapAt(0, Int.random(in: 1..<order.count))
        }
        var result = order.flatMap { groups[$0, default: []].shuffled() }
        // A single-species library must also avoid repeating the last photo
        // immediately at a round boundary when another photo is available.
        if result.count > 1, result.first?.photoID == last?.photoID,
           let alternative = result.indices.dropFirst().first(where: {
               result[$0].groupID == result[0].groupID &&
               result[$0].photoID != last?.photoID
           }) {
            result.swapAt(0, alternative)
        }
        return result
    }

    mutating func next(from input: [Entry]) -> Entry? {
        let unique = Self.uniqueEntries(input)
        guard !unique.isEmpty else { return nil }
        // If a later app version adds or removes photos, retain previously
        // consumed fingerprints and choose only still-unseen content.
        if catalog != unique {
            catalog = unique
            remaining = Self.shuffled(unique.filter { !consumed.contains($0.photoID) },
                                      after: last)
        }
        if remaining.isEmpty {
            // Only here may the next full random round begin.
            consumed.removeAll()
            remaining = Self.shuffled(catalog, after: last)
        }
        guard !remaining.isEmpty else { return nil }
        let entry = remaining.removeFirst()
        consumed.insert(entry.photoID)
        last = entry
        return entry
    }
}
