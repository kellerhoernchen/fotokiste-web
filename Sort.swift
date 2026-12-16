import SwiftUI
import Photos
import Vision
import CoreLocation

// MARK: - Bildanalyse

struct Analysis {
    var hash: UInt64
    var lap: Double        // Schärfe (Laplace-Varianz)
    var mean: Double       // Helligkeit 0…1
    var std: Double        // Kontrast
    var aesthetic: Double? // -1…1 (ab iOS 18)
    var utility: Bool      // Beleg, Dokument, Notiz (ab iOS 18)
    var faceQ: Double?     // Qualität des besten Gesichts 0…1
    var fileName: String? = nil
    var chat: String? = nil      // WhatsApp, Signal, Telegram, Threema
    var nameDate: Date? = nil    // Datum aus dem Dateinamen
}

enum Analyzer {
    static func gray(_ cg: CGImage, _ w: Int, _ h: Int) -> [UInt8]? {
        guard w > 0, h > 0 else { return nil }
        var px = [UInt8](repeating: 0, count: w * h)
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? px : nil
    }

    static func dhash(_ cg: CGImage) -> UInt64 {
        guard let g = gray(cg, 9, 8) else { return 0 }
        var h: UInt64 = 0
        var bit: UInt64 = 0
        for y in 0..<8 {
            for x in 0..<8 {
                if g[y * 9 + x] > g[y * 9 + x + 1] { h |= (UInt64(1) << bit) }
                bit += 1
            }
        }
        return h
    }

    static func ham(_ a: UInt64, _ b: UInt64) -> Int { (a ^ b).nonzeroBitCount }

    static func laplace(_ g: [UInt8], _ w: Int, _ h: Int) -> Double {
        guard w > 2, h > 2 else { return 0 }
        var m = 0.0, m2 = 0.0, c = 0.0
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let p = y * w + x
                let v = 4 * Double(g[p]) - Double(g[p - 1]) - Double(g[p + 1]) - Double(g[p - w]) - Double(g[p + w])
                m += v; m2 += v * v; c += 1
            }
        }
        return c > 0 ? m2 / c - (m / c) * (m / c) : 0
    }

    static func analyze(_ img: UIImage) -> Analysis? {
        guard let cg = img.cgImage else { return nil }
        let ar = Double(cg.width) / Double(max(1, cg.height))
        let W = 160, H = max(3, Int(Double(W) / ar))
        guard let g = gray(cg, W, H) else { return nil }
        var sum = 0.0, sum2 = 0.0
        for v in g { let d = Double(v) / 255; sum += d; sum2 += d * d }
        let n = Double(g.count)
        let mean = sum / n
        let std = (max(0, sum2 / n - mean * mean)).squareRoot()

        var aesthetic: Double? = nil
        var utility = false
        var faceQ: Double? = nil
        let handler = VNImageRequestHandler(cgImage: cg, orientation: img.imageOrientation.cgOrientation, options: [:])
        let faces = VNDetectFaceCaptureQualityRequest()
        var requests: [VNRequest] = [faces]
        var aesReq: VNRequest? = nil
        if #available(iOS 18.0, *) {
            let r = VNCalculateImageAestheticsScoresRequest()
            requests.append(r)
            aesReq = r
        }
        try? handler.perform(requests)
        if let obs = faces.results, !obs.isEmpty {
            faceQ = obs.compactMap { $0.faceCaptureQuality }.map { Double($0) }.max()
        }
        if #available(iOS 18.0, *), let r = aesReq as? VNCalculateImageAestheticsScoresRequest, let o = (r.results as? [VNImageAestheticsScoresObservation])?.first {
            aesthetic = Double(o.overallScore)
            utility = o.isUtility
        }
        return Analysis(hash: dhash(cg), lap: laplace(g, W, H), mean: mean, std: std,
                        aesthetic: aesthetic, utility: utility, faceQ: faceQ)
    }
}

// MARK: - Modell

enum Flag: String, CaseIterable, Hashable {
    case doppelt = "Doppelt"
    case screenshot = "Screenshot"
    case beleg = "Beleg/Dokument"
    case unscharf = "Unscharf"
    case aehnlich = "Ähnlich"
    case auswahl = "Über dem Tageslimit"
}

