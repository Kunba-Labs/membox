#if os(iOS)
import UIKit
import WebKit

/// The iPad's own browser (§7.3): a WKWebView the core drives to load a page,
/// read it and photograph it, so a link saved on the sofa has its picture,
/// title and text before the Mac ever sees it. Filing stays the Mac's — there
/// is no agent here — and the core flags what it fetched for that hand-off.
///
/// Every call arrives on the core's worker thread and waits for the main
/// queue. Never the other way round: the phone's first browser hopped from a
/// thread that already owned the main queue and was killed at launch, which
/// is why nothing here is built in an initialiser. The view is made on the
/// first page.
///
/// It sits at index 0 of the key window, under the app: WebKit only paints a
/// view that is in a visible window, and an offscreen or alpha-0 one
/// snapshots black.
final class PageBrowser: HostBrowser {
    private static let viewport = CGSize(width: 1280, height: 800)
    /// ponytail: half the Mac's limit; a 2x PNG of 8000pt is more memory than
    /// an older iPad gives one app. The Mac's retake has the long one.
    private static let maxPageHeight: CGFloat = 4000

    private var web: WKWebView?

    // MARK: HostBrowser

    func navigate(url: String) throws {
        guard let u = URL(string: url) else { throw fail("not a url: \(url)") }
        // A fetch cut off by the app leaving the screen is not the page's
        // fault, and a failed load turns a guessed link back into text. Wait
        // for the app, and give a page that was interrupted another go.
        var last: Error = fail("could not load \(url)")
        for _ in 0..<3 {
            waitUntilActive()
            do { return try load(u, url) } catch {
                last = error
                if isActive() { throw error }
            }
        }
        throw last
    }

    func eval(js: String) throws -> String {
        // A string out, whatever the page returned — the Mac's wrapper.
        let wrapped = "(function(){try{const r=(\(js));return typeof r==='string'?r:JSON.stringify(r===undefined?null:r)}catch(e){return 'ERR:'+e}})()"
        let out = try raw(wrapped)
        if out.hasPrefix("ERR:") { throw fail(String(out.dropFirst(4))) }
        return out
    }

    func snapshotPng(fullPage: Bool) throws -> Data {
        if fullPage {
            let asked = Double((try? eval(js: "Math.max(document.documentElement.scrollHeight, document.body ? document.body.scrollHeight : 0)")) ?? "") ?? 0
            let h = min(max(CGFloat(asked), Self.viewport.height), Self.maxPageHeight)
            try onMain { $0.frame.size.height = h }
            // What was below the fold has never been on screen: sweep it so
            // lazy sections load and get painted, then let it settle.
            for y in stride(from: 0, to: Int(h), by: 700) {
                _ = try? eval(js: "(window.scrollTo(0,\(y)), true)")
                Thread.sleep(forTimeInterval: 0.12)
            }
            _ = try? eval(js: "(window.scrollTo(0,0), true)")
            Thread.sleep(forTimeInterval: 0.9)
        }
        defer { if fullPage { try? onMain { $0.frame.size.height = Self.viewport.height } } }
        return try wait(30) { web, done in
            let cfg = WKSnapshotConfiguration()
            cfg.afterScreenUpdates = true
            web.takeSnapshot(with: cfg) { image, error in
                if let png = image?.pngData() { done(.success(png)) } else { done(.failure(error ?? self.fail("no snapshot"))) }
            }
        }
    }

    // MARK: Loading

