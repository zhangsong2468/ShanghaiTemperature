import XCTest
import Foundation
@testable import WeatherCore

final class NatureGalleryRoundTests: XCTestCase {
    typealias Entry = NatureGalleryRound.Entry

    private let photos: [Entry] = [
        Entry(groupID: "A", photoID: "1"), Entry(groupID: "A", photoID: "2"),
        Entry(groupID: "A", photoID: "2"), // duplicate within species
        Entry(groupID: "B", photoID: "2"), // duplicate between species
        Entry(groupID: "B", photoID: "3"), Entry(groupID: "C", photoID: "4")
    ]

    func testGlobalDedupeAndCompleteRounds() {
        var round = NatureGalleryRound()
        var previous: Entry?
        for _ in 0..<100 {
            let sequence = (0..<4).compactMap { _ in round.next(from: photos) }
            XCTAssertEqual(Set(sequence.map(\.photoID)), Set(["1", "2", "3", "4"]))
            XCTAssertEqual(sequence.count, 4)
            XCTAssertNotEqual(previous?.photoID, sequence.first?.photoID)
            if let previous { XCTAssertNotEqual(previous.groupID, sequence.first?.groupID) }
            // Each species occupies a single contiguous segment per round.
            let segments = sequence.enumerated().filter { pair in
                pair.offset == 0 || sequence[pair.offset - 1].groupID != pair.element.groupID
            }.map { $0.element.groupID }
            XCTAssertEqual(Set(segments).count, segments.count)
            previous = sequence.last
        }
    }

    func testSavedRoundResumesWithoutRepeating() throws {
        var first = NatureGalleryRound()
        let a = try XCTUnwrap(first.next(from: photos))
        let b = try XCTUnwrap(first.next(from: photos))
        let data = try JSONEncoder().encode(first)
        var resumed = try JSONDecoder().decode(NatureGalleryRound.self, from: data)
        let c = try XCTUnwrap(resumed.next(from: Array(photos.reversed())))
        let d = try XCTUnwrap(resumed.next(from: photos))
        XCTAssertEqual(Set([a, b, c, d].map(\.photoID)), Set(["1", "2", "3", "4"]))
    }

    func testCatalogUpdateRetainsConsumedFingerprints() throws {
        var round = NatureGalleryRound()
        let first = try XCTUnwrap(round.next(from: photos))
        let expanded = photos + [Entry(groupID: "D", photoID: "5")]
        let rest = (0..<4).compactMap { _ in round.next(from: expanded) }
        XCTAssertFalse(rest.contains { $0.photoID == first.photoID })
        XCTAssertEqual(Set(rest.map(\.photoID)), Set(["1","2","3","4","5"]).subtracting([first.photoID]))
    }

    func testOneSpeciesDoesNotRepeatAtBoundary() {
        var round = NatureGalleryRound()
        let pool = [Entry(groupID: "A", photoID: "1"), Entry(groupID: "A", photoID: "2")]
        var last: Entry?
        for _ in 0..<100 {
            let next = round.next(from: pool)
            XCTAssertNotEqual(last?.photoID, next?.photoID)
            last = next
        }
    }
}