enum Strength: String, CaseIterable, Identifiable {
    case locker = "Locker", mittel = "Mittel", streng = "Streng"
    var id: String { rawValue }
    var perDay: Int {
        switch self {
        case .locker: return 0
        case .mittel: return 10
        case .streng: return 4
        }
    }
    var hint: String {
        switch self {
        case .locker: return "Alle guten Fotos"
        case .mittel: return "Höchstens 10 pro Tag"
        case .streng: return "Höchstens 4 pro Tag"
        }
    }
}

struct Item: Identifiable {
    let asset: PHAsset
    let date: Date
    var a: Analysis
    var score = 0.0
    var flags: Set<Flag> = []
    var group: Int? = nil
    var groupBest = false
    var keep = false
    var manual: Bool? = nil
    var trip: Int? = nil
    var id: String { asset.localIdentifier }
}

struct Trip: Identifiable {
    let id: Int
    var name: String
    let start: Date
    let end: Date
    var count: Int
}

enum SortTab: String, CaseIterable, Identifiable {
    case keep = "Vorschläge", out = "Aussortiert", groups = "Ähnliche", doppelt = "Doppelte", screens = "Screenshots & Belege", unscharf = "Unscharf", chats = "Aus Chats"
    var id: String { rawValue }
    var hint: String {
        switch self {
        case .keep: return "Die Keeper-Vorschläge. Antippen nimmt ein Foto aus der Auswahl. Lange drücken zeigt es groß."
        case .out: return "Nicht ausgewählt. Antippen nimmt ein Foto doch mit."
        case .groups: return "Fast gleiche Fotos. Tipp auf das schönste, dann bleibt nur das."
        case .doppelt: return "Gleiche Fotos, z. B. aus WhatsApp. Behalten wird das bessere."
        case .screens: return "Screenshots, Quittungen und abfotografierte Dokumente."
        case .unscharf: return "Verwackelt oder unscharf. Kurz prüfen, ob ein Lieblingsfoto dabei ist."
        case .chats: return "Bilder aus WhatsApp, Signal, Telegram und Threema. Ihr Datum stammt aus dem Dateinamen. Doppelte deiner eigenen Fotos sind schon aussortiert."
        }
    }
}

@MainActor
final class SortModel: ObservableObject {
    @Published var years: [PhotoLib.YearCount] = []
    @Published var year: Int?
    @Published var strength: Strength = .mittel { didSet { if !items.isEmpty { classify() } } }
    @Published var items: [Item] = []
    @Published var videos: [PHAsset] = []
    @Published var trips: [Trip] = []
    @Published var running = false
    @Published var progress = 0.0
    @Published var status = ""
    private var task: Task<Void, Never>?
    private let memKey = "fotokiste.manual"
    private var memory: [String: Bool] = UserDefaults.standard.dictionary(forKey: "fotokiste.manual") as? [String: Bool] ?? [:]

    var keepers: [PHAsset] { items.filter { $0.keep }.map { $0.asset } }

    func loadYears() async {
        let y = await Task.detached(priority: .userInitiated) { PhotoLib.yearCounts() }.value
        years = y
    }

    func reset() { task?.cancel(); items = []; trips = []; videos = []; year = nil }

    func cancel() { task?.cancel() }

    func start(year: Int) {
        let cal = Calendar.current
        guard let from = cal.date(from: DateComponents(year: year, month: 1, day: 1)),
              let to = cal.date(from: DateComponents(year: year + 1, month: 1, day: 1)) else { return }
        self.year = year
        running = true
        progress = 0
        status = "Fotos werden geladen …"
        let assets = PhotoLib.fetch(.image, from: from, to: to)
        videos = PhotoLib.fetch(.video, from: from, to: to)
        task = Task {
            var results = [Analysis?](repeating: nil, count: assets.count)
            let total = assets.count
            var done = 0
            let started = Date()
            await withTaskGroup(of: (Int, Analysis?).self) { group in
                var next = 0
                let limit = min(4, total)
                while next < limit {
                    let a = assets[next], i = next
                    group.addTask { let r = await SortModel.analyze(a); return (i, r) }
                    next += 1
                }
                while let (i, res) = await group.next() {
                    results[i] = res
                    done += 1
                    if done % 8 == 0 || done == total {
                        progress = Double(done) / Double(max(1, total))
                        let el = Date().timeIntervalSince(started)
                        let rest = done > 0 ? el / Double(done) * Double(total - done) : 0
                        status = "\(done) von \(total) Fotos angesehen" + (done > 20 ? " · noch ca. \(Int(rest / 60) + 1) Min." : "")
                    }
                    if Task.isCancelled { group.cancelAll(); break }
                    if next < total {
                        let a = assets[next], j = next
                        group.addTask { let r = await SortModel.analyze(a); return (j, r) }
                        next += 1
                    }
                }
            }
            var list: [Item] = []
            for (k, r) in results.enumerated() {
                if let r { list.append(Item(asset: assets[k], date: r.nameDate ?? assets[k].creationDate ?? from, a: r)) }
            }
            items = list
            classify()
            computeTrips()
            running = false
        }
    }

