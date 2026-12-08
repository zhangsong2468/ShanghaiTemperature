import Foundation
import os

/// Application-defined sunlight intensity level (0-29), not an official scale.
struct SunlightLevel: Equatable, Sendable {
    static let maximum = 29
    let value: Int

    init(value: Int) { self.value = min(Self.maximum, max(0, value)) }

    init(radiation: Double, isDay: Bool) {
        self.init(value: Self.level(radiation: radiation, isDay: isDay))
    }

    static func level(radiation: Double, isDay: Bool) -> Int {
        guard isDay, radiation.isFinite else { return 0 }
        return min(maximum, max(1, Int(max(0, radiation) / 35) + 1))
    }

    var title: String {
        switch value {
        case 0: return "夜间"
        case 1: return "天光初现"
        case 2: return "阳光极微"
        case 3: return "阳光微弱"
        case 4: return "阳光很弱"
        case 5: return "阳光偏弱"
        case 6: return "阳光渐显"
        case 7: return "阳光柔和"
        case 8: return "阳光温和"
        case 9: return "阳光较柔"
        case 10: return "阳光适中"
        case 11: return "阳光尚可"
        case 12: return "阳光明朗"
        case 13: return "阳光渐强"
        case 14: return "阳光较亮"
        case 15: return "阳光充足"
        case 16: return "阳光偏强"
        case 17: return "阳光较强"
        case 18: return "阳光明亮"
        case 19: return "阳光强劲"
        case 20: return "阳光很强"
        case 21: return "阳光耀眼"
        case 22: return "阳光炽亮"
        case 23: return "阳光强烈"
        case 24: return "阳光炽烈"
        case 25: return "阳光灼亮"
        case 26: return "阳光极强"
        case 27: return "阳光灼烈"
        case 28: return "阳光极烈"
        default: return "阳光盛极"
        }
    }

    var display: String { "\(title) · \(value)级" }
}

struct SunlightSample: Codable, Equatable, Sendable {
    let time: Date
    let radiation: Double
    let isDay: Bool
}

struct SunlightRecord: Codable, Sendable {
    static let refreshInterval: TimeInterval = 15 * 60
    static let maximumCacheAge: TimeInterval = 6 * 60 * 60
    let version: Int
    let fetchedAt: Date
    let samples: [SunlightSample]

    init(fetchedAt: Date, samples: [SunlightSample]) {
        version = 1; self.fetchedAt = fetchedAt; self.samples = samples
    }

    func isFresh(at now: Date) -> Bool {
        let age = now.timeIntervalSince(fetchedAt)
        return age >= 0 && age < Self.refreshInterval
    }

    func level(at date: Date) -> SunlightLevel? {
        guard let sample = samples.last(where: { $0.time <= date }) else { return nil }
        return SunlightLevel(radiation: sample.radiation, isDay: sample.isDay)
    }

    static func validateCached(_ record: SunlightRecord) -> Bool {
        guard record.version == 1, !record.samples.isEmpty else { return false }
        var previous: Date?
        for sample in record.samples {
            guard sample.radiation.isFinite, sample.radiation >= 0 else { return false }
            if let previous, sample.time <= previous { return false }
            previous = sample.time
        }
        return true
    }
}

enum SunlightError: Error, Equatable { case invalidResponse, invalidUnits, invalidSamples }

enum SunlightDecoder {
    static var url: URL {
        var parts = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        parts.queryItems = [
            URLQueryItem(name: "latitude", value: "31.27116"),
            URLQueryItem(name: "longitude", value: "121.55588"),
            URLQueryItem(name: "minutely_15", value: "shortwave_radiation,is_day"),
            URLQueryItem(name: "timezone", value: "Asia/Shanghai"),
            URLQueryItem(name: "forecast_days", value: "2"),
            URLQueryItem(name: "cell_selection", value: "land"),
        ]
        return parts.url!
    }

