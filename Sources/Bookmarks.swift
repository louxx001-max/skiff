import SwiftUI
import WebKit
import LocalAuthentication

struct Bookmark: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String
    var url: URL
    /// Kept in the Face ID–locked section, opened in private tabs, never on the start page.
    var isPrivate = false
    /// Lower-case category tags, used to filter and search the private grid.
    var tags: [String] = []
    /// Set once the site name and page keywords have been added as tags.
    var autoTagged = false
    /// The page is gone (404, redirected to the site's home page, or says the video was removed).
    var dead = false

    init(title: String, url: URL, isPrivate: Bool = false) {
        self.title = title
        self.url = url
        self.isPrivate = isPrivate
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        url = try c.decode(URL.self, forKey: .url)
        isPrivate = try c.decodeIfPresent(Bool.self, forKey: .isPrivate) ?? false
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        autoTagged = try c.decodeIfPresent(Bool.self, forKey: .autoTagged) ?? false
        dead = try c.decodeIfPresent(Bool.self, forKey: .dead) ?? false
    }

    /// True when every word of the query appears in the title, site or tags.
    func matches(_ query: String) -> Bool {
        let haystack = ([title, url.host ?? "", dead ? "unavailable" : ""] + tags).joined(separator: " ").lowercased()
        return query.lowercased().split(separator: " ").allSatisfy { haystack.contains($0) }
    }
}

/// Preview stills for private bookmarks, stored on-device with file protection.
enum Thumbs {
    static let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    static func file(_ id: UUID) -> URL { dir.appendingPathComponent(id.uuidString + ".jpg") }
    static func exists(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: file(id).path) }
    static func load(_ id: UUID) -> UIImage? { UIImage(contentsOfFile: file(id).path) }
    static func delete(_ id: UUID) { try? FileManager.default.removeItem(at: file(id)) }

    /// True for screenshots that came out flat (white/black page) or heavily blurred (age gate).
    static func looksBlank(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage else { return true }
        let w = 96, h = 54
        var px = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let values = px.map(Double.init)
        let mean = values.reduce(0, +) / Double(values.count)
        let spread = (values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(values.count)).squareRoot()
        var edges = 0.0
        for y in 0..<h { for x in 0..<(w - 1) { edges += abs(values[y * w + x] - values[y * w + x + 1]) } }
        edges /= Double(h * (w - 1))
        return spread < 10 || edges < 3
    }

    static func save(_ image: UIImage, for id: UUID) {
        let width: CGFloat = 480
        let scale = min(1, width / max(image.size.width, 1))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        try? small.jpegData(compressionQuality: 0.75)?.write(to: file(id), options: .completeFileProtection)
    }
}

final class BookmarkStore: ObservableObject {
    @Published var items: [Bookmark] = [] { didSet { save() } }
    /// Bumped when a thumbnail file changes so grid cells reload it.
    @Published var thumbVersion = 0
    /// Pages still being fetched; shown as a progress line on the private grid.
    @Published var pendingFetches = 0
    /// Ids already tried this launch, so pages without a preview aren't retried in a loop.
    private var attempted: Set<UUID> = []
    private let key = "bookmarks"
    // Ephemeral: page fetches for titles/previews leave no cookies or cache behind.
    private let session = URLSession(configuration: .ephemeral)

    /// Bookmarks live in a file encrypted whenever the phone is locked (moved out of UserDefaults).
    private static let file = Thumbs.dir.deletingLastPathComponent().appendingPathComponent("bookmarks.json")

    init() {
        defer {
            PageRenderer.shared.onResult = { [weak self] id, result in self?.applyRendered(id, result) }
        }
        if let data = try? Data(contentsOf: Self.file),
           let saved = try? JSONDecoder().decode([Bookmark].self, from: data) {
            items = saved
        } else if let data = UserDefaults.standard.data(forKey: key),
                  let saved = try? JSONDecoder().decode([Bookmark].self, from: data) {
            items = saved
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            items = [
                ("Google", "https://www.google.com"), ("YouTube", "https://m.youtube.com"),
                ("Reddit", "https://www.reddit.com"), ("Wikipedia", "https://en.m.wikipedia.org"),
                ("ESPN", "https://www.espn.com"), ("GitHub", "https://github.com"),
            ].map { Bookmark(title: $0, url: URL(string: $1)!) }
        }
    }