    /// Erkennt Bilder aus Messengern am Dateinamen und liest das Datum daraus
    nonisolated static func chatInfo(_ name: String) -> (String?, Date?) {
        func match(_ pattern: String) -> [String]? {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let m = re.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) else { return nil }
            return (0..<m.numberOfRanges).map { i in
                guard let r = Range(m.range(at: i), in: name) else { return "" }
                return String(name[r])
            }
        }
        func date(_ y: String, _ mo: String, _ d: String, _ h: String = "12", _ mi: String = "0", _ s: String = "0") -> Date? {
            guard let yy = Int(y), let mm = Int(mo), let dd = Int(d), (1...12).contains(mm), (1...31).contains(dd), yy > 1990 else { return nil }
            return Calendar.current.date(from: DateComponents(year: yy, month: mm, day: dd, hour: Int(h) ?? 12, minute: Int(mi) ?? 0, second: Int(s) ?? 0))
        }
        if let g = match("^(?:IMG|VID)-(\\d{4})(\\d{2})(\\d{2})-WA\\d+") { return ("WhatsApp", date(g[1], g[2], g[3])) }
        if let g = match("WhatsApp (?:Image|Video|Bild) (\\d{4})-(\\d{2})-(\\d{2}) (?:at|um) (\\d{1,2})[.:](\\d{2})[.:](\\d{2})") { return ("WhatsApp", date(g[1], g[2], g[3], g[4], g[5], g[6])) }
        if let g = match("^signal-(\\d{4})-(\\d{2})-(\\d{2})-(\\d{2})(\\d{2})(\\d{2})") { return ("Signal", date(g[1], g[2], g[3], g[4], g[5], g[6])) }
        if let g = match("^signal-(\\d{4})-(\\d{2})-(\\d{2})") { return ("Signal", date(g[1], g[2], g[3])) }
        if let g = match("^photo_(\\d{4})-(\\d{2})-(\\d{2})_(\\d{2})-(\\d{2})-(\\d{2})") { return ("Telegram", date(g[1], g[2], g[3], g[4], g[5], g[6])) }
        if let g = match("^threema-(\\d{4})(\\d{2})(\\d{2})") { return ("Threema", date(g[1], g[2], g[3])) }
        return (nil, nil)
    }

    nonisolated static func analyze(_ asset: PHAsset) async -> Analysis? {
        guard let img = await PhotoLib.image(asset, size: CGSize(width: 360, height: 360), fill: false) else { return nil }
        guard var a = Analyzer.analyze(img) else { return nil }
        let name = PHAssetResource.assetResources(for: asset).first?.originalFilename
        a.fileName = name
        if let name { let (c, d) = chatInfo(name); a.chat = c; a.nameDate = d }
        return a
    }

    private func score(_ i: Item) -> Double {
        let a = i.a
        let sharp = min(1, max(0, log10(a.lap + 1) / 3.2))
        let expo = 1 - min(1, abs(a.mean - 0.5) * 2.2)
        let cont = min(1, a.std / 0.25)
        var s = 0.45 * sharp + 0.15 * expo + 0.1 * cont
        if let ae = a.aesthetic { s += 0.3 * ((ae + 1) / 2) } else { s += 0.15 }
        if let f = a.faceQ { s += 0.15 * f }
        if i.asset.isFavorite { s += 1 }
        return s
    }

    func classify() {
        var it = items
        for k in it.indices {
            it[k].flags = []; it[k].group = nil; it[k].groupBest = false
            it[k].score = score(it[k])
            if it[k].asset.mediaSubtypes.contains(.photoScreenshot) { it[k].flags.insert(.screenshot) }
            else if it[k].a.utility { it[k].flags.insert(.beleg) }
        }
        let laps = it.map { $0.a.lap }.sorted()
        let med = laps.isEmpty ? 100 : laps[laps.count / 2]
        let blurT = min(90, max(18, med * 0.2))
        for k in it.indices where it[k].flags.isEmpty && it[k].a.lap < blurT && !it[k].asset.isFavorite {
            it[k].flags.insert(.unscharf)
        }
        let order = it.indices.sorted { it[$0].date < it[$1].date }
        let n = order.count
        // Doppelte
        for x in 0..<n {
            let A = order[x]
            if it[A].flags.contains(.doppelt) { continue }
            var y = x + 1
            while y < n {
                let B = order[y]
                y += 1
                if n > 3000 && it[B].date.timeIntervalSince(it[A].date) > 3 * 86400 { break }
                if it[B].flags.contains(.doppelt) { continue }
                guard Analyzer.ham(it[A].a.hash, it[B].a.hash) <= 3, abs(it[A].asset.aspect - it[B].asset.aspect) < 0.03 else { continue }
                let loser: Int
                if (it[A].a.chat == nil) != (it[B].a.chat == nil) { loser = it[A].a.chat != nil ? A : B }
                else if abs(it[A].score - it[B].score) > 0.03 { loser = it[A].score < it[B].score ? A : B }
                else { loser = it[A].asset.pixelWidth * it[A].asset.pixelHeight <= it[B].asset.pixelWidth * it[B].asset.pixelHeight ? A : B }
                if it[loser].asset.isFavorite { continue }
                it[loser].flags.insert(.doppelt)
                if loser == A { break }
            }
        }
        // Ähnliche Serien
        var groups: [[Int]] = []
        var last: Int? = nil
        for k in order {
            if it[k].flags.contains(.doppelt) || it[k].flags.contains(.screenshot) || it[k].flags.contains(.beleg) { continue }
            if let l = last, let g = groups.last, it[k].date.timeIntervalSince(it[l].date) <= 120,
               Analyzer.ham(it[k].a.hash, it[l].a.hash) <= 14 || Analyzer.ham(it[k].a.hash, it[g[0]].a.hash) <= 14 {
                groups[groups.count - 1].append(k)
            } else {
                groups.append([k])
            }
            last = k
        }
        var gid = 0
        for g in groups where g.count > 1 {
            gid += 1
            for k in g { it[k].group = gid }
            let cand = g.filter { !it[$0].flags.contains(.unscharf) }
            let pool = cand.isEmpty ? g : cand
            guard let best = pool.max(by: { it[$0].score < it[$1].score }) else { continue }
            it[best].groupBest = true
            for k in g where k != best && !it[k].flags.contains(.unscharf) && !it[k].asset.isFavorite {
                it[k].flags.insert(.aehnlich)
            }
        }
        // Tageslimit
        let lim = strength.perDay
        if lim > 0 {
            var days: [String: [Int]] = [:]
            let cal = Calendar.current
            for k in it.indices where it[k].flags.isEmpty {
                let c = cal.dateComponents([.year, .month, .day], from: it[k].date)
                days["\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)", default: []].append(k)
            }
            for (_, d) in days where d.count > lim {
                for k in d.sorted(by: { it[$0].score > it[$1].score }).dropFirst(lim) where !it[k].asset.isFavorite {
                    it[k].flags.insert(.auswahl)
                }
            }
        }
        for k in it.indices {
            if it[k].manual == nil { it[k].manual = memory[it[k].id] }
            it[k].keep = it[k].manual ?? it[k].flags.isEmpty
        }
        items = it
    }

    private func remember(_ ids: [String]) {
        for i in items where ids.contains(i.id) { memory[i.id] = i.keep }
        UserDefaults.standard.set(memory, forKey: memKey)
    }

    func toggle(_ id: String) {
        guard let k = items.firstIndex(where: { $0.id == id }) else { return }
        items[k].keep.toggle()
        items[k].manual = items[k].keep
        remember([id])
    }

    func chooseInGroup(_ id: String) {
        guard let k = items.firstIndex(where: { $0.id == id }), let g = items[k].group else { return }
        var changed: [String] = []
        for j in items.indices where items[j].group == g {
            items[j].keep = j == k
            items[j].manual = j == k
            changed.append(items[j].id)
        }
        remember(changed)
    }

    func setAll(_ ids: [String], keep: Bool) {
        let set = Set(ids)
        for j in items.indices where set.contains(items[j].id) {
            items[j].keep = keep
            items[j].manual = keep
        }
        remember(ids)
    }

    func list(_ tab: SortTab) -> [Item] {
        switch tab {
        case .keep: return items.filter { $0.keep }
        case .out: return items.filter { !$0.keep }
        case .groups: return items.filter { $0.group != nil }
        case .doppelt: return items.filter { $0.flags.contains(.doppelt) }
        case .screens: return items.filter { $0.flags.contains(.screenshot) || $0.flags.contains(.beleg) }
        case .unscharf: return items.filter { $0.flags.contains(.unscharf) }
        case .chats: return items.filter { $0.a.chat != nil }
        }
    }

    // MARK: Reisen

    func computeTrips() {
        var cells: [String: Int] = [:]
        for i in items { if let l = i.asset.location {
            cells["\(Int((l.coordinate.latitude * 4).rounded())),\(Int((l.coordinate.longitude * 4).rounded()))", default: 0] += 1
        } }
        trips = []
        for k in items.indices { items[k].trip = nil }
        guard let homeKey = cells.max(by: { $0.value < $1.value })?.key else { return }
        let parts = homeKey.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 2 else { return }
        let home = CLLocation(latitude: parts[0] / 4, longitude: parts[1] / 4)
        let far = items.indices.filter { k in
            guard let l = items[k].asset.location else { return false }
            return l.distance(from: home) > 60_000
        }.sorted { items[$0].date < items[$1].date }
        var clusters: [[Int]] = []
        for k in far {
            if let lastK = clusters.last?.last, items[k].date.timeIntervalSince(items[lastK].date) <= 36 * 3600 {
                clusters[clusters.count - 1].append(k)
            } else { clusters.append([k]) }
        }
        var id = 0
        for c in clusters where c.count >= 5 {
            id += 1
            let s = items[c.first!].date, e = items[c.last!].date
            let m = Calendar.current.component(.month, from: s)
            trips.append(Trip(id: id, name: "Reise im \(monthNames[m - 1])", start: s, end: e, count: c.count))
            for k in c { items[k].trip = id }
        }
        // Ortsnamen nachschlagen (braucht Internet, sonst bleibt der Monatsname)
        let firstLocs: [(Int, CLLocation)] = trips.compactMap { t in
            guard let k = items.firstIndex(where: { $0.trip == t.id }), let l = items[k].asset.location else { return nil }
            return (t.id, l)
        }
        Task {
            let geo = CLGeocoder()
            for (tid, loc) in firstLocs {
                if let p = try? await geo.reverseGeocodeLocation(loc, preferredLocale: Locale(identifier: "de_DE")).first,
                   let name = p.locality ?? p.administrativeArea ?? p.country,
                   let k = trips.firstIndex(where: { $0.id == tid }) {
                    trips[k].name = "Reise nach \(name)"
                }
            }
        }
    }

    // MARK: Aktionen

    /// Chat-Bilder, deren Mediathek-Datum vom Datum im Dateinamen abweicht
    var datesToFix: [Item] {
        items.filter { i in
            guard let d = i.a.nameDate, let c = i.asset.creationDate else { return false }
            return abs(d.timeIntervalSince(c)) > 86400
        }
    }

    /// Setzt bei Chat-Bildern das ursprüngliche Datum in der Mediathek
    func fixChatDates() async throws -> Int {
        let list = datesToFix
        guard !list.isEmpty else { return 0 }
        let pairs: [(PHAsset, Date)] = list.compactMap { i in i.a.nameDate.map { (i.asset, $0) } }
        try await PHPhotoLibrary.shared().performChanges {
            for (asset, d) in pairs { PHAssetChangeRequest(for: asset).creationDate = d }
        }
        await loadYears()
        return pairs.count
    }

    func saveAlbums(months: Bool, tripAlbums: Bool, chatAlbum: Bool = true) async throws -> Int {
        guard let y = year else { return 0 }
        let keep = items.filter { $0.keep }
        var albums: [String: [PHAsset]] = ["\(y) · Keeper": keep.map { $0.asset }]
        let cal = Calendar.current
        for i in keep {
            if tripAlbums, let t = i.trip, let trip = trips.first(where: { $0.id == t }) {
                albums["\(y) · \(trip.name)", default: []].append(i.asset)
            }
            if chatAlbum, let c = i.a.chat {
                albums["\(y) · Aus Chats (\(c))", default: []].append(i.asset)
            }
            if months {
                let m = cal.component(.month, from: i.date)
                albums[String(format: "%d-%02d %@", y, m, monthNames[m - 1]), default: []].append(i.asset)
            }
        }
        for (title, list) in albums.sorted(by: { $0.key < $1.key }) {
            try await PhotoLib.add(list, to: title)
        }
        return keep.count
    }

    func deletable(_ kinds: Set<Flag>, includeManual: Bool) -> [PHAsset] {
        items.filter { i in
            !i.keep && !i.asset.isFavorite && (!i.flags.isDisjoint(with: kinds) || (includeManual && i.manual == false))
        }.map { $0.asset }
    }

    func delete(_ assets: [PHAsset]) async throws {
        try await PhotoLib.delete(assets)
        let gone = Set(assets.map { $0.localIdentifier })
        items.removeAll { gone.contains($0.id) }
    }
}

