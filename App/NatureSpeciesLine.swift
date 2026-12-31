import Foundation
import CryptoKit
import SwiftUI
import AppKit
import Combine
import CoreImage

private struct NatureSpecies: Decodable, Identifiable {
    let id: String
    let zh: String
    let en: String
    let scientific: String
    let category: String
    let tier: Int
    let region: String
    let description: String
    let profile: String
    let activity: String
    let months: [Double]
    let frequency: Double
    let source: String
    let recentBoost: Double?
    let recentSnapshotAt: Double?

    var title: String { "\(zh) (\(en))" }

    var editorialDescription: String? {
        let text = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = ["鸟类", "辐鳍鱼类", "鱼类", "植物"]
        let separators = ["；", ";", "：", ":"]
        let isCollectionNote = prefixes.contains { prefix in
            separators.contains { separator in text.hasPrefix(prefix + separator) }
        } && !region.isEmpty && text.contains(region)
        return text.isEmpty || isCollectionNote ? nil : text
    }

    func weight(at date: Date) -> Double {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let m = cal.component(.month, from: date) - 1
        let d = cal.component(.day, from: date)
        let count = cal.range(of: .day, in: .month, for: date)?.count ?? 30
        // Interpolate at month midpoints, wrapping December/January.
        let offset = (Double(d) - 0.5) / Double(count) - 0.5
        let next = (m + (offset >= 0 ? 1 : 11)) % 12
        let a = abs(offset)
        let season = months.count == 12 ? months[m] * (1-a) + months[next] * a : 1
        let hour = cal.component(.hour, from: date)
        let daylight = (6..<18).contains(hour)
        let twilight = (5..<8).contains(hour) || (16..<20).contains(hour)
        let activityFactor: Double
        switch activity {
        case "nocturnal": activityFactor = daylight ? 0.65 : 1.8
        case "crepuscular": activityFactor = twilight ? 2.0 : 1.0
        case "diurnal": activityFactor = daylight ? 1.3 : 0.75
        default: activityFactor = 1
        }
        let ageDays = recentSnapshotAt.map { max(0, (date.timeIntervalSince1970 - $0) / 86400) } ?? 30
        let recent = 1 + ((recentBoost ?? 1) - 1) * max(0, 1 - ageDays / 30)
        return max(0.01, frequency * season * activityFactor * recent)
    }
}

private struct NaturePhotoCredit: Decodable {
    let attribution: String
    let source: String
    let license: String
    let licenseURL: String
}

private struct NatureArt: Decodable {
    let file: String
    let colorFile: String?
    let kind: String
    let attribution: String
    let source: String
    let license: String
    let licenseURL: String?
    let changes: String?
    let colorChanges: String?
    let colorCredit: NaturePhotoCredit?
}

private final class NatureCatalog {
    static let shared = NatureCatalog()
    let groups: [String: [NatureSpecies]]
    let art: [String: NatureArt]
    let root: URL?
    private let images = NSCache<NSString, NSImage>()

    private init() {
        let directory = Bundle.main.resourceURL?.appendingPathComponent("Nature", isDirectory: true)
        root = directory
        var result: [String: [NatureSpecies]] = [:]
        if let directory {
            for category in ["bird", "fish", "plant"] {
                let file = directory.appendingPathComponent(category + ".json")
                if let data = try? Data(contentsOf: file),
                   let species = try? JSONDecoder().decode([NatureSpecies].self, from: data) {
                    result[category] = species.filter { $0.category == category && (1...10).contains($0.tier) }
                }
            }
        }
        groups = result
        if let directory, let data = try? Data(contentsOf: directory.appendingPathComponent("ART.json")),
           let decoded = try? JSONDecoder().decode([String: NatureArt].self, from: data) {
            art = decoded
        } else { art = [:] }
        images.countLimit = 64
    }

    private func image(at path: String) -> NSImage? {
        guard let root else { return nil }
        if let image = images.object(forKey: path as NSString) { return image }
        guard let image = NSImage(contentsOf: root.appendingPathComponent(path)), image.isValid else { return nil }
        images.setObject(image, forKey: path as NSString)
        return image
    }

    func artwork(for species: NatureSpecies) -> (NSImage, NatureArt)? {
        guard let entry = art[species.id], entry.kind == "species",
              let image = image(at: entry.file) else { return nil }
        return (image, entry)
    }

    func colorArtwork(for species: NatureSpecies) -> NSImage? {
        guard let entry = art[species.id], entry.kind == "species",
              let path = entry.colorFile, path == "ColorPhotos/" + species.id + ".jpg" else { return nil }
        return image(at: path)
    }
}

// State belongs to ContentView (not the conditional expanded panel).
// A minute is sampled only once, regardless of map, tide or weather redraws.
final class NatureRotation: ObservableObject {

    // All ContentViews share the same rotation.
    @MainActor static let shared = NatureRotation()

    @Published fileprivate var current: NatureSpecies?

    private static let cooldown: TimeInterval = 24 * 60 * 60

    private let tierWeights: [Double] = [35,20,15,10,7,5,3,2.5,1.5,1]
    private let categories = ["bird", "fish", "plant"]
    private let categoryWeights: [Double] = [45,20,35]

    // 60% original weighted selection, 40% uniform exploration.
    private let explorationProbability: Double = 0.40


    // MARK: - Persistent rotation history

    private struct RotationHistory: Codable {
        var schemaVersion: Int = 1

        var lastMinute: Int64?
        var lastEventAt: TimeInterval?

        var currentID: String?
        var currentKeys: [String] = []

        // Identity key -> last shown/retired Unix timestamp.
        var history: [String: TimeInterval] = [:]
    }

    private var state = RotationHistory()
    private var loaded = false
    private var storageFailed = false

    // Cached fingerprints remain valid while bundled resources
    // are immutable during the current process lifetime.
    private var fingerprintCache: [String: [String]] = [:]

    private let historyURL: URL

