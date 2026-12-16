import Foundation

enum CommuteRainCondition: Equatable, Sendable {
    case unknown
    case dry
    case rain(String)
}

enum CommuteRainIntensity: Int, Codable, Sendable {
    case none, light, moderate, heavy

    // Application hourly-amount bands, not official 24-hour rainfall categories.
    init(millimetres: Double) {
        self = millimetres <= 0 ? .none : millimetres < 2.5 ? .light : millimetres < 8 ? .moderate : .heavy
    }

    var label: String {
        switch self {
        case .none: return ""
        case .light: return "小雨"
        case .moderate: return "中雨"
        case .heavy: return "大雨"
        }
    }
}

struct CommuteRainHour: Codable, Sendable {
    let date: Date
    let rain: Double?
    let showers: Double?
    let snowfall: Double?
    let weatherCode: Int?
}

struct CommuteRainRecord: Codable, Sendable {
    let schema: Int
    let source: String
    let fetchedAt: Date
    let hours: [CommuteRainHour]
    var sky: DailySkyData? = nil

    static let source = "open-meteo-shanghai-hourly-v1"
    static let maximumAge: TimeInterval = 3 * 3600
    static let retryInterval: TimeInterval = 15 * 60

    func isUsable(at now: Date) -> Bool {
        let age = now.timeIntervalSince(fetchedAt)
        return age >= 0 && age < Self.maximumAge && CommuteRainDecoder.validate(self)
    }

    func hasCompleteCoverage(at now: Date) -> Bool {
        guard isUsable(at: now) else { return false }
        let tomorrow = ShanghaiTime.nextMidnight(after: now)
        return [8, 9, 10, 19, 20, 21].allSatisfy { hour in
            let date = tomorrow.addingTimeInterval(Double(hour) * 3600)
            guard let sample = hours.first(where: { $0.date == date }),
                  sample.weatherCode != nil else { return false }
            if hour == 8 || hour == 19 { return true }
            return sample.rain != nil && sample.showers != nil && sample.snowfall != nil
        }
    }

    func message(at now: Date) -> String? {
        if case .rain(let text) = condition(at: now) {
            return text
        }
        return nil
    }

    func condition(at now: Date) -> CommuteRainCondition {
        guard hasCompleteCoverage(at: now) else { return .unknown }
        let tomorrow = ShanghaiTime.nextMidnight(after: now)
        let byDate = Dictionary(hours.map { ($0.date, $0) }, uniquingKeysWith: { first, _ in first })
        func intensity(endingAt hour: Int) -> CommuteRainIntensity? {
            let end = tomorrow.addingTimeInterval(Double(hour) * 3600)
            guard let sample = byDate[end], let previous = byDate[end.addingTimeInterval(-3600)],
                  let rain = sample.rain, let showers = sample.showers,
                  let snow = sample.snowfall, let code = sample.weatherCode,
                  let previousCode = previous.weatherCode else { return nil }
            let amount = rain + showers
            // Weather codes describe an instant, not the preceding hour's rain
            // strength. Use both endpoints only to avoid ambiguous frozen/hail rain.
            let frozenOrHail: Set<Int> = [56, 57, 66, 67, 71, 73, 75, 77, 85, 86, 96, 99]
            if snow > 0 || frozenOrHail.contains(code) || frozenOrHail.contains(previousCode) {
                return nil
            }
            return CommuteRainIntensity(millimetres: amount)
        }
        // API timestamps label the preceding hour: 09:00 + 10:00 cover 08–10.
        guard let morningFirst = intensity(endingAt: 9), let morningLast = intensity(endingAt: 10),
              let eveningFirst = intensity(endingAt: 20), let eveningLast = intensity(endingAt: 21) else { return .unknown }
        let morning = morningFirst.rawValue > morningLast.rawValue ? morningFirst : morningLast
        let evening = eveningFirst.rawValue > eveningLast.rawValue ? eveningFirst : eveningLast
        if let text = Self.message(morning: morning, evening: evening) {
            return .rain(text)
        }
        return .dry
    }

    static func message(morning: CommuteRainIntensity, evening: CommuteRainIntensity) -> String? {
        if morning == .none && evening == .none { return nil }
        if evening == .none { return "明天上班有" + morning.label }
        if morning == .none { return "明天下班有" + evening.label }
        if morning == evening { return "明天上下班有" + morning.label }
        return "明天上班" + morning.label + "，下班" + evening.label
    }
}

