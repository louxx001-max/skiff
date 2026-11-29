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
        }
        .onChange(of: phase) { if $0 != .active { store.save() } }
    }
}