    init(historyURL: URL? = nil) {

        if let historyURL {
            self.historyURL = historyURL
        } else {
            let base = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            )[0]

            self.historyURL = base
                .appendingPathComponent(
                    "ShanghaiTemperature",
                    isDirectory: true
                )
                .appendingPathComponent(
                    "NatureRotationHistory.json"
                )
        }
    }

    @MainActor
    private func loadIfNeeded() -> Bool {

        if loaded {
            return !storageFailed
        }

        loaded = true

        do {
            let data = try Data(contentsOf: historyURL)

            let decoded = try JSONDecoder().decode(
                RotationHistory.self,
                from: data
            )

            guard decoded.schemaVersion == 1,
                  decoded.history.values.allSatisfy({
                      $0.isFinite
                  }),
                  decoded.lastEventAt?.isFinite != false,
                  (decoded.currentID == nil) ==
                      decoded.currentKeys.isEmpty,
                  decoded.currentKeys.allSatisfy({
                      decoded.history[$0] != nil
                  }) else {

                storageFailed = true

                print("[NatureRotation] Invalid history schema")

                return false
            }

            state = decoded

            print(
                "[NatureRotation] RESTORE",
                state.history.count,
                "identity keys"
            )

            return true

        } catch let error as CocoaError
            where error.code == .fileReadNoSuchFile ||
                  error.code == .fileNoSuchFile {

            // First installation or first run of this algorithm.
            state = RotationHistory()

            print("[NatureRotation] New rotation history")

            return true

        } catch {

            // Fail closed rather than silently losing dedup history.
            storageFailed = true

            print(
                "[NatureRotation] History load failed:",
                error
            )

            return false
        }
    }

    @MainActor
    private func persist(
        _ next: RotationHistory
    ) -> Bool {

        do {
            try FileManager.default.createDirectory(
                at: historyURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: nil
            )

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]

            let data = try encoder.encode(next)

            // Atomic replace; the previous valid history is retained
            // if writing the replacement fails.
            try data.write(
                to: historyURL,
                options: .atomic
            )

            return true

        } catch {

            storageFailed = true

            print(
                "[NatureRotation] History save failed:",
                error
            )

            return false
        }
    }

    // MARK: - Species and image fingerprints

    private func speciesKey(
        _ id: String
    ) -> String {
        "species:" + id
    }

    private func sha256(
        _ data: Data
    ) -> String {

        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    @MainActor
    private func identityKeys(
        for species: NatureSpecies
    ) -> [String]? {

        if let cached = fingerprintCache[species.id] {
            return cached
        }

        let catalog = NatureCatalog.shared

        guard let root = catalog.root,
              let entry = catalog.art[species.id],
              entry.kind == "species" else {
            return nil
        }

        let grayURL = root.appendingPathComponent(
            entry.file
        )

        let colorURL = root.appendingPathComponent(
            "ColorPhotos/\(species.id).jpg"
        )

        // Do not rotate generic fallback glyphs.
        // Require both bundled species photographs.
        guard let gray = try? Data(contentsOf: grayURL),
              let color = try? Data(contentsOf: colorURL),
              !gray.isEmpty,
              !color.isEmpty else {
            return nil
        }

        let source = entry.source.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        guard !source.isEmpty else {
            return nil
        }

        // Preserve the source path and query; remove only fragments.
        var normalizedSource = source

        if var parts = URLComponents(string: source) {
            parts.fragment = nil
            normalizedSource = parts.string ?? source
        }

        let keys = Array(Set([
            speciesKey(species.id),
            "source:" + sha256(Data(normalizedSource.utf8)),
            "image:" + sha256(gray),
            "image:" + sha256(color)
        ])).sorted()

        fingerprintCache[species.id] = keys

        return keys
    }

    // MARK: - Original weighted random selection

    private func pick<T>(
        _ items: [T],
        weights: [Double]
    ) -> T? {

        guard items.count == weights.count else {
            return nil
        }

        let validWeights = weights.map {
            $0.isFinite && $0 > 0 ? $0 : 0
        }

        let sum = validWeights.reduce(0, +)

        guard sum.isFinite, sum > 0 else {
            return nil
        }

        var r = Double.random(in: 0..<sum)

        for (i, w) in validWeights.enumerated()
            where w > 0 {

            if r < w {
                return items[i]
            }

            r -= w
        }

        // Do not return an item whose weight is zero.
        if let i = validWeights.lastIndex(
            where: { $0 > 0 }
        ) {
            return items[i]
        }

        return nil
    }

    // MARK: - 24-hour rolling deduplication

    @MainActor
    func advance(at date: Date) {

        guard loadIfNeeded(), !storageFailed else {

            current = nil

            return
        }

        let now = date.timeIntervalSince1970

        guard now.isFinite else {
            return
        }

        let minute = Int64(floor(now / 60))

        // Fail closed if the wall clock moves backwards.
        if let previous = state.lastEventAt,
           now < previous {

            current = nil

            print(
                "[NatureRotation] Clock moved backwards;",
                "rotation suspended"
            )

            return
        }

        let groups = NatureCatalog.shared.groups

        // Reopening the window or restarting within the same minute
        // does not generate another selection.
        if minute == state.lastMinute {

            if current == nil,
               let id = state.currentID,
               let previous = groups.values
                   .lazy.flatMap({ $0 })
                   .first(where: { $0.id == id }),
               let keys = identityKeys(for: previous),
               Set(keys) == Set(state.currentKeys) {

                current = previous
            }

            return
        }

        var next = state

        // Retire the previous species at the actual rotation time.
        // This is conservative after sleep or an App restart.
        for key in next.currentKeys {

            next.history[key] = max(
                next.history[key] ?? now,
                now
            )
        }

        next.currentID = nil
        next.currentKeys = []

        // Expire only entries that have completed 24 full hours.
        let cutoff = now - Self.cooldown

        next.history = next.history.filter {
            $0.value > cutoff
        }

        next.lastMinute = minute
        next.lastEventAt = now

        let excluded = Set(next.history.keys)

        // First exclude species already shown within 24 hours.
        // Preserve the existing category and tier weighting.
        var available = groups.mapValues { items in

            items.filter { species in

                !excluded.contains(
                    speciesKey(species.id)
                ) && NatureCatalog.shared.art[species.id] != nil
            }
        }

        // Each unsuccessful candidate is removed from this
        // minute's pool, preventing unbounded repeated retries.
        while available.values.contains(
            where: { !$0.isEmpty }
        ) {

            let cw = zip(
                categories,
                categoryWeights
            ).map {
                (available[$0.0]?.isEmpty == false)
                    ? $0.1 : 0
            }

            guard let category = pick(
                categories,
                weights: cw
            ),
            let candidates = available[category] else {
                break
            }

            // Preserve category probabilities, but occasionally
            // explore the entire available category uniformly.
            var rng = SystemRandomNumberGenerator()

            let exploring = Double.random(
                in: 0..<1,
                using: &rng
            ) < explorationProbability

            let selected: NatureSpecies

            if exploring {

                guard let candidate = candidates.randomElement(
                    using: &rng
                ) else {
                    available[category] = []
                    continue
                }

                selected = candidate

            } else {

                let byTier = Dictionary(
                    grouping: candidates,
                    by: \.tier
                )

                let tiers = Array(1...10)

                let tw = tiers.map {
                    byTier[$0]?.isEmpty == false
                        ? tierWeights[$0 - 1] : 0
                }

                guard let tier = pick(
                    tiers,
                    weights: tw
                ),
                let pool = byTier[tier],
                let candidate = pick(
                    pool,
                    weights: pool.map {
                        $0.weight(at: date)
                    }
                ) else {
                    available[category] = []
                    continue
                }

                selected = candidate
            }

            available[category]?.removeAll {
                $0.id == selected.id
            }

            guard let keys = identityKeys(
                for: selected
            ) else {
                continue
            }

            // Reject the same source photograph or identical image
            // content, even when assigned to another species ID.
            guard keys.allSatisfy({
                !excluded.contains($0)
            }) else {
                continue
            }

            for key in keys {
                next.history[key] = now
            }

            next.currentID = selected.id
            next.currentKeys = keys

            // Persist first, display second.
            // Never display an unrecorded new species.
            guard persist(next) else {

                current = nil

                return
            }

            state = next
            current = selected

            #if DEBUG
            print(
                "[NatureRotation] SELECT",
                selected.id,
                "mode=\(exploring ? "uniform" : "weighted")",
                "category=\(selected.category)",
                "tier=\(selected.tier)",
                "historyKeys=\(next.history.count)"
            )
            #endif

            return
        }

        // Exhausted pool: do not release unexpired history.
        // Show no new species until an identity becomes eligible.
        guard persist(next) else {

            current = nil

            return
        }

        state = next
        current = nil

        print(
            "[NatureRotation] EXHAUSTED",
            "strict 24-hour cooldown retained"
        )
    }
}

@MainActor
struct NatureSpeciesLine: View {
    @ObservedObject var rotation: NatureRotation
    @AppStorage("nature.showColorPhotos") private var showColorPhotos = false
    @State private var showCredits = false
    @StateObject private var photoPanel = NaturePhotoPanelController()
    @StateObject private var lineMagnifier = NatureLineMagnifierController()
    let date: Date