    var regular: [Bookmark] { items.filter { !$0.isPrivate } }
    var hidden: [Bookmark] { items.filter { $0.isPrivate } }

    func contains(_ url: URL?) -> Bool { find(url) != nil }

    /// Adds the page, or removes it if it's already saved. Returns the new bookmark when one was added.
    @discardableResult
    func toggle(title: String, url: URL, isPrivate: Bool = false) -> Bookmark? {
        if let i = find(url) {
            remove(items[i])
            return nil
        }
        let b = Bookmark(title: title.isEmpty ? (url.host ?? url.absoluteString) : title, url: url, isPrivate: isPrivate)
        items.append(b)
        if isPrivate { fetchDetails([b.id], titles: false) }
        return b
    }

    func remove(_ b: Bookmark) {
        items.removeAll { $0.id == b.id }
        Thumbs.delete(b.id)
    }

    /// Private-bookmark tags, most used first.
    var privateTags: [String] {
        let counts = hidden.flatMap(\.tags).reduce(into: [:]) { $0[$1, default: 0] += 1 }
        return counts.keys.sorted { (counts[$0]!, $1) > (counts[$1]!, $0) }
    }

    static func parseTags(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    func setTags(_ tags: [String], for id: UUID) {
        if let i = items.firstIndex(where: { $0.id == id }) { items[i].tags = tags }
    }

    func addTags(_ tags: [String], to ids: Set<UUID>) {
        for i in items.indices where ids.contains(items[i].id) {
            items[i].tags += tags.filter { !items[i].tags.contains($0) }
        }
    }

    func remove(ids: Set<UUID>) {
        items.removeAll { ids.contains($0.id) }
        ids.forEach(Thumbs.delete)
    }

    func rename(_ b: Bookmark, to title: String) {
        if let i = items.firstIndex(where: { $0.id == b.id }) { items[i].title = title }
    }

    /// Fetches whatever private bookmarks are still missing (preview, auto tags, title),
    /// e.g. after an update or relaunch interrupted an import. Tried once per launch.
    func fetchMissingPreviews() {
        let checkKey = "privateCheckVersion"
        if UserDefaults.standard.integer(forKey: checkKey) < 2 {
            UserDefaults.standard.set(2, forKey: checkKey)
            // Earlier builds flagged links dead on weaker evidence and kept blank/blurred
            // screenshots; clear both and look again.
            for i in items.indices where items[i].isPrivate { items[i].dead = false }
            let ids = hidden.map(\.id)
            Task.detached(priority: .utility) {
                let bad = ids.filter { id in Thumbs.load(id).map(Thumbs.looksBlank) ?? false }
                await MainActor.run {
                    bad.forEach(Thumbs.delete)
                    self.thumbVersion += 1
                    self.attempted.subtract(bad)
                    self.fetchMissingPreviews()
                }
            }
        }
        let missing = hidden.filter { !$0.dead && (!Thumbs.exists($0.id) || !$0.autoTagged) && !attempted.contains($0.id) }
        fetchDetails(missing.map(\.id), titles: false)
    }

    /// Saves a screenshot as the preview unless the page's own preview image already arrived.
    func setFallbackThumb(_ image: UIImage, for id: UUID) {
        guard !Thumbs.exists(id) else { return }
        Thumbs.save(image, for: id)
        thumbVersion += 1
    }

    /// Adds every link found in pasted text. Returns (added, skipped as duplicates).
    func importLinks(from text: String, isPrivate: Bool) -> (Int, Int) {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(text.startIndex..., in: text)
        let urls = (detector?.matches(in: text, range: range) ?? []).compactMap(\.url)
            .filter { ["http", "https"].contains($0.scheme?.lowercased() ?? "") }
        var added: [Bookmark] = []
        var skipped = 0
        for url in urls {
            if contains(url) || added.contains(where: { Self.same($0.url, url) }) { skipped += 1; continue }
            added.append(Bookmark(title: url.host ?? url.absoluteString, url: url, isPrivate: isPrivate))
        }
        items.append(contentsOf: added)
        fetchDetails(added.map(\.id), titles: true, previews: isPrivate)
        return (added.count, skipped)
    }

    /// Fetches page titles and, for private bookmarks, the page's preview image (og:image)
    /// and auto tags. Titles still equal to the bare host are always filled in. An existing
    /// preview is only replaced when `force` is set (Reload Preview).
    func fetchDetails(_ ids: [UUID], titles: Bool, previews: Bool = true, force: Bool = false) {
        let targets = ids.compactMap { id in items.first { $0.id == id } }
        guard !targets.isEmpty else { return }
        attempted.formUnion(ids)
        pendingFetches += targets.count
        Task { @MainActor in
            for start in stride(from: 0, to: targets.count, by: 6) {
                let chunk = targets[start..<min(start + 6, targets.count)]
                await withTaskGroup(of: (UUID, Page?, UIImage?).self) { group in
                    for b in chunk {
                        let wantImage = previews && (force || !Thumbs.exists(b.id))
                        group.addTask { [session] in
                            let page = await BookmarkStore.fetchPage(b.url, session)
                            var image: UIImage?
                            if wantImage, let src = page?.image,
                               let (data, _) = try? await session.data(from: src) {
                                image = UIImage(data: data)
                            }
                            return (b.id, page, image)
                        }
                    }
                    for await (id, page, image) in group {
                        self.pendingFetches -= 1
                        guard let i = self.items.firstIndex(where: { $0.id == id }) else { continue }
                        // Blocked, script-built or image-less pages get a second try in a real web view.
                        if self.items[i].isPrivate, !(page?.dead ?? false),
                           page == nil || (image == nil && previews && (force || !Thumbs.exists(id))) {
                            self.pendingFetches += 1
                            PageRenderer.shared.enqueue(id, self.items[i].url)
                        }
                        if let page {
                            var b = self.items[i]
                            b.dead = page.dead
                            if let title = page.title, titles || b.title == b.url.host { b.title = title }
                            if b.isPrivate, !b.autoTagged {
                                b.tags += Self.autoTags(b.url, page.keywords).filter { !b.tags.contains($0) }
                                b.autoTagged = true
                            }
                            self.items[i] = b
                        }
                        if let image {
                            Thumbs.save(image, for: id)
                            self.thumbVersion += 1
                        }
                    }
                }
            }
        }
    }

    private func applyRendered(_ id: UUID, _ result: PageRenderer.Result) {
        pendingFetches = max(0, pendingFetches - 1)
        if let i = items.firstIndex(where: { $0.id == id }) {
            var b = items[i]
            if result.dead { b.dead = true }
            if let title = result.title, !title.isEmpty, b.title == b.url.host { b.title = title }
            // Always merge: the plain download may have only seen an age gate and tagged the site name.
            if !result.dead {
                b.tags += Self.autoTags(b.url, result.keywords).filter { !b.tags.contains($0) }
                b.autoTagged = true
            }
            items[i] = b
        }
        if let image = result.image, !Thumbs.looksBlank(image) {
            Thumbs.save(image, for: id)
            thumbVersion += 1
        }
    }

    var deadIDs: Set<UUID> { Set(hidden.filter(\.dead).map(\.id)) }

    struct Page {
        var dead = false
        var title: String?
        var image: URL?
        var keywords: [String]
    }

    private static let filler: Set<String> = [
        "porn", "porno", "sex", "xxx", "video", "videos", "free", "hd", "tube", "movie", "movies",
        "clip", "clips", "online", "watch", "new", "best", "hot", "full", "sexy", "adult", "mobile",
    ]

    /// Site name (xvideos.com → xvideos) plus up to six of the page's own tags/keywords.
    static func autoTags(_ url: URL, _ keywords: [String]) -> [String] {
        var tags: [String] = []
        let parts = (url.host ?? "").lowercased().split(separator: ".")
        if parts.count >= 2 { tags.append(String(parts[parts.count - 2])) }
        for k in keywords {
            let t = k.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard (3...24).contains(t.count), !filler.contains(t), !tags.contains(t), !t.contains("/") else { continue }
            tags.append(t)
            if tags.count >= 7 { break }
        }
        return tags
    }

    private static func fetchPage(_ url: URL, _ session: URLSession) async -> Page? {
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
                     forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: req) else { return nil }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if [404, 410].contains(status) { return Page(dead: true, keywords: []) }
        guard (200..<400).contains(status) else { return nil }  // bot check / age gate: try the web view
        // A video link that lands on the site's front page usually means the video was taken down.
        let head = data.prefix(400_000)
        guard let html = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) else { return nil }
        // Only the page's own headline counts: "removed" text elsewhere (comments, other videos)
        // and redirects (often just an age gate) aren't proof.
        let headline = [#"<title[^>]*>([^<]+)</title>"#, #"<h1[^>]*>([^<]+)</h1>"#]
            .compactMap { firstCapture($0, in: html) }.joined(separator: " ")
        let gone = headline.range(of: PageRenderer.removedPattern, options: [.regularExpression, .caseInsensitive]) != nil
        // Every content="…" for property/name="<name>", in either attribute order.
        func metas(_ name: String) -> [String] {
            [
                #"<meta[^>]+(?:property|name)\s*=\s*["']\#(name)["'][^>]*content\s*=\s*["']([^"']+)["']"#,
                #"<meta[^>]+content\s*=\s*["']([^"']+)["'][^>]*(?:property|name)\s*=\s*["']\#(name)["']"#,
            ].flatMap { allCaptures($0, in: html) }
        }
        func meta(_ name: String) -> String? { metas(name).first }
        let title = (meta("og:title") ?? firstCapture(#"<title[^>]*>([^<]+)</title>"#, in: html))
            .map(decodeEntities)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let image = (meta("og:image") ?? meta("twitter:image"))
            .map(decodeEntities)
            .flatMap { URL(string: $0, relativeTo: url)?.absoluteURL }
        let keywords = (["og:video:tag", "video:tag", "article:tag"].flatMap(metas)
            + (meta("keywords")?.split(separator: ",").map(String.init) ?? []))
            .map(decodeEntities)
        return Page(dead: gone, title: title?.isEmpty == false ? title : nil, image: image, keywords: keywords)
    }

    private static func allCaptures(_ pattern: String, in s: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap {
            Range($0.range(at: 1), in: s).map { String(s[$0]) }
        }
    }

    private static func firstCapture(_ pattern: String, in s: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }

    private static func decodeEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&#039;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
    }

    private func find(_ url: URL?) -> Int? {
        guard let url else { return nil }
        return items.firstIndex { Self.same($0.url, url) }
    }

    // Treat http/https, "www." and a trailing slash as the same page.
    private static func same(_ a: URL, _ b: URL) -> Bool {
        func key(_ u: URL) -> String {
            var s = (u.host ?? "").replacingOccurrences(of: "www.", with: "") + u.path
            if s.hasSuffix("/") { s.removeLast() }
            return s + (u.query.map { "?" + $0 } ?? "")
        }
        return key(a) == key(b)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: Self.file, options: [.atomic, .completeFileProtection])
        }
    }
}