// Optional fields are isolated from the original commute decoder and cache.
struct DailySkyData: Codable, Sendable {
    var windSpeeds: [Double?]?
    var windGusts: [Double?]?
    var moonPhases: [Double?]?
}

enum DailySkyWeather: String, Sendable {
    case clear, partlyCloudy, cloudy, fog
    case drizzle, rain, moderateRain, heavyRain
    case lightShowers, moderateShowers, heavyShowers
    case snow, lightSnow, moderateSnow, heavySnow, snowGrains
    case lightSnowShowers, heavySnowShowers
    case freezingDrizzle, freezingRain
    case hail, thunder, windy, extremeWind
}

extension CommuteRainRecord {
    private func todaySamples(at now: Date) -> [CommuteRainHour]? {
        guard isUsable(at: now),
              ShanghaiTime.calendar.isDate(fetchedAt, inSameDayAs: now) else { return nil }
        let samples = Array(hours[8...22])
        guard samples.allSatisfy({ $0.weatherCode != nil }),
              samples.dropFirst().allSatisfy({ $0.rain != nil && $0.showers != nil && $0.snowfall != nil })
        else { return nil }
        return samples
    }

    private func daytimeWinds(_ values: [Double?]?, precedingHour: Bool = false,
                              requireComplete: Bool = true) -> [Double]? {
        guard let values, values.count == 72 else { return nil }
        let range = (precedingHour ? 9 : 8)...22
        let selected = values[range].compactMap { $0 }.filter { $0.isFinite && $0 >= 0 }
        guard !requireComplete || selected.count == range.count else { return nil }
        return selected
    }

    func daytimeWeather(at now: Date) -> DailySkyWeather? {
        guard let samples = todaySamples(at: now) else { return nil }
        let amounts = samples.dropFirst() // precipitation timestamps end the preceding hour
        let codes = samples.dropFirst().compactMap(\.weatherCode)
        let speeds = daytimeWinds(sky?.windSpeeds, requireComplete: false) ?? []
        let gusts = daytimeWinds(sky?.windGusts, precedingHour: true, requireComplete: false) ?? []
        let maxSpeed = speeds.max() ?? 0
        let maxGust = gusts.max() ?? 0
        if maxSpeed >= 118 || maxGust >= 118 { return .extremeWind }
        if codes.contains(where: { [96, 99].contains($0) }) { return .hail }
        if codes.contains(where: { [95, 97].contains($0) }) { return .thunder }
        if codes.contains(where: { [66, 67].contains($0) }) { return .freezingRain }
        if codes.contains(where: { [56, 57].contains($0) }) { return .freezingDrizzle }

        // Snow intensity follows the existing Open-Meteo WMO codes.
        if codes.contains(86) { return .heavySnowShowers }
        if codes.contains(75) { return .heavySnow }
        if codes.contains(73) { return .moderateSnow }
        if codes.contains(85) { return .lightSnowShowers }
        if codes.contains(71) { return .lightSnow }
        if codes.contains(77) { return .snowGrains }

        // Amount-only fallback: do not invent a snowfall intensity.
        if amounts.contains(where: { ($0.snowfall ?? 0) > 0 }) { return .snow }
        if maxSpeed >= 62 || maxGust >= 75 { return .windy }
        // Reuse the commute widget's hourly rainfall thresholds.
        // Evaluate each hour independently to preserve precipitation type.
        var best: (rank: Int, specificity: Int, weather: DailySkyWeather)?

        func consider(_ weather: DailySkyWeather, rank: Int, specificity: Int) {
            if let current = best {
                if rank < current.rank ||
                    (rank == current.rank && specificity <= current.specificity) {
                    return
                }
            }
            best = (rank, specificity, weather)
        }

        for sample in amounts {
            let code = sample.weatherCode ?? -1
            let amount = (sample.rain ?? 0) + (sample.showers ?? 0)
            let measured = CommuteRainIntensity(millimetres: amount)

            if [51, 53, 55].contains(code),
               measured.rawValue <= CommuteRainIntensity.light.rawValue {
                consider(.drizzle, rank: 1, specificity: 1)
                continue
            }

            let info: (level: CommuteRainIntensity, shower: Bool)

            switch code {
            case 61: info = (.light, false)
            case 63: info = (.moderate, false)
            case 65: info = (.heavy, false)
            case 80: info = (.light, true)
            case 81: info = (.moderate, true)
            case 82: info = (.heavy, true)
            default: info = (.none, false)
            }

            let level = max(measured.rawValue, info.level.rawValue)
            guard level > 0 else { continue }

            let weather: DailySkyWeather
            switch level {
            case 1:
                weather = info.shower ? .lightShowers : .rain
            case 2:
                weather = info.shower ? .moderateShowers : .moderateRain
            default:
                weather = info.shower ? .heavyShowers : .heavyRain
            }

            let specificity = info.shower ? 2 : (info.level == .none ? 0 : 1)
            consider(weather, rank: level + 1, specificity: specificity)
        }

        if let best = best { return best.weather }
        // Clouds and fog are instantaneous, unlike precipitation codes.
        let daytime = samples.dropLast().compactMap(\.weatherCode)
        if daytime.filter({ [45, 48].contains($0) }).count >= 7 { return .fog }
        if daytime.filter({ $0 == 0 || $0 == 1 }).count >= 8 { return .clear }
        if daytime.filter({ $0 == 3 }).count >= 8 { return .cloudy }
        return .partlyCloudy
    }