    init(rotation: NatureRotation, date: Date) {
        self.rotation = rotation
        self.date = date
    }

    var body: some View {
        HStack(spacing: 5) {
            if let species = rotation.current {
                let artwork = NatureCatalog.shared.artwork(for: species)
                let color = NatureCatalog.shared.colorArtwork(for: species)
                Text(species.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(Color(white: 0.32))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    showColorPhotos.toggle()
                } label: {
                    Group {
                        if showColorPhotos, let color {
                            Image(nsImage: color).renderingMode(.original).resizable().scaledToFit()
                        } else if !showColorPhotos, let artwork {
                            Image(nsImage: artwork.0).renderingMode(.original).resizable().scaledToFit()
                        } else {
                            NatureFallbackGlyph(profile: species.profile, colored: showColorPhotos, category: species.category)
                        }
                    }
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showColorPhotos ? "切换为灰色" : "切换为彩色")
                .help(tooltip)
                .background(NatureLineMagnifierAnchor(controller: lineMagnifier))
                .onContinuousHover(coordinateSpace: .local) { phase in
                    lineMagnifier.setAppearance(species: rotation.current, colored: showColorPhotos)
                    lineMagnifier.handleHover(phase)
                }
            } else {
                Text("自然图鉴资料暂不可用").foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .font(.system(size: 10))
        .frame(height: 36)
        .help(tooltip)
        .contextMenu {
            if let species = rotation.current, let url = URL(string: species.source), url.scheme == "https" {
                Button("查看物种资料来源") { NSWorkspace.shared.open(url) }
            }
            if let species = rotation.current, let art = NatureCatalog.shared.art[species.id], let url = URL(string: art.colorCredit?.source ?? art.source), url.scheme == "https" {
                Button("查看图片原始来源与授权") { NSWorkspace.shared.open(url) }
            }
            Button("图片署名与授权清单") { showCredits = true }
            if let root = NatureCatalog.shared.root {
                Button("本地图鉴来源文件") {
                    NSWorkspace.shared.activateFileViewerSelecting([root.appendingPathComponent("SOURCES.json"), root.appendingPathComponent("ART.json")])
                }
            }
        }
        .sheet(isPresented: $showCredits) {
            NatureCreditsView()
        }
        .task(id: Int64(floor(date.timeIntervalSince1970 / 60))) {
            await rotation.advance(at: Date())
        }
        // ContentView.configuration has an 18 pt horizontal inset.
        // Widen only the overlay's region into that inset, then cancel
        // the padding so the existing Nature content keeps its exact width.
        .padding(.horizontal, 18)
        .overlay(alignment: .trailing) {
            CompactExpandButton(expanded: photoPanel.isExpanded, iconOnly: true) {
                photoPanel.toggle()
            }
            .background(NaturePhotoPanelAnchor(controller: photoPanel))
        }
        .padding(.horizontal, -18)
        .onChange(of: rotation.current?.id) { _, _ in
            lineMagnifier.setAppearance(species: rotation.current, colored: showColorPhotos)
        }
        .onChange(of: showColorPhotos) { _, _ in
            lineMagnifier.setAppearance(species: rotation.current, colored: showColorPhotos)
        }
        .onDisappear {
            lineMagnifier.hide()
            photoPanel.close()
        }
    }

    private var tooltip: String {
        guard let s = rotation.current else { return "本地自然物种词典" }
        guard let description = s.editorialDescription else { return s.title }
        return s.title + "\n" + description
    }
}


// MARK: - Independent bird photo panel

enum NaturePanelAppearance {
    static let background = Color(.sRGB, red: 0.93, green: 0.94, blue: 0.95, opacity: 1)
    static let windowBackground = NSColor(srgbRed: 0.93, green: 0.94, blue: 0.95, alpha: 1)
}

private struct NatureGallerySpecies: Decodable {
    let id: String
    let name: String
    let alternateName: String?
    let alternateNames: [String]?
    let catalogNote: String?
    let allowCatalogPreview: Bool?
    let groupEnglish: String?
    let groupDescription: String?

    func tooltip(for species: NatureSpecies?) -> String? {
        let chinese: String
        let english: String
        let description: String
        if let species {
            chinese = catalogNote == nil ? species.zh : name
            english = species.en + (catalogNote == nil ? "" : "（物种级）")
            description = species.editorialDescription ?? "物种描述暂未收录"
        } else {
            // Gallery-only observation groups do not masquerade as species.
            guard id.hasPrefix("gallery."), let groupEnglish, !groupEnglish.isEmpty,
                  let groupDescription, !groupDescription.isEmpty else { return nil }
            chinese = name
            english = groupEnglish
            description = groupDescription
        }
        let aliases = alternateNames ?? alternateName.map { [$0] } ?? []
        let aliasText = aliases.isEmpty ? "未收录" : aliases.joined(separator: "、")
        var lines = [
            "中文名：\(chinese)",
            "英文名：\(english)",
            "俗称：\(aliasText)"
        ]
        lines.append(description)
        if let catalogNote { lines.append(catalogNote) }
        return lines.joined(separator: "\n")
    }
}

private struct NatureGalleryPhoto {
    let color: URL
    let gray: URL? // nil only for the built-in preview photos
    let fingerprint: String

    init?(color: URL, gray: URL?) {
        guard let data = try? Data(contentsOf: color, options: .mappedIfSafe),
              !data.isEmpty else { return nil }
        self.color = color
        self.gray = gray
        fingerprint = SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()
    }
}

private struct NatureGalleryGroup {
    let id: String
    let tooltip: String
    var photos: [NatureGalleryPhoto]
}

private enum NatureGalleryCatalog {
    static func groups() -> [NatureGalleryGroup] {
        let catalog = NatureCatalog.shared
        guard let root = catalog.root else { return [] }
        let gallery = root.appendingPathComponent("PhotoGallery", isDirectory: true)
        guard let data = try? Data(contentsOf: gallery.appendingPathComponent("species.json")),
              let entries = try? JSONDecoder().decode([NatureGallerySpecies].self, from: data)
        else { return [] }

        let species = Dictionary((catalog.groups["bird"] ?? []).map { ($0.id, $0) },
                                 uniquingKeysWith: { first, _ in first })
        let files = FileManager.default
        var imported: [NatureGalleryGroup] = []
        var preview: [NatureGalleryGroup] = []
        for entry in entries {
            let bird = species[entry.id]
            guard let tooltip = entry.tooltip(for: bird) else { continue }
            let directory = gallery.appendingPathComponent("Images/\(entry.id)", isDirectory: true)
            let contents = (try? files.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            // Enumerate all numbered pairs: no arbitrary 10-photo limit.
            let suffix = "-color.png"
            let photos = contents.compactMap { color -> (Int, NatureGalleryPhoto)? in
                let filename = color.lastPathComponent
                guard filename.hasSuffix(suffix) else { return nil }
                let stem = String(filename.dropLast(suffix.count))
                guard let index = Int(stem), index > 0 else { return nil }
                let gray = directory.appendingPathComponent(stem + "-gray.png")
                guard files.fileExists(atPath: gray.path),
                      let photo = NatureGalleryPhoto(color: color, gray: gray) else { return nil }
                return (index, photo)
            }.sorted { $0.0 < $1.0 }.map { $0.1 }
            if !photos.isEmpty {
                imported.append(NatureGalleryGroup(id: entry.id, tooltip: tooltip, photos: photos))
            }
            // A first-run preview needs no new photos. Do not use a generic
            // White Wagtail image as a confirmed black-backed subspecies photo.
            if bird != nil, entry.allowCatalogPreview != false,
               let art = catalog.art[entry.id], art.kind == "species",
               let path = art.colorFile, path == "ColorPhotos/\(entry.id).jpg" {
                let url = root.appendingPathComponent(path)
                if files.fileExists(atPath: url.path),
                   let photo = NatureGalleryPhoto(color: url, gray: nil) {
                    preview.append(NatureGalleryGroup(id: entry.id, tooltip: tooltip,
                        photos: [photo]))
                }
            }
        }
        // Never mix fallback pictures into an imported collection.
        return imported.isEmpty ? preview : imported
    }
}

@MainActor
private final class NatureGalleryPlayback: ObservableObject, NatureMagnifierSource {
    @Published private(set) var color: NSImage?
    @Published private(set) var gray: NSImage?
    @Published private(set) var tooltip = "暂无可用鸟类照片"
    @Published var showsGray = false {
        didSet {
            if oldValue != showsGray { notifyAppearanceChanged() }
        }
    }
    private(set) var appearanceRevision: UInt64 = 0

    var magnifierImage: NSImage? { showsGray ? (gray ?? color) : color }
    var magnifierDesaturate: Bool { showsGray && gray == nil }
    var magnifierOpacity: CGFloat { showsGray ? 0.85 : 1 }
    var magnifierSide: CGFloat { 70 }

    private func notifyAppearanceChanged() {
        appearanceRevision &+= 1
    }

    private struct Item {
        let photo: NatureGalleryPhoto
        let tooltip: String
    }

    // Hash bundled files just once per process, on first gallery use.
    private static let items: [NatureGalleryRound.Entry: Item] = {
        var result: [NatureGalleryRound.Entry: Item] = [:]
        for group in NatureGalleryCatalog.groups() {
            for photo in group.photos {
                let key = NatureGalleryRound.Entry(groupID: group.id, photoID: photo.fingerprint)
                if result[key] == nil {
                    result[key] = Item(photo: photo, tooltip: group.tooltip)
                }
            }
        }
        return result
    }()
    private static let historyKey = "nature.photoGallery.round.v1"
    private var task: Task<Void, Never>?

    func start() {
        stop()
        showsGray = false
        advance()
        guard color != nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) }
                catch { return }
                guard !Task.isCancelled, let self else { return }
                self.advance()
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        // Do not delete persisted round state when the panel closes.
        color = nil
        gray = nil
        tooltip = "暂无可用鸟类照片"
        showsGray = false
        notifyAppearanceChanged()
    }

    private func advance() {
        let items = Self.items
        let entries = Array(items.keys)
        let count = NatureGalleryRound.uniqueEntries(entries).count
        guard count > 0 else { return }
        let defaults = UserDefaults.standard
        var round = defaults.data(forKey: Self.historyKey)
            .flatMap { try? JSONDecoder().decode(NatureGalleryRound.self, from: $0) }
            ?? NatureGalleryRound()

        // Preserve the full shuffled round across close/reopen and app
        // relaunch. A color/gray pair has one content identity. A corrupt
        // resource is consumed/skipped rather than making rotation spin.
        for _ in 0..<count {
            guard let entry = round.next(from: entries), let item = items[entry] else { break }
            let photo = item.photo
            guard let image = NSImage(contentsOf: photo.color), image.isValid else { continue }
            let grayImage = photo.gray.flatMap { NSImage(contentsOf: $0) }
            if photo.gray != nil, grayImage?.isValid != true { continue }
            // Persist progress before publishing the selected image.
            guard let state = try? JSONEncoder().encode(round) else { break }
            defaults.set(state, forKey: Self.historyKey)
            color = image
            gray = grayImage
            tooltip = item.tooltip
            notifyAppearanceChanged()
            return
        }
        if let state = try? JSONEncoder().encode(round) {
            defaults.set(state, forKey: Self.historyKey)
        }
        color = nil
        gray = nil
        tooltip = "暂无可用鸟类照片"
        notifyAppearanceChanged()
    }
}

// The photo and native magnifier share the aspect-fit coordinate system
// (70 points), background and grayscale appearance.
@MainActor
private struct NaturePhotoArtwork: View {
    @ObservedObject var playback: NatureGalleryPlayback
    let side: CGFloat