    private struct Response: Decodable {
        struct Minutely15: Decodable {
            let time: [String]
            let shortwave_radiation: [Double?]
            let is_day: [Double?]
        }
        let timezone: String
        let minutely_15_units: [String: String]
        let minutely_15: Minutely15
    }

    static func decode(_ data: Data, fetchedAt: Date) throws -> SunlightRecord {
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard response.timezone == "Asia/Shanghai" else { throw SunlightError.invalidResponse }
        guard response.minutely_15_units["shortwave_radiation"] == "W/m²" else {
            throw SunlightError.invalidUnits
        }
        let values = response.minutely_15
        guard !values.time.isEmpty, values.time.count == values.shortwave_radiation.count,
              values.time.count == values.is_day.count else { throw SunlightError.invalidSamples }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = ShanghaiTime.zone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm"
        var samples: [SunlightSample] = []
        for index in values.time.indices {
            guard let time = formatter.date(from: values.time[index]),
                  let radiation = values.shortwave_radiation[index], radiation.isFinite, radiation >= 0,
                  let flag = values.is_day[index], flag == 0 || flag == 1 else { continue }
            guard (samples.last?.time ?? .distantPast) < time else { throw SunlightError.invalidSamples }
            samples.append(SunlightSample(time: time, radiation: radiation, isDay: flag == 1))
        }
        guard !samples.isEmpty else { throw SunlightError.invalidSamples }
        return SunlightRecord(fetchedAt: fetchedAt, samples: samples)
    }
}

struct SunlightUpdate: Sendable { let record: SunlightRecord?; let refreshAfter: Date }

actor SunlightStore {
    static let shared = SunlightStore()
    private static let logger = Logger(subsystem: "com.songa.ShanghaiTemperature", category: "Sunlight")
    private let session: URLSession
    private let cacheURL: URL?
    private var record: SunlightRecord?
    private var nextAttempt = Date.distantPast

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        session = URLSession(configuration: configuration)
        cacheURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("ShanghaiTemperature/sunlight-v1.json")
        if let cacheURL, let data = try? Data(contentsOf: cacheURL),
           let saved = try? JSONDecoder().decode(SunlightRecord.self, from: data),
           SunlightRecord.validateCached(saved) { record = saved }
    }

    func refresh(now: Date = Date()) async -> SunlightUpdate {
        if let record, record.isFresh(at: now) {
            return SunlightUpdate(record: usable(record, at: now),
                refreshAfter: record.fetchedAt.addingTimeInterval(SunlightRecord.refreshInterval))
        }
        if now < nextAttempt { return SunlightUpdate(record: usable(record, at: now), refreshAfter: nextAttempt) }
        do {
            let (data, response) = try await session.data(from: SunlightDecoder.url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  data.count <= 1_000_000 else { throw SunlightError.invalidResponse }
            let fetched = try SunlightDecoder.decode(data, fetchedAt: now)
            record = fetched; persist(fetched)
            nextAttempt = now.addingTimeInterval(SunlightRecord.refreshInterval)
            return SunlightUpdate(record: fetched, refreshAfter: nextAttempt)
        } catch {
            Self.logger.error("Sunlight request failed: \(String(describing: error), privacy: .public)")
            nextAttempt = now.addingTimeInterval(30 * 60)
            return SunlightUpdate(record: usable(record, at: now), refreshAfter: nextAttempt)
        }
    }

    private func usable(_ record: SunlightRecord?, at now: Date) -> SunlightRecord? {
        guard let record, (0...SunlightRecord.maximumCacheAge).contains(now.timeIntervalSince(record.fetchedAt)) else { return nil }
        return record
    }

    private func persist(_ record: SunlightRecord) {
        guard let cacheURL else { return }
        do {
            try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(record).write(to: cacheURL, options: .atomic)
        } catch { Self.logger.error("Sunlight cache write failed: \(String(describing: error), privacy: .public)") }
    }
}