    /// The Mac's `navigate` (desktop browser.rs), counted in polls instead of
    /// seconds: a suspended app stops the polls, not the clock.
    private func load(_ u: URL, _ url: String) throws {
        // A mark on the current document: it survives a navigation that never
        // commits, and the old page is `complete` already.
        _ = try? eval(js: "(window.__mbNav = 1, true)")
        try onMain { $0.load(URLRequest(url: u)) }
        var polls = 0
        while true {
            Thread.sleep(forTimeInterval: 0.25)
            polls += 1
            let fresh = !((try? raw("String(window.__mbNav || 0)")) ?? "").contains("1")
            if !fresh && polls > 40 { throw fail("could not load \(url)") }
            if fresh, ((try? raw("document.readyState")) ?? "").contains("complete") { break }
            if polls > 100 { throw fail("page load timed out") }
        }
        // `complete` is when the HTML arrived, not when the app rendered.
        var last = ""
        for _ in 0..<12 {
            Thread.sleep(forTimeInterval: 0.35)
            let now = (try? eval(js: "String((document.body && document.body.innerText || '').length) + ':' + document.images.length")) ?? ""
            if now == last && now != "0:0" { break }
            last = now
        }
        _ = try? eval(js: "(window.scrollTo(0, Math.min(window.innerHeight, 900)), true)")
        Thread.sleep(forTimeInterval: 0.25)
        _ = try? eval(js: "(window.scrollTo(0,0), true)")
        Thread.sleep(forTimeInterval: 1.2)
    }

    private func raw(_ js: String) throws -> String {
        try wait(30) { web, done in
            web.evaluateJavaScript(js) { value, error in
                if let error { done(.failure(error)) } else { done(.success(value.map { "\($0)" } ?? "null")) }
            }
        }
    }

    // MARK: Main-queue plumbing

    private func fail(_ msg: String) -> CoreError { CoreError.Failed(msg: msg) }

    private func isActive() -> Bool {
        (try? wait(5) { _, done in done(.success(UIApplication.shared.applicationState == .active)) }) ?? false
    }

    private func waitUntilActive() {
        while !isActive() { Thread.sleep(forTimeInterval: 1) }
    }

    private func onMain(_ f: @escaping (WKWebView) -> Void) throws {
        try wait(10) { web, done in f(web); done(.success(())) }
    }

    /// Run `start` on the main queue with the web view and block this (worker)
    /// thread until it answers.
    private func wait<T>(_ seconds: TimeInterval, _ start: @escaping (WKWebView, @escaping (Result<T, Error>) -> Void) -> Void) throws -> T {
        if Thread.isMainThread { throw fail("the browser was driven from the main thread") }
        let box = Box<T>()
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            guard let web = self.view() else { box.set(.failure(self.fail("no window for the browser yet"))); sem.signal(); return }
            start(web) { box.set($0); sem.signal() }
        }
        guard sem.wait(timeout: .now() + seconds) == .success, let out = box.get() else { throw fail("the browser timed out") }
        return try out.get()
    }

    /// Main queue only.
    private func view() -> WKWebView? {
        if let web { return web }
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first else { return nil }
        let cfg = WKWebViewConfiguration()
        // The page as a desk sees it, at the Mac's width, so a shot taken here
        // looks like one taken there.
        cfg.defaultWebpagePreferences.preferredContentMode = .desktop
        cfg.mediaTypesRequiringUserActionForPlayback = .all
        // Cookie banners are clicked away before the shot, by the same
        // script the Mac uses, in every frame: the Mac files this item from
        // the picture taken here and does not take another.
        cfg.userContentController.addUserScript(WKUserScript(source: consentScript(), injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let w = WKWebView(frame: CGRect(origin: .zero, size: Self.viewport), configuration: cfg)
        w.isUserInteractionEnabled = false
        // Or the status bar's inset is a white strip along the top of every shot.
        w.scrollView.contentInsetAdjustmentBehavior = .never
        w.accessibilityElementsHidden = true
        // Nobody watches anything in here; a watch page would play out of
        // a view nobody can see or pause.
        w.setAllMediaPlaybackSuspended(true)
        window.insertSubview(w, at: 0)
        web = w
        return w
    }
}

private final class Box<T> {
    private let lock = NSLock()
    private var value: Result<T, Error>?
    func set(_ v: Result<T, Error>) { lock.lock(); value = v; lock.unlock() }
    func get() -> Result<T, Error>? { lock.lock(); defer { lock.unlock() }; return value }
}
#endif