    var body: some View {
        Group {
            if let color = playback.color {
                Image(nsImage: playback.showsGray ? (playback.gray ?? color) : color)
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
                    // Preview photographs may not have a prepared grayscale file.
                    .saturation(playback.showsGray ? 0 : 1)
                    .opacity(playback.showsGray ? 0.85 : 1)
            } else {
                Image(systemName: "photo")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: side, height: side)
    }
}

@MainActor
private struct NaturePhotoPanelImage: View {
    @ObservedObject var playback: NatureGalleryPlayback
    let onHover: (HoverPhase) -> Void

    var body: some View {
        Button {
            playback.showsGray.toggle()
        } label: {
            NaturePhotoArtwork(playback: playback, side: 70)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(playback.color == nil)
        .help(playback.tooltip)
        .accessibilityLabel(playback.tooltip)
        .accessibilityHint(playback.showsGray ? "切换为彩色" : "切换为灰色")
        .background(NaturePanelAppearance.background)
        .environment(\.colorScheme, .light)
        .onContinuousHover(coordinateSpace: .local, perform: onHover)
    }
}

// Both image regions supply the exact image being displayed, its frame
// size and a revision. The lens snapshots these values only on mouse input.
@MainActor
private protocol NatureMagnifierSource: AnyObject {
    var appearanceRevision: UInt64 { get }
    var magnifierImage: NSImage? { get }
    var magnifierDesaturate: Bool { get }
    var magnifierOpacity: CGFloat { get }
    var magnifierSide: CGFloat { get }
}

// Value snapshot: subsequent rotation or color-mode changes cannot replace
// the selected NSImage while the pointer is stationary or the debounce waits.
private struct NatureMagnifierSnapshot {
    let image: NSImage
    let desaturate: Bool
    let opacity: CGFloat
    let side: CGFloat
    let revision: UInt64

    @MainActor
    init?(content: NatureMagnifierSource) {
        guard let image = content.magnifierImage else { return nil }
        self.image = image
        desaturate = content.magnifierDesaturate
        opacity = content.magnifierOpacity
        side = content.magnifierSide
        revision = content.appearanceRevision
    }
}

private enum NaturePhotoMagnifierGeometry {
    static let sampleDiameter: CGFloat = 13
    static let diameter: CGFloat = 42
    static let scale = diameter / sampleDiameter
    static let radius = diameter / 2

    // The circle touches the arrow's forward (upper-left) direction with
    // a small 2-point gap. Flip only when the screen would clip the lens.
    static func origin(cursor: CGPoint, screen: CGRect?) -> CGPoint {
        let offset = (radius + 2) / CGFloat(2).squareRoot()
        var x = cursor.x - offset - radius
        var y = cursor.y + offset - radius
        if let screen {
            if x < screen.minX { x = cursor.x + offset - radius }
            if y + diameter > screen.maxY { y = cursor.y - offset - radius }
            x = min(max(x, screen.minX), max(screen.minX, screen.maxX - diameter))
            y = min(max(y, screen.minY), max(screen.minY, screen.maxY - diameter))
        }
        return CGPoint(x: x, y: y)
    }

