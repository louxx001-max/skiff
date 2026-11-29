import SwiftUI
import WebKit

struct WebView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct BrowserView: View {
    @ObservedObject var tab: Tab
    @EnvironmentObject private var store: TabStore
    @EnvironmentObject private var bookmarks: BookmarkStore
    @State private var address = ""
    @State private var showTabs = false
    @State private var showBookmarks = false
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                if tab.url == nil { StartPage(isPrivate: tab.isPrivate) { tab.load($0) } }
                WebView(webView: tab.webView)
                    .opacity(tab.url == nil ? 0 : 1)
                if tab.isLoading {
                    ProgressView(value: tab.progress).progressViewStyle(.linear)
                }
            }
            .overlay(alignment: .bottom) { blockedBanner }
            bottomBar
        }
        .background {
            Color(uiColor: tab.url == nil ? .systemBackground : (tab.themeColor ?? .systemBackground))
                .ignoresSafeArea()
        }
        .onAppear {
            tab.show()
            address = tab.url?.host ?? ""
            if tab.url == nil { editing = true }
        }
        .onChange(of: editing) { address = $0 ? (tab.url?.absoluteString ?? "") : (tab.url?.host ?? "") }
        .onChange(of: tab.url) { if !editing { address = $0?.host ?? "" } }
        .sheet(isPresented: $showTabs) { TabsView() }
        .sheet(isPresented: $showBookmarks) {
            BookmarksView { url, isPrivate in
                if isPrivate, !tab.isPrivate { store.newTab(url, isPrivate: true) } else { tab.load(url) }
            }
        }
    }

    @ViewBuilder private var blockedBanner: some View {
        if let target = tab.blocked {
            HStack(spacing: 10) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                Text("Blocked \(target.host ?? "pop-up")")
                    .font(.subheadline)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Open") { tab.openBlocked() }.font(.subheadline.bold())
                Button { tab.blocked = nil } label: { Image(systemName: "xmark") }
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .padding(10)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .task(id: target) {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if tab.blocked == target { withAnimation { tab.blocked = nil } }
            }
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: tab.isPrivate ? "eye.slash" : "magnifyingglass")
                        .foregroundStyle(tab.isPrivate ? AnyShapeStyle(.purple) : AnyShapeStyle(.secondary))
                    TextField(tab.isPrivate ? "Private search or address" : "Search or enter address", text: $address)
                        .keyboardType(.webSearch)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .multilineTextAlignment(editing ? .leading : .center)
                        .focused($editing)
                        .onSubmit(go)
                    if editing, !address.isEmpty {
                        Button { address = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .foregroundStyle(.secondary)
                    } else if !editing, let url = tab.url {
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            if let added = bookmarks.toggle(title: tab.title, url: url, isPrivate: tab.isPrivate),
                           added.isPrivate {
                            // Screenshot as a fallback preview in case the page has no og:image.
                            tab.webView.takeSnapshot(with: nil) { image, _ in
                                if let image { bookmarks.setFallbackThumb(image, for: added.id) }
                            }
                        }
                        } label: { Image(systemName: bookmarks.contains(url) ? "star.fill" : "star") }
                            .foregroundStyle(bookmarks.contains(url) ? .yellow : .accentColor)
                        Button {
                            if tab.isLoading { tab.webView.stopLoading() } else { tab.webView.reload() }
                        } label: { Image(systemName: tab.isLoading ? "xmark" : "arrow.clockwise") }
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 44)
                .background(tab.isPrivate ? Color.purple.opacity(0.18) : Color(.secondarySystemBackground),
                            in: RoundedRectangle(cornerRadius: 12))
                if editing {
                    Button("Cancel", action: cancel)
                }
            }

            if !editing {
                HStack {
                    Button { tab.webView.goBack() } label: { Image(systemName: "chevron.left") }
                        .disabled(!tab.canGoBack)
                    Spacer()
                    Button { tab.webView.goForward() } label: { Image(systemName: "chevron.right") }
                        .disabled(!tab.canGoForward)
                    Spacer()
                    if let url = tab.url {
                        ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                    } else {
                        Image(systemName: "square.and.arrow.up").foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Button { showBookmarks = true } label: { Image(systemName: "book") }
                    Spacer()
                    Button {
                        store.tabs.forEach { $0.captureSnapshot() }
                        showTabs = true
                    } label: { Image(systemName: "square.on.square") }
                }
                .font(.title3)
                .padding(.horizontal, 8)
            }
        }
        .padding(.horizontal)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .background(.bar)
    }

    /// Leaves the address bar; an untouched new tab is closed so you land back where you were.
    private func cancel() {
        editing = false
        if tab.url == nil, store.tabs.count > 1 { store.close(tab) }
    }

    private func go() {
        let text = address.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        tab.load(.from(input: text))
        editing = false
    }
}

struct StartPage: View {
    @EnvironmentObject private var bookmarks: BookmarkStore
    var isPrivate = false
    let open: (URL) -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                VStack(spacing: 6) {
                    Text("Skiff")
                        .font(.system(size: 44, weight: .bold, design: .rounded))
                    if isPrivate {
                        Label("Private: nothing is saved after you close this tab", systemImage: "eye.slash")
                            .font(.footnote)
                            .foregroundStyle(.purple)
                    }
                }
                .padding(.top, 80)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 18) {
                    ForEach(bookmarks.regular) { b in
                        Button { open(b.url) } label: {
                            VStack(spacing: 6) {
                                Favicon(url: b.url, size: 30)
                                    .frame(width: 60, height: 60)
                                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
                                Text(b.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}
