import XCTest
import Foundation
@testable import WeatherCore

final class CommuteRainForecastTests: XCTestCase {
    private let fixed = ShanghaiTime.parseDay("2026-11-20")!.addingTimeInterval(12 * 3600)

    private func record(at date: Date, amounts: [Int: Double] = [:], showers: [Int: Double] = [:],
                        snow: [Int: Double] = [:], codes: [Int: Int] = [:],
                        missing: Set<Int> = []) -> CommuteRainRecord {
        let start = ShanghaiTime.calendar.startOfDay(for: date)
        let hours = (0..<72).map { index in
            CommuteRainHour(date: start.addingTimeInterval(Double(index) * 3600),
                rain: missing.contains(index) ? nil : amounts[index] ?? 0,
                showers: showers[index] ?? 0, snowfall: snow[index] ?? 0,
                weatherCode: codes[index] ?? 0)
        }
        return CommuteRainRecord(schema: 1, source: CommuteRainRecord.source, fetchedAt: date, hours: hours)
    }

    private func fixture(_ handler: @escaping (URLRequest) throws -> (Int, Data)) -> URLSession {
        StubWeatherProtocol.lock.lock()
        StubWeatherProtocol.responder = handler
        StubWeatherProtocol.count = 0
        StubWeatherProtocol.lock.unlock()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubWeatherProtocol.self]
        return URLSession(configuration: config)
    }

    private func requestCount() -> Int {
        StubWeatherProtocol.lock.lock()
        defer { StubWeatherProtocol.lock.unlock() }
        return StubWeatherProtocol.count
    }

    private func payload() throws -> Data {
        let saved = record(at: fixed, amounts: [33: 1, 45: 8])
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = ShanghaiTime.zone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm"
        return try JSONSerialization.data(withJSONObject: [
            "latitude": 31.247803, "longitude": 121.5, "timezone": "Asia/Shanghai",
            "hourly_units": ["time": "iso8601", "rain": "mm", "showers": "mm",
                             "snowfall": "cm", "weather_code": "wmo code"],
            "hourly": ["time": saved.hours.map { formatter.string(from: $0.date) },
                       "rain": saved.hours.map { $0.rain! },
                       "showers": saved.hours.map { $0.showers! },
                       "snowfall": saved.hours.map { $0.snowfall! },
                       "weather_code": saved.hours.map { $0.weatherCode! }]
        ])
    }

    func testDetailedDailySkyWeatherCodes() {
        let cases: [(Int, DailySkyWeather)] = [
            (51, .drizzle), (53, .drizzle), (55, .drizzle),
            (56, .freezingDrizzle), (57, .freezingDrizzle),
            (61, .rain), (63, .moderateRain), (65, .heavyRain),
            (66, .freezingRain), (67, .freezingRain),
            (71, .lightSnow), (73, .moderateSnow), (75, .heavySnow),
            (77, .snowGrains),
            (80, .lightShowers), (81, .moderateShowers),
            (82, .heavyShowers),
            (85, .lightSnowShowers), (86, .heavySnowShowers),
            (95, .thunder), (97, .thunder),
            (96, .hail), (99, .hail)
        ]

        for (code, expected) in cases {
            XCTAssertEqual(
                record(at: fixed, codes: [11: code])
                    .daytimeWeather(at: fixed),
                expected, "weather_code: \(code)"
            )
        }
    }

    func testDailySkyReusesCommuteRainThresholds() {
        XCTAssertEqual(
            record(at: fixed, amounts: [11: 2.49])
                .daytimeWeather(at: fixed), .rain)

        XCTAssertEqual(
            record(at: fixed, amounts: [11: 2.5])
                .daytimeWeather(at: fixed), .moderateRain)

        XCTAssertEqual(
            record(at: fixed, amounts: [11: 7.99])
                .daytimeWeather(at: fixed), .moderateRain)

        XCTAssertEqual(
            record(at: fixed, amounts: [11: 8])
                .daytimeWeather(at: fixed), .heavyRain)

        XCTAssertEqual(
            record(at: fixed, amounts: [11: 8], codes: [11: 80])
                .daytimeWeather(at: fixed), .heavyShowers)

        XCTAssertEqual(
            record(at: fixed, amounts: [12: 8], codes: [11: 80])
                .daytimeWeather(at: fixed), .heavyRain)
    }

    func testDailySkyWeatherAndPrecedingHourBoundaries() {
        XCTAssertEqual(record(at: fixed).daytimeWeather(at: fixed), .clear)
        XCTAssertEqual(record(at: fixed, amounts: [8: 8]).daytimeWeather(at: fixed), .clear)
        XCTAssertEqual(record(at: fixed, amounts: [18: 8]).daytimeWeather(at: fixed), .heavyRain)
        XCTAssertEqual(record(at: fixed, amounts: [10: 0.1]).daytimeWeather(at: fixed), .rain)
        XCTAssertEqual(record(at: fixed, snow: [11: 0.1]).daytimeWeather(at: fixed), .snow)
        XCTAssertEqual(record(at: fixed, codes: [11: 99]).daytimeWeather(at: fixed), .hail)
        XCTAssertEqual(record(at: fixed, codes: [11: 97]).daytimeWeather(at: fixed), .thunder)
        XCTAssertEqual(record(at: fixed, codes: [11: 66]).daytimeWeather(at: fixed), .freezingRain)
        XCTAssertEqual(record(at: fixed, codes: [11: 51]).daytimeWeather(at: fixed), .drizzle)
        XCTAssertNil(record(at: fixed, missing: [11]).daytimeWeather(at: fixed))
        var windy = record(at: fixed, amounts: [11: 8])
        var gusts = Array<Double?>(repeating: 0, count: 72)
        gusts[11] = 118
        windy.sky = DailySkyData(windSpeeds: Array(repeating: 0, count: 72), windGusts: gusts, moonPhases: nil)
        XCTAssertEqual(windy.daytimeWeather(at: fixed), .extremeWind)
        gusts[8] = 150 // precedes the activity window
        gusts[11] = 75
        windy.sky?.windGusts = gusts
        XCTAssertEqual(windy.daytimeWeather(at: fixed), .windy)
    }


    func testDailySkyActivityWindowUntil22() {
        XCTAssertEqual(
            record(at: fixed, amounts: [8: 8])
                .daytimeWeather(at: fixed), .clear)

        XCTAssertEqual(
            record(at: fixed, amounts: [21: 1])
                .daytimeWeather(at: fixed), .rain)

        XCTAssertEqual(
            record(at: fixed, amounts: [22: 8])
                .daytimeWeather(at: fixed), .heavyRain)

        XCTAssertEqual(
            record(at: fixed, amounts: [23: 8])
                .daytimeWeather(at: fixed), .clear)

        XCTAssertEqual(
            record(at: fixed, codes: [20: 95])
                .daytimeWeather(at: fixed), .thunder)

        XCTAssertEqual(
            record(at: fixed, codes: [21: 99])
                .daytimeWeather(at: fixed), .hail)

        XCTAssertEqual(
            record(at: fixed, snow: [21: 0.1])
                .daytimeWeather(at: fixed), .snow)

        var windy = record(at: fixed)
        var gusts = Array<Double?>(repeating: 0, count: 72)

        gusts[22] = 118
        windy.sky = DailySkyData(
            windSpeeds: Array(repeating: 0, count: 72),
            windGusts: gusts,
            moonPhases: nil
        )

        XCTAssertEqual(
            windy.daytimeWeather(at: fixed), .extremeWind)

        gusts[22] = 0
        gusts[23] = 118
        windy.sky?.windGusts = gusts

        XCTAssertEqual(
            windy.daytimeWeather(at: fixed), .clear)
    }

    func testDailySkyPhaseAndOptionalDecode() throws {
        XCTAssertEqual(CommuteRainRecord.eveningPhase(today: 0.034, tomorrow: 0.064)!, 0.06025, accuracy: 0.000001)
        XCTAssertEqual(CommuteRainRecord.eveningPhase(today: 0.98, tomorrow: 0.02)!, 0.015, accuracy: 0.000001)
        XCTAssertNil(CommuteRainRecord.eveningPhase(today: 0.5, tomorrow: 0.2))
        var json = try JSONSerialization.jsonObject(with: payload()) as! [String: Any]
        var units = json["hourly_units"] as! [String: String]
        units["wind_speed_10m"] = "km/h"; units["wind_gusts_10m"] = "km/h"
        json["hourly_units"] = units
        var hourly = json["hourly"] as! [String: Any]
        hourly["wind_speed_10m"] = Array(repeating: 10.0, count: 72)
        hourly["wind_gusts_10m"] = Array(repeating: 20.0, count: 72)
        json["hourly"] = hourly
        json["daily_units"] = ["time": "iso8601", "moon_phase": "fraction"]
        json["daily"] = ["time": ["2026-11-20", "2026-11-21", "2026-11-22"], "moon_phase": [0.034, 0.064, 0.1]]
        let data = try JSONSerialization.data(withJSONObject: json)
        let decoded = try CommuteRainDecoder.decode(data, fetchedAt: fixed)
        XCTAssertTrue(decoded.hasDailySkyCoverage(at: fixed))
        XCTAssertEqual(decoded.eveningMoonPhase(at: fixed)!, 0.06025, accuracy: 0.000001)
        XCTAssertNil(decoded.eveningMoonPhase(at: fixed.addingTimeInterval(10800)))
        XCTAssertNil(decoded.eveningMoonPhase(at: ShanghaiTime.nextMidnight(after: fixed)))
        let restored = try JSONDecoder().decode(CommuteRainRecord.self, from: JSONEncoder().encode(decoded))
        XCTAssertTrue(restored.hasDailySkyCoverage(at: fixed))
        json["daily"] = ["moon_phase": "bad"]
        let bad = try CommuteRainDecoder.decode(JSONSerialization.data(withJSONObject: json), fetchedAt: fixed)
        XCTAssertNil(bad.eveningMoonPhase(at: fixed))
        XCTAssertEqual(bad.message(at: fixed), decoded.message(at: fixed))
        XCTAssertFalse(bad.hasDailySkyCoverage(at: fixed))
        let old = try CommuteRainDecoder.decode(payload(), fetchedAt: fixed)
        XCTAssertEqual(old.daytimeWeather(at: fixed), .clear)
        XCTAssertNil(old.eveningMoonPhase(at: fixed))
        let items = URLComponents(url: CommuteRainDecoder.dailySkyURL, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(items.first { $0.name == "daily" }?.value, "moon_phase")
        XCTAssertTrue(items.first { $0.name == "hourly" }!.value!.contains("wind_gusts_10m"))
    }


    func testDailySkyRefreshEveryFifteenMinutes() async throws {
        var json = try JSONSerialization.jsonObject(
            with: payload()
        ) as! [String: Any]

        var units = json["hourly_units"] as! [String: String]
        units["wind_speed_10m"] = "km/h"
        units["wind_gusts_10m"] = "km/h"
        json["hourly_units"] = units

        var hourly = json["hourly"] as! [String: Any]
        hourly["wind_speed_10m"] = Array(repeating: 10.0, count: 72)
        hourly["wind_gusts_10m"] = Array(repeating: 20.0, count: 72)
        json["hourly"] = hourly

        json["daily_units"] = [
            "time": "iso8601",
            "moon_phase": "fraction"
        ]

        json["daily"] = [
            "time": ["2026-11-20", "2026-11-21", "2026-11-22"],
            "moon_phase": [0.034, 0.064, 0.1]
        ]

        let data = try JSONSerialization.data(withJSONObject: json)
        let session = fixture { _ in (200, data) }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)

        defer {
            session.invalidateAndCancel()
            try? FileManager.default.removeItem(at: directory)
        }

        let store = CommuteRainStore(
            directory: directory,
            session: session,
            includeDailySky: true
        )

        let first = await store.load(now: fixed)

        XCTAssertNotNil(first.record)
        XCTAssertEqual(
            first.refreshAfter,
            fixed.addingTimeInterval(900)
        )
        XCTAssertEqual(requestCount(), 1)

        _ = await store.load(now: fixed.addingTimeInterval(899))
        XCTAssertEqual(requestCount(), 1)

        let refreshed = await store.load(
            now: fixed.addingTimeInterval(900)
        )

        XCTAssertEqual(requestCount(), 2)
        XCTAssertEqual(
            refreshed.refreshAfter,
            fixed.addingTimeInterval(1800)
        )
    }

    func testDailySkyFallbackKeepsWeatherAndRetries() async throws {
        let data = try payload()
        let session = fixture { request in
            request.url!.absoluteString.contains("moon_phase") ? (400, Data()) : (200, data)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { session.invalidateAndCancel(); try? FileManager.default.removeItem(at: directory) }
        let store = CommuteRainStore(directory: directory, session: session, includeDailySky: true)
        let first = await store.load(now: fixed)
        XCTAssertEqual(first.record?.daytimeWeather(at: fixed), .clear)
        XCTAssertNil(first.record?.eveningMoonPhase(at: fixed))
        XCTAssertEqual(first.refreshAfter, fixed.addingTimeInterval(900))
        _ = await store.load(now: fixed.addingTimeInterval(60))
        XCTAssertEqual(requestCount(), 2)
    }

    func testIntensityBoundaries() {
        let cases: [(Double, CommuteRainIntensity)] = [
            (0, .none), (0.01, .light), (2.49, .light),
            (2.5, .moderate), (7.99, .moderate), (8, .heavy)
        ]
        for (amount, expected) in cases {
            XCTAssertEqual(CommuteRainIntensity(millimetres: amount), expected)
        }
    }

    func testAllMessageCombinations() {
        let levels: [CommuteRainIntensity] = [.none, .light, .moderate, .heavy]
        for morning in levels {
            for evening in levels {
                let result = CommuteRainRecord.message(morning: morning, evening: evening)
                if morning == .none && evening == .none { XCTAssertNil(result) }
                else if morning == .none { XCTAssertEqual(result, "明天下班有" + evening.label) }
                else if evening == .none { XCTAssertEqual(result, "明天上班有" + morning.label) }
                else if morning == evening { XCTAssertEqual(result, "明天上下班有" + morning.label) }
                else { XCTAssertEqual(result, "明天上班" + morning.label + "，下班" + evening.label) }
            }
        }
    }

    func testPrecedingHourWindowsAndShowers() {
        XCTAssertEqual(record(at: fixed, amounts: [33: 0.1]).message(at: fixed), "明天上班有小雨")
        XCTAssertEqual(record(at: fixed, amounts: [34: 2.5]).message(at: fixed), "明天上班有中雨")
        XCTAssertEqual(record(at: fixed, showers: [44: 8]).message(at: fixed), "明天下班有大雨")
        XCTAssertEqual(record(at: fixed, amounts: [33: 1, 34: 3, 45: 8]).message(at: fixed),
                       "明天上班中雨，下班大雨")
        XCTAssertNil(record(at: fixed, amounts: [32: 8, 35: 8, 43: 8, 46: 8]).message(at: fixed))
        XCTAssertTrue(record(at: fixed).hasCompleteCoverage(at: fixed))
        XCTAssertNil(record(at: fixed).message(at: fixed))
    }

    func testMissingFrozenSnowAndHailHideMessage() {
        XCTAssertFalse(record(at: fixed, missing: [45]).hasCompleteCoverage(at: fixed))
        XCTAssertNil(record(at: fixed, amounts: [33: 1], missing: [45]).message(at: fixed))
        XCTAssertNil(record(at: fixed, amounts: [33: 1], snow: [33: 0.1]).message(at: fixed))
        for code in [56, 57, 66, 67, 71, 73, 75, 77, 85, 86, 96, 99] {
            XCTAssertNil(record(at: fixed, amounts: [33: 1], codes: [33: code]).message(at: fixed))
        }
    }

    func testMidnightRetargetsTomorrowAndExpiryHidesMessage() {
        let late = ShanghaiTime.parseDay("2026-12-31")!.addingTimeInterval(23 * 3600)
        let saved = record(at: late, amounts: [33: 1, 57: 8])
        XCTAssertEqual(saved.message(at: late), "明天上班有小雨")
        XCTAssertEqual(saved.message(at: ShanghaiTime.nextMidnight(after: late)), "明天上班有大雨")
        XCTAssertNil(saved.message(at: late.addingTimeInterval(-1)))
        XCTAssertNil(saved.message(at: late.addingTimeInterval(3 * 3600)))
    }

    func testInvalidRecordsAreHidden() {
        let valid = record(at: fixed, amounts: [33: 1])
        XCTAssertTrue(CommuteRainDecoder.validate(valid))
        XCTAssertNil(record(at: fixed, amounts: [33: -1]).message(at: fixed))
        XCTAssertNil(record(at: fixed, amounts: [33: .infinity]).message(at: fixed))
        let wrong = CommuteRainRecord(schema: 2, source: valid.source, fetchedAt: fixed, hours: valid.hours)
        XCTAssertNil(wrong.message(at: fixed))
        let reversed = CommuteRainRecord(schema: 1, source: valid.source,
                                         fetchedAt: fixed, hours: Array(valid.hours.reversed()))
        XCTAssertFalse(CommuteRainDecoder.validate(reversed))
    }

    func testDecodeAndRequestConfiguration() throws {
        let decoded = try CommuteRainDecoder.decode(payload(), fetchedAt: fixed)
        XCTAssertEqual(decoded.message(at: fixed), "明天上班小雨，下班大雨")
        let items = URLComponents(url: CommuteRainDecoder.url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(items.first { $0.name == "timezone" }?.value, "Asia/Shanghai")
        XCTAssertEqual(items.first { $0.name == "forecast_days" }?.value, "3")
        XCTAssertEqual(items.first { $0.name == "precipitation_unit" }?.value, "mm")
        XCTAssertEqual(items.first { $0.name == "latitude" }?.value, "31.2304")
        for mutate in ["units", "duplicate", "missing", "negative", "wrongCity"] {
            var json = try JSONSerialization.jsonObject(with: payload()) as! [String: Any]
            var hourly = json["hourly"] as! [String: Any]
            if mutate == "units" {
                var units = json["hourly_units"] as! [String: String]
                units["rain"] = "inch"; json["hourly_units"] = units
            } else if mutate == "duplicate" {
                var times = hourly["time"] as! [String]
                times[34] = times[33]; hourly["time"] = times
            } else if mutate == "missing" {
                hourly["showers"] = [0.0]
            } else if mutate == "negative" {
                var rain = hourly["rain"] as! [Double]
                rain[33] = -1; hourly["rain"] = rain
            } else { json["latitude"] = 0 }
            json["hourly"] = hourly
            XCTAssertThrowsError(try CommuteRainDecoder.decode(
                JSONSerialization.data(withJSONObject: json), fetchedAt: fixed), mutate)
        }
    }

    func testConcurrentLoadsPersistAndReloadWithoutNetwork() async throws {
        let data = try payload()
        let session = fixture { _ in (200, data) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { session.invalidateAndCancel(); try? FileManager.default.removeItem(at: directory) }
        let store = CommuteRainStore(directory: directory, session: session)
        async let first = store.load(now: fixed)
        async let second = store.load(now: fixed)
        let (a, b) = await (first, second)
        XCTAssertEqual(a.record?.message(at: fixed), "明天上班小雨，下班大雨")
        XCTAssertEqual(b.record?.message(at: fixed), a.record?.message(at: fixed))
        XCTAssertEqual(requestCount(), 1)
        let reloaded = CommuteRainStore(directory: directory, session: session)
        let cached = await reloaded.load(now: fixed.addingTimeInterval(60))
        XCTAssertNotNil(cached.record)
        XCTAssertEqual(requestCount(), 1)
    }

    func testHTTPFailureIsHiddenAndThrottled() async {
        let session = fixture { _ in (503, Data()) }
        defer { session.invalidateAndCancel() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = CommuteRainStore(directory: directory, session: session)
        let first = await store.load(now: fixed)
        let second = await store.load(now: fixed.addingTimeInterval(60))
        XCTAssertNil(first.record); XCTAssertNil(second.record)
        XCTAssertEqual(first.refreshAfter, fixed.addingTimeInterval(15 * 60))
        XCTAssertEqual(requestCount(), 1)
    }

    func testIncompleteForecastRetriesAndDiskFailureKeepsMemory() async throws {
        var json = try JSONSerialization.jsonObject(with: payload()) as! [String: Any]
        var hourly = json["hourly"] as! [String: Any]
        var rain = hourly["rain"] as! [Any]
        rain[45] = NSNull(); hourly["rain"] = rain; json["hourly"] = hourly
        let data = try JSONSerialization.data(withJSONObject: json)
        let session = fixture { _ in (200, data) }
        defer { session.invalidateAndCancel() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CommuteRainStore(directory: directory, session: session)
        let first = await store.load(now: fixed)
        XCTAssertNil(first.record?.message(at: fixed))
        XCTAssertEqual(first.refreshAfter, fixed.addingTimeInterval(15 * 60))
        _ = await store.load(now: fixed.addingTimeInterval(60))
        XCTAssertEqual(requestCount(), 1)
    }

    func testWriteFailureKeepsSuccessfulForecastInMemory() async throws {
        let data = try payload()
        let session = fixture { _ in (200, data) }
        defer { session.invalidateAndCancel() }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = CommuteRainStore(directory: file, session: session)
        let first = await store.load(now: fixed)
        XCTAssertEqual(first.record?.message(at: fixed), "明天上班小雨，下班大雨")
        _ = await store.load(now: fixed.addingTimeInterval(60))
        XCTAssertEqual(requestCount(), 1)
    }
}