    // The 13pt sample maps to 42pt irrespective of the source frame size.
    // Both the 36pt Nature icon and 70pt photo use aspect-fit coordinates.
    static func artworkCenter(sample: CGPoint, side: CGFloat) -> CGPoint {
        CGPoint(x: radius + (side / 2 - sample.x) * scale,
                y: radius + (side / 2 - sample.y) * scale)
    }
}

// Draw the current source directly into a transparent AppKit view. Do not
// keep a separate SwiftUI image cache in the floating magnifier window.
@MainActor
private final class NaturePhotoMagnifierView: NSView {
    private var source: NSImage?
    private var displayed: NSImage?
    private var needsDesaturation = false
    private var opacity: CGFloat = 1
    private var sourceSide: CGFloat = 70
    private var sample = CGPoint.zero
    private var ciContext: CIContext?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    func update(snapshot: NatureMagnifierSnapshot, sample: CGPoint) {
        let next = snapshot.image
        let desaturate = snapshot.desaturate
        if source !== next || needsDesaturation != desaturate {
            source = next
            needsDesaturation = desaturate
            displayed = next
            // Imported photos already have grayscale copies. Only the
            // built-in preview needs a one-time grayscale conversion.
            if desaturate,
               let cgImage = next.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                let context = ciContext ?? CIContext()
                ciContext = context
                let gray = CIImage(cgImage: cgImage).applyingFilter(
                    "CIColorControls", parameters: [kCIInputSaturationKey: 0])
                if let result = context.createCGImage(gray, from: gray.extent) {
                    displayed = NSImage(cgImage: result, size: next.size)
                }
            }
        }
        opacity = snapshot.opacity
        sourceSide = snapshot.side
        self.sample = sample
        needsDisplay = true
        displayIfNeeded()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.clear(bounds)
        context.addEllipse(in: bounds)
        context.clip()
        context.setFillColor(NaturePanelAppearance.windowBackground.cgColor)
        context.fill(bounds)

        guard let image = displayed, image.size.width > 0, image.size.height > 0 else { return }
        let side = sourceSide
        let fit = min(side / image.size.width, side / image.size.height)
        let scale = fit * NaturePhotoMagnifierGeometry.scale
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let center = NaturePhotoMagnifierGeometry.artworkCenter(sample: sample, side: side)
        let rect = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                          width: size.width, height: size.height)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: rect, from: .zero, operation: .sourceOver,
                   fraction: opacity, respectFlipped: true, hints: nil)
    }
}

// The lens is frozen when the pointer is stationary. Rotation and gray
// toggles change the source only; the next real mouse movement captures a
// new snapshot and displays it after the 500ms debounce.
@MainActor
private final class NaturePhotoMagnifier {
    private weak var parent: NSWindow?
    private var panel: NSPanel?
    private var rendering: NaturePhotoMagnifierView?
    private var pending: Task<Void, Never>?
    private var hoverPoint: CGPoint?
    private var lastCursor: CGPoint?
    private var sampledPoint: CGPoint?
    private var displayedRevision: UInt64?

    func move(to point: CGPoint, in owner: NSWindow, content: NatureMagnifierSource) {
        if parent !== owner { hide() }

        let cursor = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(cursor) } ?? owner.screen
        let origin = NaturePhotoMagnifierGeometry.origin(cursor: cursor, screen: screen?.frame)

        if let panel {
            if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
        } else {
            let side = NaturePhotoMagnifierGeometry.diameter
            let view = NaturePhotoMagnifierView(frame: NSRect(x: 0, y: 0, width: side, height: side))
            let next = NSPanel(contentRect: NSRect(origin: origin,
                                                 size: NSSize(width: side, height: side)),
                               styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
            next.isReleasedWhenClosed = false
            next.isFloatingPanel = false
            next.hidesOnDeactivate = false
            next.ignoresMouseEvents = true
            next.isOpaque = false
            next.backgroundColor = .clear
            next.hasShadow = false
            next.level = owner.level
            next.contentView = view
            next.setContentSize(NSSize(width: side, height: side))
            next.setFrameOrigin(origin)
            parent = owner
            panel = next
            rendering = view
            hoverPoint = point
            lastCursor = cursor
            guard let snapshot = NatureMagnifierSnapshot(content: content) else {
                hide()
                return
            }
            refresh(snapshot: snapshot, point: point)
            owner.addChildWindow(next, ordered: .above)
            next.orderFront(nil)
            return
        }

        // SwiftUI can send another hover callback when the source redraws.
        // Only actual screen-coordinate mouse movement may replace the lens.
        guard lastCursor != cursor else { return }
        lastCursor = cursor
        hoverPoint = point
        pending?.cancel()
        pending = nil
        guard sampledPoint != point || displayedRevision != content.appearanceRevision else { return }
        guard let snapshot = NatureMagnifierSnapshot(content: content) else { hide(); return }
        pending = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) }
            catch { return }
            guard !Task.isCancelled, let self,
                  self.lastCursor == cursor, self.hoverPoint == point else { return }
            // Render the exact image selected by that mouse movement, not a
            // newer image that happened to arrive during the 500ms delay.
            self.refresh(snapshot: snapshot, point: point)
        }
    }

    private func refresh(snapshot: NatureMagnifierSnapshot, point: CGPoint) {
        guard let rendering else { return }
        pending = nil
        rendering.update(snapshot: snapshot, sample: point)
        sampledPoint = point
        displayedRevision = snapshot.revision
    }

    func hide() {
        pending?.cancel()
        pending = nil
        hoverPoint = nil
        lastCursor = nil
        sampledPoint = nil
        displayedRevision = nil
        if let panel {
            parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            panel.close()
        }
        rendering = nil
        panel = nil
        parent = nil
    }
}

// Original Nature line: its 36pt artwork can be a photograph, prepared
// grayscale image or a generic vector glyph. Keep the exact presentation,
// with full original opacity rather than the gallery's 85% gray opacity.
@MainActor
private final class NatureLineMagnifierController: ObservableObject, NatureMagnifierSource {
    private let magnifier = NaturePhotoMagnifier()
    private weak var anchor: NSView?
    private weak var owner: NSWindow?
    private var subscriptions = Set<AnyCancellable>()
    private var species: NatureSpecies?
    private var colored = false
    private var cachedImage: NSImage?
    private(set) var appearanceRevision: UInt64 = 0

    var magnifierSide: CGFloat { 36 }
    var magnifierOpacity: CGFloat { 1 }
    var magnifierDesaturate: Bool { false }

    var magnifierImage: NSImage? {
        if let cachedImage { return cachedImage }
        guard let species else { return nil }
        let catalog = NatureCatalog.shared
        if let image = colored ? catalog.colorArtwork(for: species) : catalog.artwork(for: species)?.0 {
            cachedImage = image
        } else {
            // Rasterize the same fallback glyph only when actually hovered.
            // 4x resolution preserves its detail under the 42/13 lens.
            let renderer = ImageRenderer(content:
                NatureFallbackGlyph(profile: species.profile, colored: colored, category: species.category)
                    .frame(width: magnifierSide, height: magnifierSide))
            renderer.scale = 4
            cachedImage = renderer.nsImage
        }
        return cachedImage
    }

    func setAppearance(species: NatureSpecies?, colored: Bool) {
        guard self.species?.id != species?.id || self.colored != colored else { return }
        self.species = species
        self.colored = colored
        cachedImage = nil
        appearanceRevision &+= 1
        if species == nil { hide() }
    }

