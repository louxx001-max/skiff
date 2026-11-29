import SwiftUI

@main
struct SkiffApp: App {
    @StateObject private var store = TabStore()
    @StateObject private var bookmarks = BookmarkStore()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            BrowserView(tab: store.current)
                .id(store.current.id)
                .environmentObject(store)
                .environmentObject(bookmarks)
                .onAppear {
                    store.bookmarkLink = { [weak bookmarks] url in
                        bookmarks?.toggle(title: "", url: url, isPrivate: true)
                        store.toast = "Bookmarked"
                    }
                }
                // Hide private tabs from the app-switcher snapshot.
                .overlay {
                    if phase != .active, store.current.isPrivate {
                        Rectangle().fill(.ultraThickMaterial).ignoresSafeArea()
                    }
                }
        }
        .onChange(of: phase) { if $0 != .active { store.save() } }
    }
}