    static func eveningPhase(today: Double, tomorrow: Double) -> Double? {
        guard today.isFinite, tomorrow.isFinite, (0...1).contains(today), (0...1).contains(tomorrow) else { return nil }
        let delta = (tomorrow - today + 1).truncatingRemainder(dividingBy: 1)
        // A daily lunar phase advances slowly; reject reversed/corrupt samples.
        guard delta <= 0.1 else { return nil }
        return (today + delta * 21.0 / 24.0).truncatingRemainder(dividingBy: 1)
    }

    func eveningMoonPhase(at now: Date) -> Double? {
        guard isUsable(at: now), ShanghaiTime.calendar.isDate(fetchedAt, inSameDayAs: now),
              let phases = sky?.moonPhases, phases.count == 3,
              let today = phases[0], let tomorrow = phases[1] else { return nil }
        return Self.eveningPhase(today: today, tomorrow: tomorrow)
    }

    func hasDailySkyCoverage(at now: Date) -> Bool {
        daytimeWeather(at: now) != nil && eveningMoonPhase(at: now) != nil &&
            daytimeWinds(sky?.windSpeeds) != nil && daytimeWinds(sky?.windGusts, precedingHour: true) != nil
    }
}

enum CommuteRainDecoder {
    private struct Response: Decodable {
        let latitude: Double
        let longitude: Double
        let timezone: String
        let hourly_units: [String: String]
        let hourly: Hourly
    }

    private struct Hourly: Decodable {
        let time: [String]
        let rain: [Double?]
        let showers: [Double?]
        let snowfall: [Double?]
        let weather_code: [Int?]
    }

    static var url: URL {
        var url = URLComponents()
        url.scheme = "https"; url.host = "api.open-meteo.com"; url.path = "/v1/forecast"
        url.queryItems = [URLQueryItem(name: "latitude", value: "31.2304"),
            URLQueryItem(name: "longitude", value: "121.4737"),
            URLQueryItem(name: "hourly", value: "rain,showers,snowfall,weather_code"),
            URLQueryItem(name: "timezone", value: "Asia/Shanghai"),
            URLQueryItem(name: "precipitation_unit", value: "mm"),
            URLQueryItem(name: "forecast_days", value: "3")]
        return url.url!
    }

    static var dailySkyURL: URL {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        parts.queryItems = parts.queryItems!.map { item in
            item.name == "hourly" ? URLQueryItem(name: "hourly", value: "rain,showers,snowfall,weather_code,wind_speed_10m,wind_gusts_10m") : item
        } + [URLQueryItem(name: "daily", value: "moon_phase"),
             URLQueryItem(name: "wind_speed_unit", value: "kmh")]
        return parts.url!
    }

    private struct ExtraWindResponse: Decodable {
        struct Hourly: Decodable {
            let wind_speed_10m: [Double?]?
            let wind_gusts_10m: [Double?]?
        }
        let hourly_units: [String: String]
        let hourly: Hourly
    }

    private struct ExtraMoonResponse: Decodable {
        struct Daily: Decodable {
            let time: [String]
            let moon_phase: [Double?]
        }
        let daily_units: [String: String]
        let daily: Daily
    }