    func attach(_ view: NSView) {
        guard let window = view.window else { detach(view); return }
        anchor = view
        guard owner !== window else { return }
        hide()
        subscriptions.removeAll()
        owner = window
        // Continuous hover must receive mouse-moved events even on the
        // app's desktop-style window.
        window.acceptsMouseMovedEvents = true
        let center = NotificationCenter.default
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                     NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification,
                     NSWindow.willCloseNotification, NSWindow.willMiniaturizeNotification] {
            center.publisher(for: name, object: window)
                .sink { [weak self] _ in
                    Task { @MainActor [weak self] in self?.hide() }
                }
                .store(in: &subscriptions)
        }
        center.publisher(for: NSApplication.didHideNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.hide() }
            }
            .store(in: &subscriptions)
    }

    func detach(_ view: NSView) {
        guard anchor === view else { return }
        hide()
        subscriptions.removeAll()
        anchor = nil
        owner = nil
    }

    func handleHover(_ phase: HoverPhase) {
        switch phase {
        case .active(let point):
            guard let owner, owner.isVisible, species != nil,
                  magnifierImage != nil else { hide(); return }
            magnifier.move(to: point, in: owner, content: self)
        case .ended:
            hide()
        }
    }

    func hide() { magnifier.hide() }
}

// Probe only the 36pt image button's window, not the whole Nature row.
// This invisible background never intercepts a click or tooltip.
@MainActor
private struct NatureLineMagnifierAnchor: NSViewRepresentable {
    let controller: NatureLineMagnifierController

    final class Probe: NSView {
        weak var controller: NatureLineMagnifierController?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleUpdate()
        }
        func scheduleUpdate() {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.controller?.attach(self)
            }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.controller = controller
        return view
    }

    func updateNSView(_ view: Probe, context: Context) {
        view.controller = controller
        view.scheduleUpdate()
    }

    static func dismantleNSView(_ view: Probe, coordinator: ()) {
        view.controller?.detach(view)
        view.controller = nil
    }
}

// The attached non-activating panel can accept a click without stealing
// keyboard focus from the main window.
private final class NaturePhotoHostingView: NSHostingView<NaturePhotoPanelImage> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
private final class NaturePhotoPanelController: ObservableObject {
    @Published private(set) var isExpanded = false

    private let playback = NatureGalleryPlayback()
    private let magnifier = NaturePhotoMagnifier()
    private weak var anchor: NSView?
    private weak var parent: NSWindow?
    private var panel: NSPanel?
    private var subscriptions = Set<AnyCancellable>()

    func attach(_ view: NSView) {
        anchor = view
        if isExpanded, view.window !== parent { close() }
        if isExpanded { reposition() }
    }

    func detach(_ view: NSView) {
        if anchor === view {
            anchor = nil
            close()
        }
    }

    func toggle() {
        if isExpanded { close(); return }
        guard let window = anchor?.window else { return }
        let next = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 70, height: 70),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        next.isReleasedWhenClosed = false
        next.isFloatingPanel = false
        next.hidesOnDeactivate = false
        next.acceptsMouseMovedEvents = true
        next.backgroundColor = NaturePanelAppearance.windowBackground
        next.contentView = NaturePhotoHostingView(rootView: NaturePhotoPanelImage(
            playback: playback, onHover: { [weak self] phase in self?.handleHover(phase) }
        ))
        next.setContentSize(NSSize(width: 70, height: 70))

        parent = window
        panel = next
        isExpanded = true
        playback.start()
        observe(window)
        reposition()
        window.addChildWindow(next, ordered: .above)
        next.orderFront(nil)
    }

    private func handleHover(_ phase: HoverPhase) {
        switch phase {
        case .active(let point):
            guard isExpanded, let panel, playback.color != nil else {
                magnifier.hide()
                return
            }
            magnifier.move(to: point, in: panel, content: playback)
        case .ended:
            magnifier.hide()
        }
    }

    private func observe(_ window: NSWindow) {
        let center = NotificationCenter.default
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                     NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification] {
            center.publisher(for: name, object: window)
                .sink { [weak self] _ in
                    Task { @MainActor [weak self] in self?.reposition() }
                }
                .store(in: &subscriptions)
        }
        for name in [NSWindow.willCloseNotification, NSWindow.willMiniaturizeNotification] {
            center.publisher(for: name, object: window)
                .sink { [weak self] _ in
                    Task { @MainActor [weak self] in self?.close() }
                }
                .store(in: &subscriptions)
        }
        center.publisher(for: NSApplication.didHideNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.close() }
            }
            .store(in: &subscriptions)
    }

    func reposition() {
        guard let panel, let parent, let anchor, anchor.window === parent else { return }
        let screen = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let origin = NSPoint(x: parent.frame.maxX + 2, y: screen.midY - 35)
        if panel.frame.origin != origin {
            magnifier.hide()
            panel.setFrameOrigin(origin)
        }
    }

    func close() {
        guard isExpanded || panel != nil else { return }
        subscriptions.removeAll()
        magnifier.hide()
        playback.stop()
        if let panel {
            parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            panel.close()
        }
        panel = nil
        parent = nil
        isExpanded = false
    }
}

@MainActor
private struct NaturePhotoPanelAnchor: NSViewRepresentable {
    let controller: NaturePhotoPanelController

    final class Probe: NSView {
        weak var controller: NaturePhotoPanelController?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleUpdate()
        }

        override func layout() {
            super.layout()
            scheduleUpdate()
        }

        func scheduleUpdate() {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.window == nil { self.controller?.detach(self) }
                else { self.controller?.attach(self) }
            }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.controller = controller
        return view
    }

    func updateNSView(_ view: Probe, context: Context) {
        view.controller = controller
        view.scheduleUpdate()
    }

    static func dismantleNSView(_ view: Probe, coordinator: ()) {
        view.controller?.detach(view)
        view.controller = nil
    }
}

// Credits are shown only on explicit request, never in the daily tooltip.
private struct NatureCreditsView: View {
    @Environment(\.dismiss) private var dismiss
    private let catalog = NatureCatalog.shared

    var body: some View {
        let titles = Dictionary(catalog.groups.values.flatMap { $0 }.map { ($0.id, $0.title) },
                                uniquingKeysWith: { first, _ in first })
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("图片署名与授权清单").font(.headline)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("共 \(catalog.art.count) 种专属图片。彩照与轮廓的来源和授权见各条记录。")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(catalog.art.keys.sorted(), id: \.self) { sid in
                        if let entry = catalog.art[sid] {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(titles[sid] ?? sid).font(.subheadline.weight(.semibold))
                                Text(entry.attribution).textSelection(.enabled)
                                HStack(spacing: 12) {
                                    if let url = URL(string: entry.source), url.scheme == "https" {
                                        Link(entry.colorCredit == nil ? "原始图片" : "灰色轮廓原图", destination: url)
                                    }
                                    if let address = entry.licenseURL, let url = URL(string: address), url.scheme == "https" {
                                        Link(entry.license.uppercased(), destination: url)
                                    }
                                }
                                if let changes = entry.changes { Text(changes).foregroundStyle(.secondary) }
                                if let credit = entry.colorCredit {
                                    Text(credit.attribution).textSelection(.enabled)
                                    HStack(spacing: 12) {
                                        if let url = URL(string: credit.source), url.scheme == "https" {
                                            Link("彩照原图", destination: url)
                                        }
                                        if let url = URL(string: credit.licenseURL), url.scheme == "https" {
                                            Link(credit.license.uppercased(), destination: url)
                                        }
                                    }
                                }
                                if let changes = entry.colorChanges { Text(changes).foregroundStyle(.secondary) }
                            }
                            .font(.caption)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Divider()
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 520, height: 420)
    }
}