/// Site icon loaded from the site itself (apple-touch-icon, then favicon.ico), so no
/// third party learns which sites are bookmarked. Falls back to the first letter.
struct Favicon: View {
    let url: URL
    var size: CGFloat = 28
    @State private var attempt = 0

    private var candidates: [URL] {
        guard let host = url.host else { return [] }
        return ["apple-touch-icon.png", "favicon.ico"].compactMap { URL(string: "https://\(host)/\($0)") }
    }

    var body: some View {
        Group {
            if attempt < candidates.count {
                AsyncImage(url: candidates[attempt]) { phase in
                    switch phase {
                    case .success(let image): image.resizable().scaledToFit()
                    case .failure: letter.onAppear { attempt += 1 }
                    default: letter
                    }
                }
                .id(attempt)
            } else {
                letter
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.2))
    }

    private var letter: some View {
        Text(String((url.host ?? "?").replacingOccurrences(of: "www.", with: "").prefix(1)).uppercased())
            .font(.system(size: size * 0.5, weight: .bold))
            .foregroundStyle(.secondary)
    }
}


struct BookmarksView: View {
    @EnvironmentObject private var bookmarks: BookmarkStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    /// Opens a bookmark; the flag is true for private bookmarks, which open in a private tab.
    let open: (URL, Bool) -> Void
    @State private var showPrivate = false
    @State private var unlocked = false
    @State private var renaming: Bookmark?
    @State private var newTitle = ""
    @State private var importResult: String?
    @AppStorage("privateColumns") private var privateColumns = 1
    // Private grid: search, tag filter, multi-select.
    @State private var query = ""
    @State private var selecting = false
    @State private var selected: Set<UUID> = []
    @State private var tagging: Set<UUID>?
    @State private var tagText = ""
    @State private var confirmDelete = false
    @State private var confirmRemoveDead = false

