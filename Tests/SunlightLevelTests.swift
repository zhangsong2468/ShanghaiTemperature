import Foundation
import XCTest
@testable import WeatherCore

final class SunlightLevelTests: XCTestCase {
    func testAllThirtyDescriptions() {
        let titles = ["夜间","天光初现","阳光极微","阳光微弱","阳光很弱","阳光偏弱","阳光渐显","阳光柔和","阳光温和","阳光较柔","阳光适中","阳光尚可","阳光明朗","阳光渐强","阳光较亮","阳光充足","阳光偏强","阳光较强","阳光明亮","阳光强劲","阳光很强","阳光耀眼","阳光炽亮","阳光强烈","阳光炽烈","阳光灼亮","阳光极强","阳光灼烈","阳光极烈","阳光盛极"]
        for (level, title) in titles.enumerated() {
            XCTAssertEqual(SunlightLevel(value: level).display, "\(title) · \(level)级")
        }
    }

    func testLevelBoundariesAndNight() {
        XCTAssertEqual(SunlightLevel.level(radiation: 0, isDay: true), 1)
        XCTAssertEqual(SunlightLevel.level(radiation: 35, isDay: true), 2)
        XCTAssertEqual(SunlightLevel.level(radiation: 595, isDay: true), 18)
        XCTAssertEqual(SunlightLevel.level(radiation: 2_000, isDay: true), 29)
        XCTAssertEqual(SunlightLevel.level(radiation: 900, isDay: false), 0)
    }

    func testDecodesFifteenMinuteSamples() throws {
        let json = """
        {"timezone":"Asia/Shanghai",
         "minutely_15_units":{"shortwave_radiation":"W/m²","is_day":""},
         "minutely_15":{"time":["2026-12-08T00:00","2026-12-08T00:15"],
         "shortwave_radiation":[0,140],"is_day":[0,1]}}
        """.data(using: .utf8)!
        let record = try SunlightDecoder.decode(json, fetchedAt: Date())
        XCTAssertEqual(record.samples.count, 2)
        let time = ShanghaiTime.calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 8, hour: 0, minute: 20))!
        XCTAssertEqual(record.level(at: time)?.value, 5)
        XCTAssertEqual(SunlightRecord.refreshInterval, 15 * 60)
    }
}