// Original, deliberately generic classification icons, not species portraits.
// Normalized path units keep the four greys legible at 36pt.
private struct NatureFallbackGlyph: View {
    let profile: String
    let colored: Bool
    let category: String
    var body: some View {
        Canvas { ctx, size in
            let k = min(size.width, size.height) / 64
            var c = ctx
            c.scaleBy(x: k, y: k)
            // Color the original generic artwork, not a substitute species photo.
            let palette: (Color, Color, Color)
            if !colored {
                palette = (Color(red: 0.33, green: 0.36, blue: 0.39),
                           Color(red: 0.52, green: 0.55, blue: 0.58),
                           Color(red: 0.68, green: 0.70, blue: 0.73))
            } else if category == "plant" {
                palette = (Color(red: 0.30, green: 0.38, blue: 0.22),
                           Color(red: 0.43, green: 0.61, blue: 0.32),
                           Color(red: 0.68, green: 0.77, blue: 0.43))
            } else if category == "fish" {
                palette = (Color(red: 0.22, green: 0.40, blue: 0.47),
                           Color(red: 0.38, green: 0.62, blue: 0.67),
                           Color(red: 0.68, green: 0.82, blue: 0.78))
            } else {
                palette = (Color(red: 0.37, green: 0.30, blue: 0.23),
                           Color(red: 0.62, green: 0.47, blue: 0.32),
                           Color(red: 0.83, green: 0.72, blue: 0.53))
            }
            let (dark, body, light) = palette
            func shape(_ points: [(Double,Double)], _ color: Color) {
                guard let first = points.first else { return }
                var p = Path(); p.move(to: CGPoint(x: first.0, y: first.1))
                for pt in points.dropFirst() { p.addLine(to: CGPoint(x: pt.0, y: pt.1)) }
                p.closeSubpath(); c.fill(p, with: .color(color))
            }
            func oval(_ x: Double,_ y: Double,_ w: Double,_ h: Double,_ color: Color) {
                c.fill(Path(ellipseIn: CGRect(x:x,y:y,width:w,height:h)),with:.color(color))
            }
            func line(_ points: [(Double,Double)], _ color: Color, _ width: Double = 1.6) {
                guard let first = points.first else { return }
                var p = Path(); p.move(to: CGPoint(x:first.0,y:first.1))
                for pt in points.dropFirst() { p.addLine(to: CGPoint(x:pt.0,y:pt.1)) }
                c.stroke(p,with:.color(color),style:StrokeStyle(lineWidth:width,lineCap:.round,lineJoin:.round))
            }
            switch profile {
            case "heron":
                oval(8,28,33,18,body); oval(15,32,23,10,light)
                line([(35,36),(38,24),(30,14),(39,10)],body,6)
                oval(34,7,12,10,body); shape([(43,9),(62,14),(43,16)],dark)
                line([(25,44),(23,59),(31,59)],dark); line([(32,44),(37,57),(44,57)],dark)
                oval(40,10,2,2,dark)
            case "gull", "raptor":
                shape([(2,16),(20,21),(32,34),(44,21),(62,16),(53,30),(38,43),(34,48),(30,48),(26,43),(11,30)],body)
                shape([(2,16),(20,21),(32,34),(19,29)],light)
                shape([(62,16),(44,21),(32,34),(45,29)],light)
                oval(29,31,6,9,dark)
            case "duck":
                oval(7,28,45,21,body); oval(13,31,30,13,light)
                oval(38,13,17,20,body); shape([(53,20),(63,24),(53,28)],dark)
                oval(49,19,2,2,dark); shape([(8,33),(2,25),(18,31)],dark)
            case "bird", "songbird":
                oval(13,24,31,24,body); oval(31,11,18,20,body)
                shape([(47,18),(61,22),(47,25)],dark); shape([(15,36),(3,47),(21,42)],body)
                oval(17,29,23,13,light); oval(42,17,2,2,dark)
                line([(27,45),(26,55),(33,55)],dark); line([(34,45),(37,54),(44,54)],dark)
            case "eel":
                var p = Path(); p.move(to: CGPoint(x:3,y:44)); p.addQuadCurve(to: CGPoint(x:31,y:26),control: CGPoint(x:19,y:55)); p.addQuadCurve(to: CGPoint(x:59,y:24),control: CGPoint(x:45,y:10));
                c.stroke(p,with:.color(body),style:StrokeStyle(lineWidth:9,lineCap:.round)); oval(57,21,2,2,dark)
            case "flatfish":
                oval(10,18,47,31,body); oval(15,23,36,21,light); shape([(12,26),(2,19),(5,33),(2,45),(12,39)],body)
                oval(48,26,2,2,dark); oval(45,31,2,2,dark)
            case "fish", "cyprinid":
                oval(12,18,48,29,body); oval(17,31,37,11,light)
                shape([(14,28),(2,17),(5,32),(2,47),(14,37)],body)
                shape([(22,20),(31,10),(43,20)],dark); shape([(28,44),(36,54),(45,44)],dark)
                line([(46,23),(43,32),(46,40)],dark,1); oval(53,26,2.5,2.5,dark)
            case "tree", "conifer":
                line([(32,32),(32,59)],dark,4)
                if profile == "conifer" {
                    for i in 0..<4 { let y = Double(i)*9; shape([(32,3+y),(17-y*0.32,25+y),(47+y*0.32,25+y)],i%2 == 0 ? body : light) }
                } else { oval(9,9,46,41,body); oval(9,13,25,32,light) }
            case "flower":
                line([(32,29),(32,59)],dark,2); shape([(32,49),(12,35),(16,47)],light); shape([(32,54),(52,41),(49,54)],body)
                for i in 0..<6 { let a = Double(i)*Double.pi/3; oval(25+12*cos(a),17+12*sin(a),14,14,i%2 == 0 ? light : body) }
                oval(27,19,10,10,dark)
            case "fern":
                line([(32,59),(32,6)],dark,1.6)
                for i in 0..<7 { let y = Double(10+i*6); let w = Double(7+i*2); shape([(32,y+8),(32-w,y-5),(32-w,y+1)],body); shape([(32,y+8),(32+w,y-5),(32+w,y+1)],light) }
            case "moss":
                for i in 0..<8 { oval(Double(i*7)+3,44+Double(i%3)*3,12,11,i%2 == 0 ? body : light) }
                for i in 0..<4 { let x = Double(13+i*12); let y = Double(16+i%2*9); line([(x,48),(x+2,y)],dark,1.3); oval(x,y-6,5,8,body) }
            case "grass":
                for i in 0..<5 { let x = Double(6+i*13); line([(32,59),(x,24+Double(i%2)*6)],body,2); oval(x-2,14+Double(i%2)*6,4,12,light) }
            case "aquatic":
                line([(32,48),(18,13)],dark,2); line([(32,48),(46,9)],dark,2)
                oval(8,10,19,17,light); oval(39,7,18,18,body)
                line([(3,49),(16,46),(29,49),(42,46),(61,49)],light); line([(3,56),(16,53),(29,56),(42,53),(61,56)],body)
            default:
                line([(12,56),(49,9)],dark,2)
                for i in 0..<4 { let x = Double(16+i*9); let y = Double(44-i*9); oval(x-10,y-12,16,10,body); oval(x+2,y,16,10,light) }
            }
        }
    }
}


// MARK: - Shanghai Building Rotation

private struct ShanghaiBuildingEntry: Decodable, Identifiable {
    let id: String
    let zh: String
    let en: String
    let description: String?
    let tooltip: String?
    let tier: Int
    let hasArtwork: Bool
    let rotationKeys: [String]

    var displayName: String {
        let chinese = zh.trimmingCharacters(in: .whitespacesAndNewlines)
        let english = en.trimmingCharacters(in: .whitespacesAndNewlines)

        if chinese.isEmpty { return english }
        if english.isEmpty || chinese == english { return chinese }

        return "\(chinese) (\(english))"
    }