// MARK: - Ansicht

struct SortView: View {
    @EnvironmentObject var sort: SortModel
    @State private var tab: SortTab = .keep
    @State private var detail: DetailRef?
    @State private var showDelete = false
    @State private var months = false
    @State private var tripAlbums = true
    @State private var chatAlbum = true
    @State private var confirmDates = false
    @State private var message: String?
    @State private var busy = false

    struct DetailRef: Identifiable { let id: String; let tab: SortTab }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if sort.running {
                        ProgressCard(title: "Fotos werden angesehen", status: sort.status, progress: sort.progress) { sort.cancel() }
                    } else if sort.items.isEmpty {
                        yearPicker
                    } else {
                        results
                    }
                }
                .padding()
            }
            .navigationTitle("Sortieren")
            .toolbar {
                if !sort.items.isEmpty && !sort.running {
                    Button("Anderes Jahr") { sort.reset() }
                }
            }
            .task { if sort.years.isEmpty { await sort.loadYears() } }
            .sheet(item: $detail) { d in
                DetailView(startId: d.id, ids: sort.list(d.tab).map { $0.id })
            }
            .sheet(isPresented: $showDelete) { DeleteSheet() }
            .alert("Fotokiste", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK") { message = nil }
            } message: { Text(message ?? "") }
        }
    }

    private var yearPicker: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Ein ganzes Jahr auf einmal").font(Theme.serif(26))
            Text("Die Fotokiste geht ein Jahr durch und schlägt die Keeper vor. Favoriten (♥) bleiben immer. Du prüfst und triffst die letzte Entscheidung.")
                .foregroundStyle(.secondary)
            Text("Wie streng?").font(.headline).padding(.top, 6)
            Picker("Strenge", selection: $sort.strength) {
                ForEach(Strength.allCases) { s in Text(s.rawValue).tag(s) }
            }.pickerStyle(.segmented)
            Text(sort.strength.hint).font(.caption).foregroundStyle(.secondary)
            Text("Welches Jahr?").font(.headline).padding(.top, 6)
            if sort.years.isEmpty {
                ProgressView("Mediathek wird gelesen …")
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                ForEach(sort.years) { y in
                    Button { sort.start(year: y.year) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(String(y.year)).font(Theme.serif(24))
                            Text("\(y.photos) Fotos · \(y.videos) Videos").font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var results: some View {
        let shown = sort.list(tab)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                stat(sort.items.count, "angesehen")
                stat(sort.keepers.count, "Keeper")
                stat(sort.items.filter { !$0.keep }.count, "aussortiert")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(SortTab.allCases) { t in
                        Button { tab = t } label: {
                            Text("\(t.rawValue) \(sort.list(t).count)")
                                .font(.subheadline)
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(Capsule().fill(t == tab ? Color.primary : Color(.secondarySystemBackground)))
                                .foregroundStyle(t == tab ? Color(.systemBackground) : Color.primary)
                        }.buttonStyle(.plain)
                    }
                }
            }
            Text(tab.hint).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Alle hier behalten") { sort.setAll(shown.map { $0.id }, keep: true) }
                Button("Alle hier aussortieren") { sort.setAll(shown.map { $0.id }, keep: false) }
            }.buttonStyle(.bordered).font(.caption)

            if shown.isEmpty {
                Text("Hier ist nichts.").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(30)
            } else if tab == .groups {
                let groups = Dictionary(grouping: shown, by: { $0.group ?? 0 }).sorted { $0.key < $1.key }
                ForEach(groups, id: \.key) { entry in
                    let g = entry.value
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(germanDate(g.first?.date)) · \(g.count) ähnliche Fotos").font(.caption).foregroundStyle(.secondary)
                        grid(g, group: true)
                    }.card()
                }
            } else {
                grid(shown, group: false)
            }
            actions
        }
    }

    private func stat(_ n: Int, _ label: String) -> some View {
        VStack(alignment: .leading) {
            Text("\(n)").font(Theme.serif(24))
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
    }

    private func grid(_ list: [Item], group: Bool) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 4)], spacing: 4) {
            ForEach(list) { i in
                SquareThumb(asset: i.asset)
                    .opacity(i.keep ? 1 : 0.4)
                    .overlay(alignment: .topTrailing) {
                        Image(systemName: i.keep ? "checkmark.circle.fill" : "circle")
                            .font(.title3).foregroundStyle(i.keep ? Theme.accent : .white)
                            .background(Circle().fill(.white.opacity(i.keep ? 1 : 0.3))).padding(5)
                    }
                    .overlay(alignment: .bottomLeading) {
                        if let f = i.flags.first {
                            Text(f.rawValue).font(.system(size: 10, weight: .medium)).lineLimit(1)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(.black.opacity(0.65))).foregroundStyle(.white).padding(4)
                        } else if let c = i.a.chat {
                            Text(c).font(.system(size: 10, weight: .medium)).lineLimit(1)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color(red: 0.15, green: 0.55, blue: 0.4).opacity(0.85))).foregroundStyle(.white).padding(4)
                        } else if i.asset.isFavorite {
                            Image(systemName: "heart.fill").foregroundStyle(.white).shadow(radius: 2).padding(5)
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        if group && i.groupBest {
                            Text("Vorschlag").font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Theme.accent)).foregroundStyle(.white).padding(4)
                        }
                    }
                    .onTapGesture { group ? sort.chooseInGroup(i.id) : sort.toggle(i.id) }
                    .contextMenu {
                        Button { detail = DetailRef(id: i.id, tab: tab) } label: { Label("Groß ansehen", systemImage: "arrow.up.left.and.arrow.down.right") }
                        Button { sort.toggle(i.id) } label: { Label(i.keep ? "Aussortieren" : "Behalten", systemImage: i.keep ? "xmark" : "checkmark") }
                    }
            }
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !sort.trips.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Reisen").font(.headline)
                    ForEach($sort.trips) { $t in
                        VStack(alignment: .leading, spacing: 2) {
                            TextField("Name", text: $t.name).textFieldStyle(.roundedBorder)
                            Text("\(germanDate(t.start)) bis \(germanDate(t.end)) · \(t.count) Fotos").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }.card()
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("Keeper in Alben sichern").font(.headline)
                Text("Legt im Ordner „Fotokiste“ ein Album mit allen Keepern an. Deine Fotos werden dabei nicht kopiert, sie erscheinen nur zusätzlich im Album.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Zusätzlich ein Album pro Monat", isOn: $months)
                Toggle("Reisen als eigene Alben", isOn: $tripAlbums)
                Toggle("Chat-Bilder als eigenes Album", isOn: $chatAlbum)
                Button {
                    busy = true
                    Task {
                        do { let n = try await sort.saveAlbums(months: months, tripAlbums: tripAlbums, chatAlbum: chatAlbum); message = "\(n) Keeper sind jetzt im Ordner „Fotokiste“ in der Fotos-App." }
                        catch { message = error.localizedDescription }
                        busy = false
                    }
                } label: {
                    HStack { if busy { ProgressView() }; Text("Alben anlegen") }.frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).disabled(busy)
            }.card()
            if !sort.datesToFix.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Datum von Chat-Bildern retten").font(.headline)
                    Text("\(sort.datesToFix.count) Bilder aus WhatsApp & Co. tragen in deiner Mediathek das Datum, an dem du sie gespeichert hast. Ihr Dateiname verrät aber, wann sie wirklich entstanden sind. Die Fotokiste kann das richtige Datum eintragen, dann rutschen sie in der Fotos-App an die richtige Stelle.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button { confirmDates = true } label: { Text("Ursprüngliches Datum eintragen").frame(maxWidth: .infinity) }
                        .buttonStyle(.bordered)
                }.card()
                .confirmationDialog("Datum von \(sort.datesToFix.count) Bildern ändern?", isPresented: $confirmDates, titleVisibility: .visible) {
                    Button("Datum eintragen") {
                        Task {
                            do { let n = try await sort.fixChatDates(); message = "\(n) Bilder haben jetzt ihr ursprüngliches Datum. Bilder aus anderen Jahren findest du beim Sortieren dieser Jahre." }
                            catch { message = "Nicht geändert: \(error.localizedDescription)" }
                        }
                    }
                } message: { Text("Nur das Datum in der Mediathek ändert sich, das Bild selbst nicht. iOS fragt noch einmal nach.") }
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("Aufräumen").font(.headline)
                Text("Lösche Doppelte, Screenshots und unscharfe Fotos aus deiner Mediathek. Sie landen 30 Tage lang unter „Zuletzt gelöscht“. Favoriten werden nie gelöscht.")
                    .font(.caption).foregroundStyle(.secondary)
                Button(role: .destructive) { showDelete = true } label: {
                    Text("Aussortiertes löschen …").frame(maxWidth: .infinity)
                }.buttonStyle(.bordered)
            }.card()
        }
    }
}

