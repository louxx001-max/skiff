import SwiftUI

struct Bookmark: Codable, Identifiable, Hashable {
    var id = UUID()
    var title: String
    var url: URL
}

final class BookmarkStore: ObservableObject {
    @Published var items: [Bookmark] = [] { didSet { save() } }
    private let key = "bookmarks"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let saved = try? JSONDecoder().decode([Bookmark].self, from: data) {
            items = saved
        } else {
            items = [
                ("Google", "https://www.google.com"), ("YouTube", "https://m.youtube.com"),
                ("Reddit", "https://www.reddit.com"), ("Wikipedia", "https://en.m.wikipedia.org"),
                ("ESPN", "https://www.espn.com"), ("GitHub", "https://github.com"),
            ].map { Bookmark(title: $0, url: URL(string: $1)!) }
        }
    }

    func contains(_ url: URL?) -> Bool { find(url) != nil }

    /// Adds the page, or removes it if it's already saved.
    func toggle(title: String, url: URL) {
        if let i = find(url) { items.remove(at: i) } else {
            items.append(Bookmark(title: title.isEmpty ? (url.host ?? url.absoluteString) : title, url: url))
        }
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
        if let data = try? JSONEncoder().encode(items) { UserDefaults.standard.set(data, forKey: key) }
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
    let open: (URL) -> Void
    @State private var renaming: Bookmark?
    @State private var newTitle = ""

    var body: some View {
        NavigationStack {
            List {
                ForEach(bookmarks.items) { b in
                    Button { open(b.url); dismiss() } label: {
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
                .onDelete { bookmarks.items.remove(atOffsets: $0) }
                .onMove { bookmarks.items.move(fromOffsets: $0, toOffset: $1) }
            }
            .overlay {
                if bookmarks.items.isEmpty {
                    Text("Tap ☆ in the address bar to save a page").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Bookmarks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { EditButton() }
                ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { dismiss() }.bold() }
            }
            .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newTitle)
                Button("Save") {
                    if let r = renaming, let i = bookmarks.items.firstIndex(of: r) { bookmarks.items[i].title = newTitle }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }
}