    private static func extraSky(_ data: Data, fetchedAt: Date) -> DailySkyData? {
        let wind = try? JSONDecoder().decode(ExtraWindResponse.self, from: data)
        func validWind(_ values: [Double?]?, unit: String?) -> [Double?]? {
            guard unit == "km/h", let values, values.count == 72,
                  values.allSatisfy({ $0 == nil || ($0!.isFinite && $0! >= 0) }) else { return nil }
            return values
        }
        var sky = DailySkyData(
            windSpeeds: validWind(wind?.hourly.wind_speed_10m, unit: wind?.hourly_units["wind_speed_10m"]),
            windGusts: validWind(wind?.hourly.wind_gusts_10m, unit: wind?.hourly_units["wind_gusts_10m"]),
            moonPhases: nil)
        if let moon = try? JSONDecoder().decode(ExtraMoonResponse.self, from: data),
           moon.daily_units["moon_phase"] == "fraction", moon.daily_units["time"] == "iso8601",
           moon.daily.time.count == 3, moon.daily.moon_phase.count == 3 {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = ShanghaiTime.calendar; formatter.timeZone = ShanghaiTime.zone
            formatter.dateFormat = "yyyy-MM-dd"
            let start = ShanghaiTime.calendar.startOfDay(for: fetchedAt)
            let expected = (0..<3).map { formatter.string(from: start.addingTimeInterval(Double($0) * 86400)) }
            if moon.daily.time == expected,
               moon.daily.moon_phase.allSatisfy({ $0 == nil || ($0!.isFinite && (0...1).contains($0!)) }) {
                sky.moonPhases = moon.daily.moon_phase
            }
        }
        return sky.windSpeeds == nil && sky.windGusts == nil && sky.moonPhases == nil ? nil : sky
    }

    static func decode(_ data: Data, fetchedAt: Date) throws -> CommuteRainRecord {
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard response.timezone == "Asia/Shanghai",
              abs(response.latitude - 31.2304) < 0.5, abs(response.longitude - 121.4737) < 0.5 else {
            throw WeatherError.invalidResponse
        }
        let units = response.hourly_units
        guard units["time"] == "iso8601", units["rain"] == "mm", units["showers"] == "mm",
              units["snowfall"] == "cm", units["weather_code"] == "wmo code" else { throw WeatherError.invalidUnits }
        let hourly = response.hourly
        guard hourly.time.count == 72, hourly.rain.count == 72, hourly.showers.count == 72,
              hourly.snowfall.count == 72, hourly.weather_code.count == 72 else { throw WeatherError.invalidResponse }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = ShanghaiTime.calendar; formatter.timeZone = ShanghaiTime.zone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm"; formatter.isLenient = false
        let hours = try hourly.time.enumerated().map { index, text -> CommuteRainHour in
            guard let date = formatter.date(from: text), formatter.string(from: date) == text else {
                throw WeatherError.invalidDates
            }
            return CommuteRainHour(date: date, rain: hourly.rain[index], showers: hourly.showers[index],
                snowfall: hourly.snowfall[index], weatherCode: hourly.weather_code[index])
        }
        var record = CommuteRainRecord(schema: 1, source: CommuteRainRecord.source, fetchedAt: fetchedAt, hours: hours)
        record.sky = extraSky(data, fetchedAt: fetchedAt)
        guard validate(record) else { throw WeatherError.invalidResponse }
        return record
    }

    static func validate(_ record: CommuteRainRecord) -> Bool {
        guard record.schema == 1, record.source == CommuteRainRecord.source, record.hours.count == 72 else { return false }
        let start = ShanghaiTime.calendar.startOfDay(for: record.fetchedAt)
        let codes: Set<Int> = [0, 1, 2, 3, 45, 48, 51, 53, 55, 56, 57, 61, 63, 65, 66, 67,
                               71, 73, 75, 77, 80, 81, 82, 85, 86, 95, 96, 97, 99]
        return record.hours.enumerated().allSatisfy { index, sample in
            sample.date == start.addingTimeInterval(Double(index) * 3600)
                && [sample.rain, sample.showers, sample.snowfall].allSatisfy { value in
                    value == nil || (value!.isFinite && value! >= 0)
                } && (sample.weatherCode == nil || codes.contains(sample.weatherCode!))
        }
    }
}

struct CommuteRainUpdate: Sendable {
    let record: CommuteRainRecord?
    let refreshAfter: Date
}