    var helpText: String {
        for value in [tooltip, description] {
            if let value,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }

        return displayName
    }
}

private enum ShanghaiBuildingResources {
    static var root: URL? {
        Bundle.main.resourceURL?
            .appendingPathComponent("Nature", isDirectory: true)
            .appendingPathComponent("Buildings", isDirectory: true)
    }

    static func load() -> [ShanghaiBuildingEntry] {
        guard let root else { return [] }

        do {
            let data = try Data(
                contentsOf: root.appendingPathComponent("buildings.json")
            )

            return try JSONDecoder().decode(
                [ShanghaiBuildingEntry].self,
                from: data
            )
        } catch {
            print("Building catalogue load failed: \(error)")
            return []
        }
    }
}

private struct ShanghaiBuildingDisplay {
    let entry: ShanghaiBuildingEntry
    let silhouette: NSImage?
    let colorPhoto: NSImage?

    init(entry: ShanghaiBuildingEntry) {
        self.entry = entry

        if entry.hasArtwork,
           let root = ShanghaiBuildingResources.root {

            let gray = NSImage(contentsOf:
                root.appendingPathComponent(
                    "Silhouettes/\(entry.id).png"
                )
            )

            let color = NSImage(contentsOf:
                root.appendingPathComponent(
                    "ColorPhotos/\(entry.id).jpg"
                )
            )

            if let gray, let color {
                silhouette = gray
                colorPhoto = color
            } else {
                silhouette = nil
                colorPhoto = nil
            }
        } else {
            silhouette = nil
            colorPhoto = nil
        }
    }
}

private struct ShanghaiBuildingHistory: Codable {
    var bucket: Int64?
    var lastAt: Date?
    var currentID: String?
    var currentKeys: [String] = []
    var recent: [String: Date] = [:]
}

@MainActor
private final class ShanghaiBuildingRotation: ObservableObject {
    static let shared = ShanghaiBuildingRotation()

    @Published private(set) var current: ShanghaiBuildingDisplay?

    private let entries = ShanghaiBuildingResources.load()

    private let interval: TimeInterval = 60
    private let exclusionPeriod: TimeInterval = 18000

    private let tierWeights: [Double] = [
        35, 20, 15, 10, 7, 5, 3, 2.5, 1.5, 1
    ]

    private var state: ShanghaiBuildingHistory?
    private var blocked = false

    private var historyURL: URL? {
        FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first?
        .appendingPathComponent(
            Bundle.main.bundleIdentifier ?? "ShanghaiTemperature",
            isDirectory: true
        )
        .appendingPathComponent("building-history-v1.json")
    }

    private func loadState() throws -> ShanghaiBuildingHistory {
        guard let url = historyURL else {
            throw CocoaError(.fileNoSuchFile)
        }

        if !FileManager.default.fileExists(atPath: url.path) {
            return ShanghaiBuildingHistory()
        }

        let data = try Data(contentsOf: url)

        return try JSONDecoder().decode(
            ShanghaiBuildingHistory.self,
            from: data
        )
    }

    private func saveState(
        _ value: ShanghaiBuildingHistory
    ) throws {
        guard let url = historyURL else {
            throw CocoaError(.fileNoSuchFile)
        }

        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let data = try JSONEncoder().encode(value)
        try data.write(to: url, options: .atomic)
    }

    private func choose(
        from available: [ShanghaiBuildingEntry]
    ) -> ShanghaiBuildingEntry? {
        let groups = Dictionary(
            grouping: available,
            by: \.tier
        )

        let tiers = (1...10).filter {
            !(groups[$0]?.isEmpty ?? true)
        }

        let total = tiers.reduce(0.0) {
            $0 + tierWeights[$1 - 1]
        }

        guard total > 0 else { return nil }

        var value = Double.random(in: 0..<total)

        for tier in tiers {
            let weight = tierWeights[tier - 1]

            if value < weight {
                return groups[tier]?.randomElement()
            }

            value -= weight
        }

        return available.randomElement()
    }

    func advance(at now: Date) {
        guard !blocked, !entries.isEmpty else { return }

        if state == nil {
            do {
                state = try loadState()
            } catch {
                blocked = true
                current = nil
                print("Building history load failed: \(error)")
                return
            }
        }

        guard var next = state else { return }

        // 防止系统时间回拨导致24小时历史失效
        if let lastAt = next.lastAt, now < lastAt {
            current = nil
            return
        }

        let bucket = Int64(
            floor(now.timeIntervalSince1970 / interval)
        )

        // 同一个5分钟窗口保持当前建筑不变
        if next.bucket == bucket {
            if current == nil,
               let id = next.currentID,
               let entry = entries.first(where: { $0.id == id }),
               Set(entry.rotationKeys) == Set(next.currentKeys) {

                current = ShanghaiBuildingDisplay(entry: entry)
            }
            return
        }

        // 建筑离开展示后开始计算24小时排除期
        for key in next.currentKeys {
            next.recent[key] = now
        }

        next.recent = next.recent.filter {
            now.timeIntervalSince($0.value) < exclusionPeriod
        }

        let available = entries.filter { entry in
            entry.rotationKeys.allSatisfy {
                next.recent[$0] == nil
            }
        }

        let selected = choose(from: available)

        next.bucket = bucket
        next.lastAt = now
        next.currentID = selected?.id
        next.currentKeys = selected?.rotationKeys ?? []

        for key in next.currentKeys {
            next.recent[key] = now
        }

        // 先持久化，再更新界面
        do {
            try saveState(next)

            state = next
            current = selected.map {
                ShanghaiBuildingDisplay(entry: $0)
            }
        } catch {
            blocked = true
            current = nil
            print("Building history save failed: \(error)")
        }
    }
}

// MARK: - Shanghai Building View

@MainActor
private struct ShanghaiBuildingItem: View {
    let display: ShanghaiBuildingDisplay

    @State private var showsColor = false

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            if let silhouette = display.silhouette,
               let color = display.colorPhoto {

                Button {
                    showsColor.toggle()
                } label: {
                    Image(nsImage: showsColor ? color : silhouette)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 30, height: 24)
                }
                .buttonStyle(.plain)
                .help(display.entry.helpText)

            } else {
                Image(systemName: "building.2")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 24)
                    .help(display.entry.helpText)
            }

            Text(display.entry.displayName)
                .font(.system(size: 11))
                .foregroundStyle(.primary.opacity(0.75))
                .lineLimit(1)
                .truncationMode(.tail)
                .help(display.entry.helpText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu {
            if let root = ShanghaiBuildingResources.root {
                Button("图片来源与授权") {
                    _ = NSWorkspace.shared.open(
                        root.appendingPathComponent("CREDITS.md")
                    )
                }
            }
        }
    }
}

@MainActor
struct ShanghaiBuildingLine: View {
    @StateObject private var rotation = ShanghaiBuildingRotation.shared

    var body: some View {
        HStack(spacing: 0) {
            if let current = rotation.current {
                ShanghaiBuildingItem(display: current)
                    .id(current.entry.id)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            while !Task.isCancelled {
                let now = Date()

                rotation.advance(at: now)

                let remaining = 60.0 -
                    now.timeIntervalSince1970
                    .truncatingRemainder(dividingBy: 60.0)

                let delay = min(5.0, max(0.05, remaining))

                do {
                    try await Task.sleep(
                        nanoseconds: UInt64(delay * 1_000_000_000)
                    )
                } catch {
                    break
                }
            }
        }
    }
}
