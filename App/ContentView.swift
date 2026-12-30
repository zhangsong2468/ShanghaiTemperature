import SwiftUI
import WidgetKit
import AppKit
import Combine

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var playback = AircraftPlaybackModel()
    @State private var expanded = false
    @State private var systemSleeping = false
    @StateObject private var mapWindow = AircraftMapWindowReference()
    @State private var tideSnapshot: YangpuTideSnapshot?
    @State private var sunlight: SunlightRecord?
    @State private var dailySky: CommuteRainRecord?
    @StateObject private var natureRotation = NatureRotation.shared
    @State private var thermalDisplay: ThermalMapDisplay?
    @State private var thermalFetchedAt: Date?
    @State private var thermalRenderID = UUID()
    @State private var thermalImage: CGImage?
    @State private var lastPreparedBatchID: UUID?
    @State private var requestStatus: AircraftRequestStatus?
    @State private var initializationCompletionExpired = false
    @State private var loadingThermal = false
    @State private var loadingAircraft = false
    @State private var nextThermal = Date.distantPast
    @State private var nextAircraft = Date.distantPast
    @State private var useLocalThermal = false
    @State private var pauseAircraft = false
    @State private var settingsReady = false
    @State private var savingSetting = false
    @State private var settingError: String?

    private let mapSize = AircraftBounds.appCanvas

    private var aircraftInitializationComplete: Bool {
        requestStatus?.isInitializationComplete == true
    }

    private var thermalMap: some View {
        Group {
            if let thermalImage {
                Image(decorative: thermalImage, scale: mapWindow.backingScale)
                    .resizable()
                    .interpolation(.high)
                    .accessibilityLabel("江浙沪体感温度地图")
            } else {
                Text(thermalDisplay?.message ?? "等待地图数据更新")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 276, height: 314)
    }

    var body: some View {
        VStack(spacing: 0) {
            thermalMap
                .overlay {
                    AircraftPlaybackImage(model: playback)
                        .frame(width: mapSize.width, height: mapSize.height)
                        .allowsHitTesting(false)
                }

            AircraftPlaybackControls(model: playback, expanded: $expanded)

            if expanded {
                configuration
            }
        }
        .frame(width: 276)
        .background(NaturePanelAppearance.background)
        .environment(\.colorScheme, .light)
        .background(AircraftMapWindowReader(reference: mapWindow))
        .task {
            let settings = await AircraftSettingsIO.shared.settings()
            useLocalThermal = settings.0 == .local
            pauseAircraft = settings.1
            settingsReady = true
        }
        .task(id: "\(thermalRenderID)-\(mapWindow.backingScale)") {
            await renderThermalMap()
        }
        .task(id: expanded) {
            guard expanded else { return }
            while !Task.isCancelled {
                requestStatus = await AircraftStore.shared.requestStatus()
                do { try await Task.sleep(nanoseconds: 30_000_000_000) }
                catch { break }
            }
        }
        .task(id: aircraftInitializationComplete) {
            initializationCompletionExpired = false
            guard aircraftInitializationComplete else { return }
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            initializationCompletionExpired = true
        }
        .task {
            playback.presentationActive = mapWindow.presentable && !systemSleeping
            await playback.refreshHistory()
        }
        .task(id: "\(useLocalThermal)-\(systemSleeping)-\(settingsReady)") {
            guard !systemSleeping, settingsReady else { return }
            while !Task.isCancelled {
                await refreshThermalIfNeeded()
                guard await waitForRefresh(until: nextThermal) else { break }
            }
        }
        .task(id: "\(pauseAircraft)-\(systemSleeping)-\(settingsReady)") {
            guard !systemSleeping, settingsReady else { return }
            while !Task.isCancelled {
                await refreshAircraftIfNeeded()
                guard await waitForRefresh(until: nextAircraft) else { break }
            }
        }
        .task(id: systemSleeping) {
            guard !systemSleeping else { return }
            while !Task.isCancelled {
                let update = await YangpuTideStore.shared.refresh()
                guard !Task.isCancelled else { break }
                tideSnapshot = update.snapshot
                guard await waitForRefresh(until: update.refreshAfter) else { break }
            }
        }
        .task(id: "\(systemSleeping)-sunlight") {
            guard !systemSleeping else { return }
            while !Task.isCancelled {
                let update = await SunlightStore.shared.refresh()
                guard !Task.isCancelled else { break }
                sunlight = update.record
                guard await waitForRefresh(until: update.refreshAfter) else { break }
            }
        }
        .task(id: "\(systemSleeping)-dailySky") {
            guard !systemSleeping else { return }
            while !Task.isCancelled {
                let update = await CommuteRainStore.dailySky.load()
                guard !Task.isCancelled else { break }
                dailySky = update.record
                guard await waitForRefresh(until: update.refreshAfter) else { break }
            }
        }
        .onChange(of: mapWindow.presentable) { _, visible in
            playback.presentationActive = visible && !systemSleeping
            if playback.presentationActive {
                Task { await playback.refreshHistory() }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // Losing keyboard focus does not hide the map window.
            // The visibility monitor controls playback suspension.
            if phase == .active {
                Task { await playback.refreshHistory() }
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(
            for: NSWorkspace.willSleepNotification)) { _ in
                systemSleeping = true
                playback.presentationActive = false
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(
            for: NSWorkspace.didWakeNotification)) { _ in
                systemSleeping = false
                mapWindow.refreshVisibility()
                playback.presentationActive = mapWindow.presentable
        }
        .onDisappear {
            playback.presentationActive = false
            playback.stop()
        }
    }

    private var configuration: some View {
        VStack(alignment: .leading, spacing: 7) {
            Divider()
            HStack(spacing: 7) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 24, height: 24)
                Text("上海温度")
                Spacer()
                Text(Bundle.main.object(
                    forInfoDictionaryKey: "CFBundleShortVersionString"
                ) as? String ?? "未知")
                .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 5) {
                if !pauseAircraft {
                    HStack {
                        Text("航班信息")
                        Spacer()
                        Text(requestStatus?.intervalText ?? "10 min（600 s）")
                    }
                }
                if !aircraftInitializationComplete || !initializationCompletionExpired {
                    Text(requestStatus?.initializationText ?? "正在读取共享状态")
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("下次允许查询：" + (requestStatus?.nextRequestText ?? "读取共享状态"))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(.secondary)

            Toggle("暂停飞机更新", isOn: Binding(
                get: { pauseAircraft },
                set: { paused in
                    Task {
                        savingSetting = true
                        defer { savingSetting = false }
                        do {
                            try await AircraftSettingsIO.shared.savePause(paused)
                            pauseAircraft = paused
                            settingError = nil
                            nextAircraft = .distantPast
                            WidgetCenter.shared.reloadTimelines(
                                ofKind: "ShanghaiTemperature.RegionalThermalMap")
                        } catch {
                            settingError = "飞机更新设置未保存，请稍后重试。"
                        }
                    }
                }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(!settingsReady || savingSetting)

            Toggle("本地计算地图体感", isOn: Binding(
                get: { useLocalThermal },
                set: { enabled in
                    Task {
                        savingSetting = true
                        defer { savingSetting = false }
                        do {
                            try await AircraftSettingsIO.shared.saveThermal(enabled ? .local : .network)
                            useLocalThermal = enabled
                            settingError = nil
                            nextThermal = .distantPast
                            WidgetCenter.shared.reloadTimelines(
                                ofKind: "ShanghaiTemperature.RegionalThermalMap")
                        } catch {
                            settingError = "体感设置未保存，请稍后重试。"
                        }
                    }
                }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(!settingsReady || savingSetting)

            if let settingError {
                Text(settingError).foregroundStyle(.secondary)
            }
            TimelineView(.everyMinute) { context in
                let now = Date()
                VStack(alignment: .leading, spacing: 7) {
                    if let line = tideSnapshot?.line(at: context.date) {
                        Text(line)
                            .lineLimit(1)
                            .accessibilityHint("黄浦公园站潮位参考")
                    }
                    Text(TraditionalTime.label(at: context.date))
                        .accessibilityLabel("传统时辰，\(TraditionalTime.label(at: context.date))")
                    if let level = sunlight?.level(at: now) {
                        Text(level.display)
                            .accessibilityLabel("阳光强度，\(level.display)")
                            .help("应用自定义阳光等级，非气象标准")
                    }
                    NatureSpeciesLine(rotation: natureRotation, date: context.date)
                    ShanghaiBuildingLine()
                    HStack(alignment: .center, spacing: 6) {
                        if let dailySky {
                            DailySkyIcons(weather: dailySky.daytimeWeather(at: now),
                                phase: dailySky.eveningMoonPhase(at: now))
                        } else {
                            Spacer(minLength: 0)
                        }
                        Spacer(minLength: 0)
                        EarthSunGlyph(date: context.date)
                    }
                    HStack(spacing: 5) {
                        Text("数据来源")
                        Link("Open-Meteo", destination: URL(string: "https://open-meteo.com/")!)
                            .help("CC BY 4.0")
                        Text("·")
                        Link("OpenSky", destination: URL(string: "https://opensky-network.org/")!)
                    }
                }
            }
        }
        .font(.system(size: 10))
        .padding(.horizontal, 18)
        .padding(.bottom, 12)
    }

    @MainActor
    private func refreshThermalIfNeeded() async {
        guard !loadingThermal,
              !systemSleeping,
              Date() >= nextThermal else { return }
        loadingThermal = true
        defer { loadingThermal = false }
        let result = await RegionalThermalStore.shared.load()
        guard !Task.isCancelled else { return }
        let display = result.projected(at: Date())
        let fetchedAt = result.record?.fetchedAt
        if thermalDisplay == nil || thermalFetchedAt != fetchedAt
            || thermalDisplay?.snapshot?.source != display.snapshot?.source
            || thermalDisplay?.snapshot?.date != display.snapshot?.date
            || (display.snapshot == nil && thermalDisplay?.message != display.message) {
            thermalDisplay = display
            thermalFetchedAt = fetchedAt
            thermalRenderID = UUID()
        }
        nextThermal = max(Date().addingTimeInterval(30), result.refreshAfter)
    }

    @MainActor
    private func refreshAircraftIfNeeded() async {
        guard !loadingAircraft,
              !systemSleeping,
              Date() >= nextAircraft,
              let bounds = AircraftBounds.viewport(canvas: mapSize) else { return }
        loadingAircraft = true
        defer { loadingAircraft = false }
        let result = await AircraftStore.shared.load(bounds: bounds)
        guard !Task.isCancelled else { return }
        // A new batch can be published by WidgetKit while the app is idle.
        // Poll the shared state every 30 seconds without waiting for HTTP eligibility.
        nextAircraft = Date().addingTimeInterval(30)
        if !pauseAircraft, let id = result.record?.batchID, id != lastPreparedBatchID {
            _ = await AircraftOverlayStore.shared.load(bounds: bounds, preparedUpdate: result)
            guard !Task.isCancelled else { return }
            lastPreparedBatchID = id
        }
        if expanded { requestStatus = await AircraftStore.shared.requestStatus() }
        await playback.refreshHistory()
    }

    private func waitForRefresh(until date: Date) async -> Bool {
        let delay = min(3600, max(30, date.timeIntervalSinceNow))
        do {
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            return !Task.isCancelled
        } catch {
            return false
        }
    }

    @MainActor
    private func renderThermalMap() async {
        guard let display = thermalDisplay else { return }
        let scale = mapWindow.backingScale
        let prepared = await Task.detached(priority: .userInitiated) {
            ThermalMapPrepared.prepare(display)
        }.value
        guard !Task.isCancelled else { return }
        let view = ThermalMapView(display: display, appPresentation: true,
            preparedCanvasSize: mapSize, prepared: prepared)
            .frame(width: 276, height: 314)
            .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: view)
        renderer.proposedSize = ProposedViewSize(width: 276, height: 314)
        renderer.scale = scale
        if let image = renderer.cgImage {
            thermalImage = image
        }
    }

}




// MARK: - Earth / subsolar point / Yangpu heritage site

private struct EarthSunGlyph: View {
    let date: Date

    private let yangpuLatitude = EarthSolarPosition.yangpuLatitude
    private let yangpuLongitude = EarthSolarPosition.yangpuLongitude

    var body: some View {
        let solar = EarthSolarPosition(at: date)

        Canvas { context, size in
            let center = CGPoint(
                x: size.width / 2,
                y: size.height / 2
            )
            let radius = min(size.width, size.height) * 0.455

            let rect = CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            )

            let globe = Path(ellipseIn: rect)

            context.fill(globe, with: .color(
                Color(red: 0.92, green: 0.93, blue: 0.94)
            ))

            var clipped = context
            clipped.clip(to: globe)

            EarthLandGeometry.draw(
                in: &clipped,
                center: center,
                radius: radius,
                rotation: solar.rotation
            )

            let sun = EarthLandGeometry.project(
                latitude: solar.latitude,
                longitude: solar.longitude,
                rotation: solar.rotation,
                center: center,
                radius: radius
            )

            let yangpu = EarthLandGeometry.project(
                latitude: yangpuLatitude,
                longitude: yangpuLongitude,
                rotation: solar.rotation,
                center: center,
                radius: radius
            )

            let darkGray = Color(
                red: 0.28, green: 0.30, blue: 0.33
            )

            let yellow = Color(
                red: 0.89, green: 0.67, blue: 0.25
            )

            let sunColor = sun.depth >= 0 ? yellow : darkGray


            drawDot(
                in: &clipped,
                point: sun.point,
                radius: 1.65,
                color: sunColor
            )

            var rays = Path()

            for index in 0..<4 {
                let angle = Double(index) * Double.pi / 2
                let dx = CGFloat(cos(angle))
                let dy = CGFloat(sin(angle))

                rays.move(to: CGPoint(
                    x: sun.point.x + dx * 2.1,
                    y: sun.point.y + dy * 2.1
                ))

                rays.addLine(to: CGPoint(
                    x: sun.point.x + dx * 2.85,
                    y: sun.point.y + dy * 2.85
                ))
            }

            clipped.stroke(
                rays,
                with: .color(sunColor),
                lineWidth: 0.65
            )

            drawDot(
                in: &clipped,
                point: yangpu.point,
                radius: 1.40,
                color: darkGray
            )

            context.stroke(
                globe,
                with: .color(
                    Color(red: 0.66, green: 0.69, blue: 0.72)
                ),
                lineWidth: 0.65
            )
        }
        .frame(width: 36, height: 36)
        .help(solar.tooltip)
        .accessibilityLabel(solar.tooltip)
    }

    private func drawDot(
        in context: inout GraphicsContext,
        point: CGPoint,
        radius: CGFloat,
        color: Color
    ) {
        let rect = CGRect(
            x: point.x - radius,
            y: point.y - radius,
            width: radius * 2,
            height: radius * 2
        )

        let disk = Path(ellipseIn: rect)

        context.fill(disk, with: .color(color))
        context.stroke(
            disk,
            with: .color(Color.white.opacity(0.7)),
            lineWidth: 0.35
        )
    }
}

private enum EarthLandGeometry {
    struct Projection {
        let point: CGPoint
        let depth: Double
    }

    private struct Vector {
        let x: Double
        let y: Double
        let z: Double
    }


    private static let rings: [[[Double]]] = loadRings()

    static func project(
        latitude: Double,
        longitude: Double,
        rotation: Double,
        center: CGPoint,
        radius: CGFloat
    ) -> Projection {
        let v = vector(
            latitude: latitude,
            longitude: longitude,
            rotation: rotation
        )

        return Projection(
            point: screen(v, center, radius),
            depth: v.z
        )
    }

    private static func vector(
        latitude: Double,
        longitude: Double,
        rotation: Double
    ) -> Vector {
        let lat = latitude * Double.pi / 180
        let lon = (longitude + rotation)
            * Double.pi / 180

        return Vector(
            x: cos(lat) * sin(lon),
            y: sin(lat),
            z: cos(lat) * cos(lon)
        )
    }

    private static func screen(
        _ v: Vector,
        _ center: CGPoint,
        _ radius: CGFloat
    ) -> CGPoint {
        CGPoint(
            x: center.x + CGFloat(v.x) * radius,
            y: center.y - CGFloat(v.y) * radius
        )
    }

    private static func horizon(
        _ a: Vector,
        _ b: Vector
    ) -> Vector {
        let denominator = a.z - b.z
        let t = abs(denominator) < 1e-12
            ? 0.5 : a.z / denominator

        let x = a.x + (b.x - a.x) * t
        let y = a.y + (b.y - a.y) * t
        let length = max(1e-12, hypot(x, y))

        return Vector(
            x: x / length,
            y: y / length,
            z: 0
        )
    }

    static func draw(
        in context: inout GraphicsContext,
        center: CGPoint,
        radius: CGFloat,
        rotation: Double
    ) {
        var path = Path()

        for ring in rings where ring.count >= 3 {
            let vectors = ring.map {
                vector(
                    latitude: $0[1],
                    longitude: $0[0],
                    rotation: rotation
                )
            }

            for i in vectors.indices {
                let a = vectors[i]
                let b = vectors[(i + 1) % vectors.count]

                if a.z >= 0 && b.z >= 0 {
                    path.move(to: screen(a, center, radius))
                    path.addLine(to: screen(b, center, radius))

                } else if a.z >= 0 {
                    path.move(to: screen(a, center, radius))
                    path.addLine(to: screen(
                        horizon(a, b), center, radius
                    ))

                } else if b.z >= 0 {
                    path.move(to: screen(
                        horizon(a, b), center, radius
                    ))
                    path.addLine(to: screen(b, center, radius))
                }
            }
        }

        context.stroke(
            path,
            with: .color(
                Color(red: 0.49, green: 0.52, blue: 0.56)
            ),
            lineWidth: 0.55
        )
    }

    private static func loadRings() -> [[[Double]]] {
        guard
            let url = Bundle.main.url(
                forResource: "ne_110m_land",
                withExtension: "geojson"
            ),
            let data = try? Data(contentsOf: url),
            let raw = try? JSONSerialization.jsonObject(with: data),
            let root = raw as? [String: Any],
            let features = root["features"] as? [[String: Any]]
        else {
            return []
        }

        var result: [[[Double]]] = []

        for feature in features {
            guard
                let geometry = feature["geometry"] as? [String: Any],
                let type = geometry["type"] as? String
            else { continue }

            if type == "Polygon",
               let polygon = geometry["coordinates"] as? [[[Double]]],
               let outer = polygon.first {
                result.append(outer.filter { $0.count >= 2 })
            }

            if type == "MultiPolygon",
               let polygons = geometry["coordinates"] as? [[[[Double]]]] {
                for polygon in polygons {
                    if let outer = polygon.first {
                        result.append(outer.filter { $0.count >= 2 })
                    }
                }
            }
        }

        return result
    }
}


private struct EarthSolarPosition {
    static let yangpuLatitude = 31.27116
    static let yangpuLongitude = 121.55588

    static let cameraSwingDegrees = 35.0

    let latitude: Double
    let longitude: Double
    let rotation: Double

    // Compatibility with the previous Earth renderer.
    var declination: Double { latitude }
    var subsolarLongitude: Double { longitude }
    var rotationDegrees: Double { rotation }

    init(at date: Date) {
        let jd = date.timeIntervalSince1970 / 86400.0
            + 2440587.5

        let d = jd - 2451545.0
        let t = d / 36525.0

        // Solar mean longitude.
        let l = Self.normalize(
            280.46646
            + t * (36000.76983 + t * 0.0003032)
        )

        // Solar mean anomaly.
        let m = Self.radians(Self.normalize(
            357.52911
            + t * (35999.05029 - 0.0001537 * t)
        ))

        let c =
            sin(m) * (
                1.914602
                - t * (0.004817 + 0.000014 * t)
            )
            + sin(2 * m) * (
                0.019993 - 0.000101 * t
            )
            + sin(3 * m) * 0.000289

        let omega = Self.radians(
            125.04 - 1934.136 * t
        )

        let lambda = Self.radians(
            l + c - 0.00569 - 0.00478 * sin(omega)
        )

        let meanObliquity =
            23.439291111
            - 0.013004167 * t
            - 0.000000164 * t * t
            + 0.000000504 * t * t * t

        let epsilon = Self.radians(
            meanObliquity + 0.00256 * cos(omega)
        )

        let rightAscension = Self.normalize(
            Self.degrees(
                atan2(
                    cos(epsilon) * sin(lambda),
                    cos(lambda)
                )
            )
        )

        // Subsolar latitude.
        latitude = Self.degrees(
            asin(sin(epsilon) * sin(lambda))
        )

        // Greenwich mean sidereal time.
        let gmst = Self.normalize(
            280.46061837
            + 360.98564736629 * d
            + 0.000387933 * t * t
            - t * t * t / 38710000.0
        )

        // Approximate apparent sidereal time correction.
        let gast = gmst
            - 0.00478 * sin(omega) * cos(epsilon)

        // Actual geographical subsolar longitude.
        let sunLongitude = Self.normalizeSigned(
            rightAscension - gast
        )

        longitude = sunLongitude

        // Signed solar longitude relative to Yangpu.
        let relativeLongitude = Self.normalizeSigned(
            sunLongitude - Self.yangpuLongitude
        )

        // Smooth, periodic camera movement.
        // Yangpu remains on the visible hemisphere.
        let cameraShift = Self.cameraSwingDegrees
            * sin(Self.radians(relativeLongitude))

        let cameraLongitude =
            Self.yangpuLongitude + cameraShift

        // All geographic points use the same camera projection.
        // Do NOT add sidereal rotation again.
        rotation = -cameraLongitude
    }

    var tooltip: String {
        "杨树浦电厂遗址：31.27116°N，121.55588°E"
        + "\n太阳直射点：\(Self.format(latitude, true))，"
        + "\(Self.format(longitude, false))"
    }

    private static func normalize(_ value: Double) -> Double {
        let n = value.truncatingRemainder(
            dividingBy: 360.0
        )
        return n < 0 ? n + 360.0 : n
    }

    private static func normalizeSigned(
        _ value: Double
    ) -> Double {
        let n = normalize(value)
        return n > 180.0 ? n - 360.0 : n
    }

    private static func radians(_ value: Double) -> Double {
        value * Double.pi / 180.0
    }

    private static func degrees(_ value: Double) -> Double {
        value * 180.0 / Double.pi
    }

    private static func format(
        _ value: Double,
        _ latitude: Bool
    ) -> String {
        let suffix = latitude
            ? (value >= 0 ? "N" : "S")
            : (value >= 0 ? "E" : "W")

        return String(format: "%.5f", abs(value))
            + "°" + suffix
    }
}


private struct DailySkyIcons: View {
    let weather: DailySkyWeather?
    let phase: Double?

    private func style(_ weather: DailySkyWeather) -> (String, String, Color) {
        let warm = Color(red: 0.81, green: 0.61, blue: 0.29)
        let gray = Color(red: 0.45, green: 0.52, blue: 0.60)
        let blue = Color(red: 0.37, green: 0.55, blue: 0.68)
        switch weather {
        case .clear: return ("sun.max", "晴天", warm)
        case .partlyCloudy: return ("cloud.sun", "晴间多云", warm)
        case .cloudy: return ("cloud", "阴天", gray)
        case .fog: return ("cloud.fog", "雾", gray)
        case .drizzle: return ("cloud.drizzle", "毛毛雨", blue)
        case .rain: return ("cloud.rain", "小雨", blue)
        case .moderateRain: return ("cloud.rain", "中雨", blue)
        case .heavyRain: return ("cloud.heavyrain", "大雨", blue)
        case .lightShowers: return ("cloud.rain", "小阵雨", blue)
        case .moderateShowers: return ("cloud.rain", "中阵雨", blue)
        case .heavyShowers: return ("cloud.heavyrain", "强阵雨", blue)
        case .snow: return ("snowflake", "有雪", blue)
        case .lightSnow: return ("snowflake", "小雪", blue)
        case .moderateSnow: return ("cloud.snow", "中雪", blue)
        case .heavySnow: return ("cloud.snow", "大雪", blue)
        case .snowGrains: return ("snowflake", "米雪", blue)
        case .lightSnowShowers: return ("cloud.snow", "小阵雪", blue)
        case .heavySnowShowers: return ("cloud.snow", "强阵雪", blue)
        case .freezingDrizzle: return ("cloud.sleet", "冻毛毛雨", blue)
        case .freezingRain: return ("cloud.sleet", "冻雨", blue)
        case .hail: return ("cloud.hail", "雷雨冰雹", gray)
        case .thunder: return ("cloud.bolt.rain", "雷雨", gray)
        case .windy: return ("wind", "大风", gray)
        case .extremeWind: return ("hurricane", "极端大风（非台风认定）", gray)
        }
    }

    var body: some View {
        if weather != nil || phase != nil {
            HStack(spacing: 26) {
                Group {
                    if let weather {
                        let (symbol, label, tint) = style(weather)
                        Image(systemName: symbol)
                            .symbolRenderingMode(.monochrome)
                            .font(.system(size: 10, weight: .light))
                            .foregroundStyle(tint)
                            .accessibilityLabel("今天整体天气：" + label)
                            .help(label)
                    } else { Color.clear.accessibilityHidden(true) }
                }
                .frame(width: 12, height: 12)
                Group {
                    if let phase {
                        DailyMoonGlyph(phase: phase)
                            .accessibilityLabel("今晚月相")
                            .help(String(format: "今晚月相 · 月面照亮约 %.1f%%", 50 * (1 - cos(2 * .pi * phase))))
                    } else { Color.clear.accessibilityHidden(true) }
                }
                .frame(width: 10, height: 10)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct DailyMoonGlyph: View {
    let phase: Double

    var body: some View {
        Canvas { context, size in
            let r = min(size.width, size.height) / 2 - 1
            let cx = size.width / 2, cy = size.height / 2
            let disk = CGRect(x: cx-r, y: cy-r, width: 2*r, height: 2*r)
            let circle = Path(ellipseIn: disk)
            context.fill(circle, with: .color(Color(red: 0.48, green: 0.52, blue: 0.59)))
            let side: CGFloat = phase <= 0.5 ? 1 : -1
            let terminator = CGFloat(cos(2 * Double.pi * phase))
            var light = Path()
            light.move(to: CGPoint(x: cx, y: cy-r))
            for i in 0...64 {
                let theta = Double.pi * Double(i) / 64
                light.addLine(to: CGPoint(x: cx + side*r*CGFloat(sin(theta)), y: cy-r*CGFloat(cos(theta))))
            }
            for i in (0...64).reversed() {
                let theta = Double.pi * Double(i) / 64
                light.addLine(to: CGPoint(x: cx + side*r*terminator*CGFloat(sin(theta)), y: cy-r*CGFloat(cos(theta))))
            }
            light.closeSubpath()
            context.fill(light, with: .color(Color(red: 0.95, green: 0.96, blue: 0.97)))
            context.stroke(circle, with: .color(Color(red: 0.54, green: 0.58, blue: 0.63)), lineWidth: 0.65)
        }
    }
}

// Only these child views observe playback changes. Dragging the ruler does
// not invalidate the temperature map in ContentView.
private struct AircraftPlaybackImage: View {
    @ObservedObject var model: AircraftPlaybackModel

    var body: some View {
        Group {
            if let image = model.aircraftImage {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
            }
        }
    }
}

private struct AircraftPlaybackControls: View {
    @ObservedObject var model: AircraftPlaybackModel
    @Binding var expanded: Bool

    var body: some View {
        VStack(spacing: 0) {
            AircraftHistoryRuler(model: model)
                .padding(.horizontal, 18)

            HStack(spacing: 8) {
                Text(model.intervalText ?? "")
                    .font(.system(size: 8))
                    .foregroundStyle(.black.opacity(0.50))
                    .frame(maxWidth: .infinity, alignment: .center)

                CompactExpandButton(expanded: expanded) {
                    expanded.toggle()
                }
            }
            .frame(height: 25)
            .padding(.horizontal, 18)
        }
    }
}

// Reused by the Nature photo panel; the icon-only variant never adds row width.
struct CompactExpandButton: View {
    let expanded: Bool
    var iconOnly = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(iconOnly ? "⚙" : (expanded ? "⚙ 收起" : "⚙ 展开"))
                .font(.system(size: 9))
                .foregroundStyle(.black.opacity(expanded && iconOnly ? 0.85 : 0.60))
                .padding(.vertical, 6)
                .padding(.horizontal, iconOnly ? 0 : 6)
                .frame(width: iconOnly ? 18 : nil)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(iconOnly
            ? (expanded ? "收起鸟类照片" : "展开鸟类照片")
            : (expanded ? "收起" : "展开"))
    }
}

// Observe the actual owning window without a polling task or retaining it.
@MainActor
private final class AircraftMapWindowReference: ObservableObject {
    weak var window: NSWindow?
    @Published private(set) var presentable = false
    @Published private(set) var backingScale: CGFloat = 2
    private var subscriptions = Set<AnyCancellable>()

    func attach(_ next: NSWindow?) {
        if window === next {
            refreshVisibility()
            return
        }
        subscriptions.removeAll()
        window = next
        guard let next else {
            setPresentable(false)
            return
        }
        let center = NotificationCenter.default
        for name in [NSWindow.didChangeOcclusionStateNotification,
                     NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification,
                     NSWindow.didChangeBackingPropertiesNotification] {
            center.publisher(for: name, object: next)
                .sink { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.refreshVisibility()
                    }
                }
                .store(in: &subscriptions)
        }
        for name in [NSApplication.didHideNotification,
                     NSApplication.didUnhideNotification] {
            center.publisher(for: name)
                .sink { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.refreshVisibility()
                    }
                }
                .store(in: &subscriptions)
        }
        center.publisher(for: NSWindow.willCloseNotification, object: next)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.setPresentable(false)
                }
            }
            .store(in: &subscriptions)
        refreshVisibility()
    }

    func refreshVisibility() {
        if let scale = window?.backingScaleFactor, scale != backingScale {
            backingScale = scale
        }
        setPresentable(!NSApplication.shared.isHidden
            && window?.isVisible == true
            && window?.isMiniaturized == false
            && window?.occlusionState.contains(.visible) == true)
    }

    private func setPresentable(_ value: Bool) {
        if presentable != value { presentable = value }
    }
}

@MainActor
private struct AircraftMapWindowReader: NSViewRepresentable {
    let reference: AircraftMapWindowReference

    final class Probe: NSView {
        var reference: AircraftMapWindowReference?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reference?.attach(window)
        }
    }

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.reference = reference
        return view
    }

    func updateNSView(_ view: Probe, context: Context) {
        view.reference = reference
        reference.attach(view.window)
    }
}