struct DeleteSheet: View {
    @EnvironmentObject var sort: SortModel
    @Environment(\.dismiss) private var dismiss
    @State private var kinds: Set<Flag> = [.doppelt, .unscharf, .screenshot]
    @State private var manual = false
    @State private var confirm = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach([Flag.doppelt, .screenshot, .beleg, .unscharf, .aehnlich, .auswahl], id: \.self) { f in
                        let n = sort.items.filter { !$0.keep && !$0.asset.isFavorite && $0.flags.contains(f) }.count
                        Toggle("\(f.rawValue) (\(n))", isOn: Binding(get: { kinds.contains(f) }, set: { on in if on { kinds.insert(f) } else { kinds.remove(f) } }))
                    }
                    Toggle("Von dir abgewählte Fotos", isOn: $manual)
                } header: {
                    Text("Was soll weg?")
                } footer: {
                    Text("Nur Fotos, die gerade nicht behalten werden. iOS fragt danach noch einmal nach. Alles bleibt 30 Tage unter „Zuletzt gelöscht“.")
                }
                Section {
                    let n = sort.deletable(kinds, includeManual: manual).count
                    Button(role: .destructive) { confirm = true } label: { Text("\(n) Fotos löschen") }.disabled(n == 0)
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Aufräumen")
            .toolbar { Button("Fertig") { dismiss() } }
            .confirmationDialog("Wirklich löschen?", isPresented: $confirm, titleVisibility: .visible) {
                Button("Löschen", role: .destructive) {
                    let list = sort.deletable(kinds, includeManual: manual)
                    Task {
                        do { try await sort.delete(list); dismiss() }
                        catch { self.error = "Nicht gelöscht: \(error.localizedDescription)" }
                    }
                }
            } message: { Text("Die Fotos kommen in „Zuletzt gelöscht“ und können dort 30 Tage lang wiederhergestellt werden.") }
        }
    }
}

struct DetailView: View {
    @EnvironmentObject var sort: SortModel
    @Environment(\.dismiss) private var dismiss
    let startId: String
    let ids: [String]
    @State private var current: String = ""

    var body: some View {
        NavigationStack {
            TabView(selection: $current) {
                ForEach(ids, id: \.self) { id in
                    if let i = sort.items.first(where: { $0.id == id }) {
                        AssetImage(asset: i.asset, size: 900, fill: false)
                            .background(Color.black)
                            .tag(id)
                    }
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .background(Color.black)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Schließen") { dismiss() } }
                ToolbarItem(placement: .bottomBar) {
                    if let i = sort.items.first(where: { $0.id == current }) {
                        HStack {
                            Text("\(germanDate(i.date))\(i.flags.isEmpty ? "" : " · " + i.flags.map { $0.rawValue }.joined(separator: ", "))")
                                .font(.caption)
                            Spacer()
                            Button(i.keep ? "✓ Wird behalten" : "Behalten") { sort.toggle(i.id) }
                                .buttonStyle(.borderedProminent).tint(i.keep ? Theme.accent : .gray)
                        }
                    }
                }
            }
        }
        .onAppear { current = startId }
    }
}
