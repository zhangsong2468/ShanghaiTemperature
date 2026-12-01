import Foundation
import XCTest
@testable import WeatherCore

final class TraditionalTimeTests: XCTestCase {
    func testEveryHourUsesShanghaiTraditionalTime() throws {
        let day = try XCTUnwrap(ShanghaiTime.parseDay("2026-12-01"))
        let expected = [
            "子正 · 夜半。", "丑初 · 鸡鸣。", "丑正 · 鸡鸣。", "寅初 · 平旦。",
            "寅正 · 平旦。", "卯初 · 日出。", "卯正 · 日出。", "辰初 · 食时。",
            "辰正 · 食时。", "巳初 · 隅中。", "巳正 · 隅中。", "午初 · 日中。",
            "午正 · 日中。", "未初 · 日昳。", "未正 · 日昳。", "申初 · 晡时。",
            "申正 · 晡时。", "酉初 · 日入。", "酉正 · 日入。", "戌初 · 黄昏。",
            "戌正 · 黄昏。", "亥初 · 人定。", "亥正 · 人定。", "子初 · 夜半。",
        ]

        for hour in 0..<24 {
            let date = try XCTUnwrap(
                ShanghaiTime.calendar.date(byAdding: .hour, value: hour, to: day))
            XCTAssertEqual(TraditionalTime.label(at: date), expected[hour])
        }
    }
}