    private var visible: [Bookmark] {
        query.isEmpty ? bookmarks.hidden : bookmarks.hidden.filter { $0.matches(query) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if !showPrivate {
                    regularList
                } else if unlocked {
                    privateGrid
                } else {
                    lockedView
                }
            }
            .safeAreaInset(edge: .top) {
                Picker("", selection: $showPrivate) {
                    Text("Bookmarks").tag(false)
                    Label("Private", systemImage: "lock.fill").tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.bottom, 6)
                .background(.bar)
            }
            .navigationTitle("Bookmarks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if !showPrivate {
                        EditButton()
                    } else if unlocked {
                        HStack(spacing: 16) {
                            Button(selecting ? "Cancel" : "Select") {
                                selecting.toggle()
                                selected = []
                            }
                            if !selecting {
                                Button { privateColumns = privateColumns == 1 ? 2 : 1 } label: {
                                    Image(systemName: privateColumns == 1 ? "square.grid.2x2" : "rectangle.grid.1x2")
                                }
                            }
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { dismiss() }.bold() }
                ToolbarItem(placement: .bottomBar) { bottomBar }
            }
            .alert(importResult ?? "", isPresented: Binding(get: { importResult != nil },
                                                            set: { if !$0 { importResult = nil } })) {
                Button("OK", role: .cancel) {}
            }
            .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newTitle)
                Button("Save") { if let r = renaming { bookmarks.rename(r, to: newTitle) } }
                Button("Cancel", role: .cancel) {}
            }
            .alert(tagAlertTitle, isPresented: Binding(get: { tagging != nil }, set: { if !$0 { tagging = nil } })) {
                TextField("e.g. favorites, blonde", text: $tagText)
                    .textInputAutocapitalization(.never)
                Button("Save", action: saveTags)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Separate tags with commas.")
            }
            .confirmationDialog("Delete \(selected.count) bookmark\(selected.count == 1 ? "" : "s")?",
                                isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    bookmarks.remove(ids: selected)
                    selected = []
                    selecting = false
                }
            }
        }
        .onChange(of: showPrivate) { if $0, !unlocked { unlock() } }
        .onChange(of: phase) { if $0 != .active { unlocked = false } }
        // Keep the private grid out of the app-switcher snapshot.
        .overlay {
            if showPrivate, phase != .active {
                Rectangle().fill(.ultraThickMaterial).ignoresSafeArea()
            }
        }
    }

    @ViewBuilder private var bottomBar: some View {
        if showPrivate, unlocked, selecting {
            HStack {
                Button("Tag \(selected.count)") { tagText = ""; tagging = selected }
                    .disabled(selected.isEmpty)
                Spacer()
                Button("Delete", role: .destructive) { confirmDelete = true }
                    .disabled(selected.isEmpty)
            }
        } else if !showPrivate || unlocked {
            PasteButton(payloadType: String.self) { strings in
                let (added, skipped) = bookmarks.importLinks(from: strings.joined(separator: "\n"),
                                                             isPrivate: showPrivate)
                importResult = "Added \(added) link\(added == 1 ? "" : "s")"
                    + (skipped > 0 ? ", skipped \(skipped) already saved" : "")
            }
            .labelStyle(.titleAndIcon)
        }
    }

    private var tagAlertTitle: String {
        guard let ids = tagging else { return "" }
        return ids.count == 1 ? "Tags" : "Add tags to \(ids.count)"
    }

    private func saveTags() {
        guard let ids = tagging else { return }
        let tags = BookmarkStore.parseTags(tagText)
        if ids.count == 1, let id = ids.first {
            bookmarks.setTags(tags, for: id)   // single item: replace
        } else {
            bookmarks.addTags(tags, to: ids)  // many: add
            selected = []
            selecting = false
        }
    }

    private var regularList: some View {
        List {
            ForEach(bookmarks.regular) { b in
                Button { open(b.url, false); dismiss() } label: {
                    HStack(spacing: 12) {
                        Favicon(url: b.url)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(b.title).foregroundStyle(.primary).lineLimit(1)
                            Text(b.url.host ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                .swipeActions(edge: .leading) {
                    Button("Rename") { newTitle = b.title; renaming = b }.tint(.blue)
                }
            }
            .onDelete { offsets in
                let list = bookmarks.regular
                offsets.map { list[$0] }.forEach(bookmarks.remove)
            }
            .onMove { from, to in
                // Reorder within the regular bookmarks, leaving private ones where they are.
                var list = bookmarks.regular
                list.move(fromOffsets: from, toOffset: to)
                bookmarks.items = list + bookmarks.hidden
            }
        }
        .overlay {
            if bookmarks.regular.isEmpty {
                Text("Tap ☆ in the address bar to save a page").foregroundStyle(.secondary)
            }
        }
    }

    private var privateGrid: some View {
        ScrollView {
            if !bookmarks.deadIDs.isEmpty {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("\(bookmarks.deadIDs.count) link\(bookmarks.deadIDs.count == 1 ? "" : "s") don't work anymore")
                        .font(.footnote)
                    Spacer()
                    Button("Review") { query = "unavailable" }.font(.footnote)
                    Button("Remove") { confirmRemoveDead = true }.font(.footnote.bold())
                }
                // On the banner itself: several dialogs/alerts on one view don't all fire.
                .alert("Remove \(bookmarks.deadIDs.count) links that no longer work?", isPresented: $confirmRemoveDead) {
                    Button("Remove", role: .destructive) {
                        bookmarks.remove(ids: bookmarks.deadIDs)
                        if query == "unavailable" { query = "" }
                    }
                    Button("Cancel", role: .cancel) {}
                }
                .padding(10)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 8)
                .padding(.top, 4)
            }
            if bookmarks.pendingFetches > 0 {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Loading previews… \(bookmarks.pendingFetches) left")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 8)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: privateColumns), spacing: 8) {
                ForEach(visible) { b in
                    Button {
                        if selecting {
                            if selected.contains(b.id) { selected.remove(b.id) } else { selected.insert(b.id) }
                        } else {
                            open(b.url, true)
                            dismiss()
                        }
                    } label: {
                        ThumbView(id: b.id, version: bookmarks.thumbVersion)
                            .overlay {
                                if b.dead {
                                    Text("Unavailable")
                                        .font(.caption.bold())
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(.red.opacity(0.85), in: Capsule())
                                        .foregroundStyle(.white)
                                }
                            }
                            .overlay(alignment: .bottomLeading) {
                                if !b.tags.isEmpty {
                                    Text(b.tags.joined(separator: " · "))
                                        .font(.caption2.bold())
                                        .lineLimit(1)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(.ultraThinMaterial, in: Capsule())
                                        .padding(6)
                                }
                            }
                            .overlay(alignment: .topTrailing) {
                                if selecting {
                                    Image(systemName: selected.contains(b.id) ? "checkmark.circle.fill" : "circle")
                                        .font(.title2)
                                        .foregroundStyle(.white, selected.contains(b.id) ? Color.accentColor : .black.opacity(0.3))
                                        .padding(8)
                                }
                            }
                            .opacity(selecting && !selected.contains(b.id) ? 0.7 : 1)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button { tagText = b.tags.joined(separator: ", "); tagging = [b.id] } label: {
                            Label("Tags", systemImage: "tag")
                        }
                        Button { bookmarks.fetchDetails([b.id], titles: false, force: true) } label: {
                            Label("Reload Preview", systemImage: "photo")
                        }
                        Button(role: .destructive) { bookmarks.remove(b) } label: { Label("Delete", systemImage: "trash") }
                    }
                }
            }
            .padding(8)
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search tags or titles")
        .onAppear { bookmarks.fetchMissingPreviews() }
        .overlay {
            if bookmarks.hidden.isEmpty {
                Text("Copy links, then tap Paste below.\nOr ★ a page in a private tab.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            } else if visible.isEmpty {
                Text("No matches").foregroundStyle(.secondary)
            }
        }
    }

    private var lockedView: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill").font(.largeTitle).foregroundStyle(.secondary)
            Button("Unlock", action: unlock).buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func unlock() {
        LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Show private bookmarks") { ok, _ in
            DispatchQueue.main.async { unlocked = ok }
        }
    }
}

struct ThumbView: View {
    let id: UUID
    let version: Int
    @State private var image: UIImage?

    var body: some View {
        Color(.secondarySystemBackground)
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "play.rectangle").font(.title).foregroundStyle(.tertiary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .task(id: version) { image = Thumbs.load(id) }
    }
}
