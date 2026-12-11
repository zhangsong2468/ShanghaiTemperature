import SwiftUI
import AppKit
import Combine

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
    @Published fileprivate var current: NatureSpecies?
    private var lastMinute: Int64?
    private var recent: [String] = []
    private let tierWeights: [Double] = [35,20,15,10,7,5,3,2.5,1.5,1]
    private let categories = ["bird", "fish", "plant"]
    private let categoryWeights: [Double] = [45,20,35]

    private func pick<T>(_ items: [T], weights: [Double]) -> T? {
        let sum = weights.reduce(0,+)
        guard sum > 0, items.count == weights.count else { return nil }
        var r = Double.random(in: 0..<sum)
        for (i,w) in weights.enumerated() where w > 0 {
            if r < w { return items[i] }
            r -= w
        }
        return items.last
    }

    @MainActor func advance(at date: Date) {
        let minute = Int64(floor(date.timeIntervalSince1970 / 60))
        guard minute != lastMinute else { return }
        let groups = NatureCatalog.shared.groups
        // If a tiny preview catalogue exhausts the 30-item history, release
        // the oldest entries one at a time rather than producing a blank row.
        var available: [String: [NatureSpecies]] = [:]
        while true {
            let excluded = Set(recent)
            available = groups.mapValues { $0.filter { !excluded.contains($0.id) } }
            if available.values.contains(where: { !$0.isEmpty }) || recent.isEmpty { break }
            recent.removeFirst()
        }
        let cw = zip(categories, categoryWeights).map { (available[$0.0]?.isEmpty == false) ? $0.1 : 0 }
        guard let category = pick(categories, weights: cw), let candidates = available[category] else { return }
        let byTier = Dictionary(grouping: candidates, by: \.tier)
        let tiers = Array(1...10)
        let tw = tiers.map { byTier[$0]?.isEmpty == false ? tierWeights[$0-1] : 0 }
        guard let tier = pick(tiers, weights: tw), let pool = byTier[tier],
              let selected = pick(pool, weights: pool.map { $0.weight(at: date) }) else { return }
        lastMinute = minute
        recent.append(selected.id)
        if recent.count > 30 { recent.removeFirst(recent.count - 30) }
        current = selected
    }
}

struct NatureSpeciesLine: View {
    @ObservedObject var rotation: NatureRotation
    @AppStorage("nature.showColorPhotos") private var showColorPhotos = false
    @State private var showCredits = false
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
            if let species = rotation.current, let art = NatureCatalog.shared.art[species.id], let url = URL(string: art.source) {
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
    }

    private var tooltip: String {
        guard let s = rotation.current else { return "本地自然物种词典" }
        // Imported records without editorial notes contain only category and region.
        // Do not surface that collection metadata as a species description.
        let description = s.description.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = ["鸟类", "辐鳍鱼类", "鱼类", "植物"]
        let separators = ["；", ";", "：", ":"]
        let isCollectionNote = prefixes.contains { prefix in
            separators.contains { separator in description.hasPrefix(prefix + separator) }
        } && !s.region.isEmpty && description.contains(s.region)
        if description.isEmpty || isCollectionNote { return s.title }
        return s.title + "\n" + description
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
            Text("共 \(catalog.art.count) 种专属图片。灰色轮廓及彩色缩略图沿用原图授权。")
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
                                        Link("原始图片", destination: url)
                                    }
                                    if let address = entry.licenseURL, let url = URL(string: address), url.scheme == "https" {
                                        Link(entry.license.uppercased(), destination: url)
                                    }
                                }
                                if let changes = entry.changes { Text(changes).foregroundStyle(.secondary) }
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