actor CommuteRainStore {
    static let shared = CommuteRainStore()
    static let dailySky = CommuteRainStore(includeDailySky: true)
    private let includeDailySky: Bool

    private var refreshInterval: TimeInterval {
        includeDailySky ? 15 * 60 : CommuteRainRecord.maximumAge
    }
    private let directory: URL
    private let session: URLSession
    private var record: CommuteRainRecord?
    private var inFlight: Task<CommuteRainRecord, Error>?
    private var retryAfter: Date?

    init(directory: URL? = nil, session: URLSession? = nil, includeDailySky: Bool = false) {
        self.includeDailySky = includeDailySky
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(includeDailySky ? "ShanghaiTemperature/DailySky-v1" : "ShanghaiTemperature/CommuteRain-v1", isDirectory: true)
        if let session { self.session = session } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 12; config.timeoutIntervalForResource = 18
            config.waitsForConnectivity = false; config.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: config)
        }
    }

    private var file: URL { directory.appendingPathComponent("shanghai.json") }

    private func cached() -> CommuteRainRecord? {
        if let record { return record }
        guard let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode(CommuteRainRecord.self, from: data),
              CommuteRainDecoder.validate(saved) else { return nil }
        record = saved
        return saved
    }

    private func complete(_ saved: CommuteRainRecord, at now: Date) -> Bool {
        saved.hasCompleteCoverage(at: now) && (!includeDailySky || saved.hasDailySkyCoverage(at: now))
    }

    private func update(_ saved: CommuteRainRecord?, now: Date, retry: Date? = nil) -> CommuteRainUpdate {
        let usable = saved.flatMap { $0.isUsable(at: now) ? $0 : nil }
        let due: Date
        if let retry {
            due = retry
        } else if let usable, complete(usable, at: now) {
            due = usable.fetchedAt.addingTimeInterval(refreshInterval)
        } else {
            due = now.addingTimeInterval(CommuteRainRecord.retryInterval)
        }
        return CommuteRainUpdate(record: usable,
            refreshAfter: max(now.addingTimeInterval(60), min(due, ShanghaiTime.nextMidnight(after: now))))
    }

    func load(now: Date = Date()) async -> CommuteRainUpdate {
        let saved = cached()
        if let saved, complete(saved, at: now),
           now.timeIntervalSince(saved.fetchedAt) < refreshInterval,
           ShanghaiTime.calendar.isDate(saved.fetchedAt, inSameDayAs: now) {
            return update(saved, now: now)
        }
        if let retryAfter, retryAfter > now { return update(saved, now: now, retry: retryAfter) }
        let task: Task<CommuteRainRecord, Error>
        if let inFlight { task = inFlight } else {
            let session = self.session
            let extended = includeDailySky
            task = Task {
                func request(_ url: URL) async throws -> CommuteRainRecord {
                    var req = URLRequest(url: url)
                    req.timeoutInterval = 12
                    let (data, response) = try await session.data(for: req)
                    guard let http = response as? HTTPURLResponse else { throw WeatherError.invalidResponse }
                    guard (200..<300).contains(http.statusCode) else { throw WeatherError.httpStatus(http.statusCode) }
                    guard data.count <= 2_000_000 else { throw WeatherError.invalidResponse }
                    return try CommuteRainDecoder.decode(data, fetchedAt: now)
                }
                guard extended else { return try await request(CommuteRainDecoder.url) }
                do {
                    return try await request(CommuteRainDecoder.dailySkyURL)
                } catch WeatherError.httpStatus(let status) where status == 400 || status == 422 {
                    return try await request(CommuteRainDecoder.url)
                }
            }
            inFlight = task
        }
        do {
            let fetched = try await task.value
            inFlight = nil
            retryAfter = complete(fetched, at: now)
                ? nil : now.addingTimeInterval(CommuteRainRecord.retryInterval)
            record = fetched
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try JSONEncoder().encode(fetched).write(to: file, options: .atomic)
            } catch { /* A successful forecast remains usable in memory. */ }
            return update(fetched, now: now, retry: retryAfter)
        } catch {
            inFlight = nil; retryAfter = now.addingTimeInterval(CommuteRainRecord.retryInterval)
            NSLog("Shanghai commute rain refresh failed: %@", String(describing: error))
            return update(saved, now: now, retry: retryAfter)
        }
    }
}
