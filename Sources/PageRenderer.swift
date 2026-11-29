import UIKit
import WebKit

/// Loads pages a plain download couldn't read (bot checks, age gates, script-built pages) in an
/// invisible WKWebView, one at a time, to grab a preview still and spot removed videos.
final class PageRenderer: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let shared = PageRenderer()

    struct Result {
        var image: UIImage?
        var dead = false
        var title: String?
        var keywords: [String] = []
    }

    /// Text that removed-video pages typically show.
    static let removedPattern =
        #"(video|page|content) (has been|was) (removed|deleted|disabled|taken down)|no longer (available|exists)|video (not found|unavailable|is unavailable)|this video (has been|was) (removed|deleted)"#

    var onResult: ((UUID, Result) -> Void)?

    private var queue: [(id: UUID, url: URL)] = []
    private var queued: Set<UUID> = []
    private var current: (id: UUID, url: URL)?
    private var status = 0
    private var webView: WKWebView?
    private var timeout: DispatchWorkItem?
    private let session = URLSession(configuration: .ephemeral)
    /// Title and keywords read from the current page, attached to its result.
    private var details: (title: String?, keywords: [String]) = (nil, [])

    func enqueue(_ id: UUID, _ url: URL) {
        guard queued.insert(id).inserted else {
            onResult?(id, Result())  // already handled this launch; just settle the counter
            return
        }
        queue.append((id, url))
        next()
    }

    /// Allows queued-before pages to be tried again (pull-to-refresh).
    func forgetAttempts() {
        queued = Set(queue.map(\.id) + [current?.id].compactMap { $0 })
    }

    private func next() {
        guard current == nil else { return }
        guard !queue.isEmpty else {
            webView?.removeFromSuperview()
            webView = nil
            return
        }
        let item = queue.removeFirst()
        current = item
        status = 0
        gateCleared = false
        guard let wv = webView ?? makeWebView() else {
            finish(Result())
            return
        }
        wv.load(URLRequest(url: item.url, timeoutInterval: 20))
        let work = DispatchWorkItem { [weak self] in self?.inspect() }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 25, execute: work)
    }

    private func makeWebView() -> WKWebView? {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).first(where: \.isKeyWindow) else { return nil }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.applicationNameForUserAgent = "Version/18.0 Mobile/15E148 Safari/604.1"
        // A phone-sized page so layouts match what you'd see. Fully opaque but placed under the
        // app's own view: WebKit skips painting near-invisible views, which gave white stills.
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        wv.isUserInteractionEnabled = false
        wv.navigationDelegate = self
        wv.uiDelegate = self
        window.insertSubview(wv, at: 0)
        webView = wv
        return wv
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if response.isForMainFrame { status = (response.response as? HTTPURLResponse)?.statusCode ?? 0 }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let web = ["http", "https", "about", "blob", "data"].contains(action.request.url?.scheme ?? "")
        decisionHandler(web ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Clicking through a gate can load a new page; only the latest load gets inspected.
        finishCount += 1
        let n = finishCount
        let look = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                if self?.finishCount == n { self?.inspect() }
            }
        }
        guard !gateCleared else { return look() }
        gateCleared = true
        // Let scripts build the page, click through any "I'm 18" gate and strip blur, then look.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, let wv = self.webView, self.finishCount == n else { return }
            wv.evaluateJavaScript(Self.gateScript) { _, _ in look() }
        }
    }

    private var gateCleared = false
    private var finishCount = 0

    private static let gateScript = """
    (() => {
      const yes = /^(i am|i'm|im) (18|over 18|an adult)|^(enter|yes|ok|continue|agree|i agree|accept|accept all)\\b|over 18|18\\+|i am of legal age/i;
      document.querySelectorAll('button,a,[role=button],input[type=button],input[type=submit]').forEach(b => {
        const t = (b.innerText || b.value || '').trim();
        if (t.length < 40 && yes.test(t)) { try { b.click(); } catch (e) {} }
      });
      document.querySelectorAll('*').forEach(e => {
        const cs = getComputedStyle(e);
        if (cs.filter.includes('blur')) e.style.filter = 'none';
        if ((cs.backdropFilter || cs.webkitBackdropFilter || '').includes('blur')) {
          e.style.backdropFilter = 'none'; e.style.webkitBackdropFilter = 'none';
        }
        // Full-screen fixed overlays (age gates, cookie walls) cover the player.
        if (cs.position === 'fixed' && e.offsetWidth >= innerWidth * 0.9 && e.offsetHeight >= innerHeight * 0.9) e.remove();
      });
      document.documentElement.style.overflow = 'auto';
      document.body && (document.body.style.overflow = 'auto');
    })()
    """


    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        inspect()
    }

    // MARK: Reading the page

    private static let script = """
    (() => {
      // Only the headline counts as proof the video was removed.
      const headline = [document.title, ...Array.from(document.querySelectorAll('h1,h2')).slice(0, 3).map(h => h.innerText)].join(' ');
      const gone = new RegExp(\(String(reflecting: removedPattern)), 'i').test(headline);
      const meta = document.querySelector('meta[property="og:image"],meta[name="og:image"],meta[name="twitter:image"]');
      const video = document.querySelector('video');
      let el = video, biggest = null, area = 0;
      document.querySelectorAll('img').forEach(img => {
        const r = img.getBoundingClientRect();
        if (r.width * r.height > area) { area = r.width * r.height; biggest = img; }
      });
      if (!el) el = biggest;
      const imgSrc = biggest && area > 120 * 70
        ? (biggest.currentSrc || biggest.src || biggest.dataset.src || biggest.dataset.original || null) : null;
      let rect = null;
      if (el) {
        el.scrollIntoView({block: 'center'});
        const r = el.getBoundingClientRect();
        if (r.width > 120 && r.height > 70) rect = [r.x, r.y, r.width, r.height];
      }
      const keywords = [];
      document.querySelectorAll('meta[property$="video:tag"],meta[property="article:tag"]')
        .forEach(m => keywords.push(m.content));
      const kw = document.querySelector('meta[name="keywords"]');
      if (kw) kw.content.split(',').forEach(k => keywords.push(k));
      // Tag/category links shown on the page itself.
      document.querySelectorAll('a[href*="/tag/"],a[href*="/tags/"],a[href*="/categories/"],a[href*="/category/"]')
        .forEach(a => keywords.push(a.innerText));
      const og = document.querySelector('meta[property="og:title"]');
      return JSON.stringify({
        gone, path: location.pathname, keywords,
        title: (og && og.content) || document.title || null,
        image: (meta && meta.content) || (video && video.poster) || imgSrc || null, rect
      });
    })()
    """

    private func inspect() {
        guard let item = current, let wv = webView else { return }
        timeout?.cancel()
        timeout = nil
        wv.evaluateJavaScript(Self.script) { [weak self] value, _ in
            guard let self, self.current?.id == item.id else { return }
            struct Info: Decodable {
                var gone: Bool; var path: String; var image: String?; var rect: [Double]?
                var keywords: [String]?; var title: String?
            }
            let info = (value as? String).flatMap { try? JSONDecoder().decode(Info.self, from: Data($0.utf8)) }
            let dead = [404, 410].contains(self.status) || (info?.gone ?? false)
            if dead { return self.finish(Result(dead: true)) }
            self.details = (info?.title, info?.keywords ?? [])

            if let src = info?.image, let imageURL = URL(string: src, relativeTo: wv.url ?? item.url) {
                Task { @MainActor in
                    if let (data, _) = try? await self.session.data(from: imageURL.absoluteURL),
                       let image = UIImage(data: data), !Thumbs.looksBlank(image) {
                        self.finish(Result(image: image))
                    } else {
                        self.snapshot(wv, info?.rect)
                    }
                }
            } else {
                self.snapshot(wv, info?.rect)
            }
        }
    }

    /// Screenshot of the player (or largest image) if found, else the top of the page.
    private func snapshot(_ wv: WKWebView, _ rect: [Double]?) {
        let config = WKSnapshotConfiguration()
        if let r = rect, r.count == 4 {
            config.rect = CGRect(x: r[0], y: r[1], width: r[2], height: r[3])
        } else {
            config.rect = CGRect(x: 0, y: 0, width: 390, height: 220)
        }
        wv.takeSnapshot(with: config) { [weak self] image, _ in self?.finish(Result(image: image)) }
    }

    private func finish(_ result: Result) {
        guard let item = current else { return }
        var result = result
        if !result.dead {
            result.title = details.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            result.keywords = details.keywords
        }
        details = (nil, [])
        current = nil
        webView?.stopLoading()
        onResult?(item.id, result)
        next()
    }
}
