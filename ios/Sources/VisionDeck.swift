#if os(visionOS)
import SwiftUI
import RealityKit
import WebKit

/// Apple Vision Pro: not the library again, a way through it. One save in
/// front, its neighbours turned away on either side; Previous and Next turn
/// the deck, a tap opens the page beside it, Archive says "done" and brings
/// the next one forward. A viewer, like the phone (§7.3) — it fetches nothing.
///
/// Three scenes over one `Deck`, so the page window and the immersive arc
/// always show the card the deck is on.
struct VisionScenes: SwiftUI.Scene {
    @ObservedObject var store: Store
    @StateObject private var deck = Deck()

    var body: some SwiftUI.Scene {
        // No glass behind the cards: they hang in the room on their own.
        WindowGroup(id: "deck") {
            DeckView().modifier(Themed(store: store, deck: deck))
        }
        .windowStyle(.plain)
        .defaultSize(width: 1360, height: 760)

        Window("Page", id: "page") {
            PageView().modifier(Themed(store: store, deck: deck))
        }
        .defaultSize(width: 1280, height: 800)

        ImmersiveSpace(id: "arc") {
            ArcView().modifier(Themed(store: store, deck: deck))
        }
        .immersionStyle(selection: .constant(.progressive), in: .progressive)
    }
}

/// What the iOS root gives its window, for each scene here: the library, the
/// deck, the dark scheme and the accent, redrawn when the look changes.
private struct Themed: ViewModifier {
    @ObservedObject var store: Store
    @ObservedObject var deck: Deck
    @Environment(\.scenePhase) private var phase
    func body(content: Content) -> some View {
        content.environmentObject(store).environmentObject(deck)
            .id(store.settings.theme)
            .preferredColorScheme(.dark)
            .tint(Theme.accent)
            // Here, not in the deck: the Page window can be the only one open.
            .onChange(of: phase) { _, p in if p == .active { store.syncNow() } }
            // The deck follows the library from whichever scene is open.
            // Whatever changes what the source holds: a new save, an archive,
            // a trash, a filing into or out of the folder being shown.
            .onChange(of: store.deckIds(deck.source)) { _, ids in deck.reconcile(ids) }
            // A window opened after the library was already loaded sees no change.
            .onAppear { deck.reconcile(store.deckIds(deck.source)) }
            // A new source starts at its first card, even when the card that
            // was in front is in it too.
            .onChange(of: deck.source) { _, s in deck.reconcile(store.deckIds(s), reshuffle: true, restart: true) }
            .onChange(of: deck.shuffle) { _, _ in deck.reconcile(store.deckIds(deck.source), reshuffle: true) }
    }
}

/// Which saves, in which order, and which one is in front.
@MainActor
final class Deck: ObservableObject {
    @Published var source: LibraryView.Selection = .all
    @Published var shuffle = false
    @Published private(set) var order: [String] = []
    @Published var index = 0
    @Published var immersed = false

    var current: String? { order.indices.contains(index) ? order[index] : nil }

    /// The id `d` places from the front, wrapping; nil when the deck is empty.
    func at(_ d: Int) -> String? {
        guard !order.isEmpty else { return nil }
        return order[((index + d) % order.count + order.count) % order.count]
    }

    /// Is there a card of its own for the place `d` from the front? A short
    /// deck fills right, left, right: two cards are the front and one beside
    /// it, never the same card on both sides.
    func shows(_ d: Int) -> Bool {
        d == 0 ? !order.isEmpty : order.count >= (d > 0 ? 2 * d : -2 * d + 1)
    }

    func turn(_ d: Int) {
        guard !order.isEmpty else { return }
        index = ((index + d) % order.count + order.count) % order.count
    }

    /// `ids` is the source as the library has it now, newest first. The card
    /// in front stays in front; one that left (archived, trashed, synced
    /// away) gives its place to the next.
    func reconcile(_ ids: [String], reshuffle: Bool = false, restart: Bool = false) {
        if restart { index = 0 }
        let front = restart ? nil : current
        if shuffle {
            let here = Set(ids), have = Set(order)
            order = reshuffle ? ids.shuffled() : order.filter(here.contains) + ids.filter { !have.contains($0) }.shuffled()
        } else {
            order = ids
        }
        // The front card left: the one that slid into its place is the next
        // one, and after the last card the next one is the first.
        index = front.flatMap(order.firstIndex(of:)) ?? (index < order.count ? index : 0)
    }
}

private extension Store {
    func deckIds(_ source: LibraryView.Selection) -> [String] { items(in: source, query: "").map(\.id) }
    func item(_ id: String?) -> Item? { id.flatMap { id in items.first { $0.id == id } } }

    func sourceName(_ s: LibraryView.Selection) -> String {
        switch s {
        case .all: return "All"
        case .uncategorized: return "Uncategorized"
        case .untagged: return "Untagged"
        case .trash: return "Trash"
        case .folder(let id): return path(of: id)
        }
    }
}

private extension View {
    /// A bar or a caption floating in the room, on the look's own surface:
    /// the opaque ruled panel under Bauhaus, the system's glass under Glass.
    @ViewBuilder func bar() -> some View {
        if Theme.look == .glass { glassBackgroundEffect() } else { panel() }
    }
}

// MARK: - The deck

struct DeckView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var deck: Deck
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @State private var captured: (ids: [String], what: String)?
    @GestureState private var pull: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        VStack(spacing: 18) {
            if !store.ready {
                ProgressView("Opening your library…")
            } else if let item = store.item(deck.current) {
                cards
                VStack(spacing: 6) {
                    Text(caption(item)).font(.callout).foregroundStyle(.secondary)
                    if let s = item.summary, !s.isEmpty {
                        Text(s).font(.callout).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.center).frame(maxWidth: 720)
                    }
                }
                .padding(.horizontal, 22).padding(.vertical, 10)
                // Over a bright room, grey words on nothing cannot be read.
                .bar()
            } else {
                VStack(spacing: 14) {
                    Text("\(store.sourceName(deck.source)) is empty.").font(.largeTitle.bold())
                    if deck.source == .all {
                        Text("What you archived is under Archive, in the menu above.").foregroundStyle(.secondary)
                    } else {
                        Button("Show everything") { deck.source = .all }
                    }
                }
                .padding(40).bar()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ornament(attachmentAnchor: .scene(.top)) { sourceBar }
        .ornament(attachmentAnchor: .scene(.bottom)) { ActionBar(openLabel: "Open") { openWindow(id: "page") } }
        .modifier(CaptureAsk(captured: $captured))
    }

    private func caption(_ item: Item) -> String {
        [item.domain, "\(deck.index + 1) of \(deck.order.count)"].compactMap { $0 }.joined(separator: " · ")
    }

    /// A value for the place `p` from the front. A place is a fraction while
    /// a finger pulls the row, so a card is between two places, not at one.
    private func mix(_ v: [Double], _ p: Double) -> Double {
        let a = min(abs(p), Double(v.count - 1)), i = Int(a), j = min(i + 1, v.count - 1)
        return v[i] + (v[j] - v[i]) * (a - Double(i))
    }

    /// Five cards: the front one flat, two each side turned away and dimmed.
    /// A card is its save, not its place: on a turn it travels to the next
    /// place, and the row follows the finger until it lets go.
    private var cards: some View {
        let row = [-2, 2, -1, 1, 0].filter(deck.shows).compactMap { d in store.item(deck.at(d)).map { (d, $0) } }
        // A short deck has no card on one side: a pull that way has nothing
        // to bring in, so the row waits and turns when the finger lets go.
        // Reduce Motion: the cards change places at once, with no travel.
        let follow = !still && deck.shows(pull > 0 ? -1 : 1) ? pull : 0
        return ZStack {
            ForEach(row, id: \.1.id) { d, item in
                let p = Double(d) + follow / 330, way: Double = p < 0 ? -1 : 1
                Button { d == 0 ? openWindow(id: "page") : deck.turn(d) } label: {
                    Card(item: item, big: d == 0)
                }
                .buttonStyle(.plain)
                .frame(width: mix([380, 280, 200, 160], p), height: mix([460, 350, 250, 200], p))
                .rotation3DEffect(.degrees(-way * mix([0, 38, 52, 60], p)), axis: (0, 1, 0))
                .offset(x: way * mix([0, 330, 570, 700], p))
                // ponytail: shallow. A plain window clips what sits far
                // behind its plane; the outer pair vanished at -200.
                .offset(z: mix([0, -30, -60, -60], p))
                .opacity(mix([1, 0.8, 0.45, 0], p))
                .zIndex(-abs(p))
                .accessibilityLabel("\(item.kindLabel), \(item.title)")
                .accessibilityHint(d == 0 ? "Opens the page" : "Brings this one to the front")
            }
        }
        .frame(height: 460)
        .animation(still ? nil : .spring(duration: 0.45), value: deck.index)
        .animation(still ? nil : .spring(duration: 0.45), value: pull == 0)
        .gesture(DragGesture(minimumDistance: 20)
            .updating($pull) { g, pull, _ in pull = g.translation.width }
            .onEnded { g in
                // A flick carries on to where it would have stopped.
                let n = Int((-g.predictedEndTranslation.width / 330).rounded())
                // Two places only where a second card stands on that side: a
                // short deck would wrap to the card from the other side.
                let way = n < 0 ? -1 : 1
                if n != 0, deck.order.count > 1 { deck.turn(abs(n) > 1 && deck.shows(2 * way) ? 2 * way : way) }
            })
    }

    private var sourceBar: some View {
        HStack(spacing: 12) {
            Menu {
                Picker("Show", selection: $deck.source) {
                    Text("All").tag(LibraryView.Selection.all)
                    Text("Uncategorized").tag(LibraryView.Selection.uncategorized)
                    Text("Untagged").tag(LibraryView.Selection.untagged)
                    Text("Trash").tag(LibraryView.Selection.trash)
                    ForEach(store.folders.filter { !$0.proposed }) { f in
                        Text(store.path(of: f.id)).tag(LibraryView.Selection.folder(f.id))
                    }
                }
            } label: {
                Label("\(store.sourceName(deck.source))  \(deck.order.count)", systemImage: "chevron.down")
            }
            Toggle(isOn: $deck.shuffle) { Label("Shuffle", systemImage: "shuffle") }.toggleStyle(.button)
            Toggle(isOn: Binding(get: { deck.immersed }, set: { on in
                Task {
                    if on { deck.immersed = await openImmersiveSpace(id: "arc") == .opened }
                    else { await dismissImmersiveSpace(); deck.immersed = false }
                }
            })) { Label("Immersive", systemImage: "circle.dotted.circle") }.toggleStyle(.button)
            // The system paste control: the tap is the permission (§1.1).
            PasteButton(supportedContentTypes: [.image, .url, .plainText]) { providers in
                store.capture(providers) { ids, what in captured = (ids, what) }
            }
            MoreMenu()
        }
        .padding(12).bar()
    }
}

/// Previous · Archive · Open · Next — the same bar under the deck, under the
/// page and under the arc.
struct ActionBar: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var deck: Deck
    var openLabel: String?
    var open: () -> Void = {}

    var body: some View {
        HStack(spacing: 10) {
            Button { deck.turn(-1) } label: { Label("Previous", systemImage: "chevron.left") }.disabled(deck.order.count < 2)
            // Out of the deck, into Archive: the store changes, the deck
            // reconciles, and the next card is in front.
            // Looking at Archive itself, the same button puts a card back; in
            // Trash it is the grid's "Put back".
            let inArchive = deck.source == .folder(Store.archive)
            if deck.source == .trash {
                Button { if let id = deck.current { store.dispatch("trash", ["ids": [id], "trashed": false]) } } label: {
                    Label("Put back", systemImage: "arrow.uturn.backward")
                }
            } else {
                Button { if let id = deck.current { store.archive(id, !inArchive) } } label: {
                    Label(inArchive ? "Take out of Archive" : "Archive", systemImage: inArchive ? "tray.and.arrow.up" : "archivebox")
                }
            }
            if let openLabel {
                Button(openLabel, action: open).buttonStyle(.borderedProminent).tint(Theme.accent)
            }
            Button { deck.turn(1) } label: { Label("Next", systemImage: "chevron.right").labelStyle(.titleAndIcon) }.disabled(deck.order.count < 2)
        }
        .disabled(deck.current == nil)
        .padding(12).bar()
    }
}

/// One save as a card: its page shot from the top, or a flat block of its
/// kind's colour with the title on it — the tile, at room size.
struct Card: View {
    let item: Item
    var big = false
    @EnvironmentObject var store: Store

    private var picture: UIImage? {
        // The thumb first: several cards are up at once, and a page shot is a
        // whole page.
        [item.thumb, item.pageShot].lazy.compactMap { store.blobURL($0) }.compactMap { UIImage(contentsOfFile: $0.path) }.first
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            // A sticky is its pad's colour with its words on it, as in the grid.
            if item.kind == "note" {
                let p = Theme.paper(item)
                p.paper.overlay(alignment: .topLeading) {
                    Text(item.bodyText ?? "").font(big ? .title3 : .body).foregroundStyle(p.ink).padding(big ? 20 : 14)
                }
            } else {
                Theme.blank(item.kind)
            }
            if item.kind != "note", let ui = picture {
                Color.clear.overlay(alignment: .top) { Image(uiImage: ui).resizable().aspectRatio(contentMode: .fill) }.clipped()
                // The card in front plays its page, top to foot, as a tile does
                // under the pointer on the Mac.
                if big, let full = item.pageShot.flatMap({ store.blobURL($0) }).flatMap({ UIImage(contentsOfFile: $0.path) }) {
                    PanShot(image: full).transition(.opacity.animation(.easeOut(duration: 0.25)))
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Label3(item.kindLabel, color: Theme.text)
                Text(item.title).font(big ? .title2.bold() : .headline).lineLimit(3).multilineTextAlignment(.leading)
            }
            .foregroundStyle(Theme.text)
            .padding(big ? 20 : 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.ground.opacity(0.88))
        }
        // Shape is the look's: square and ruled under Bauhaus, soft and
        // borderless under Glass (Theme mirrors tokens.css).
        .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
            .strokeBorder(big ? Theme.text3 : Theme.rule, lineWidth: Theme.tileBorder))
        .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        .hoverEffect()
    }
}

// MARK: - A page, opened

struct PageView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var deck: Deck
    @Environment(\.openURL) private var openURL
    @State private var loading = false
    @State private var failed: String?
    @State private var retry = 0
    @State private var at: URL?

    var body: some View {
        HStack(spacing: 0) {
            if let id = deck.current, let item = store.item(id) {
                if let u = item.url, let url = URL(string: u) {
                    // What membox knows about it: the iPad's inspector, as is.
                    ItemDetailView(id: id, wholePage: false).frame(width: 340).id(id)
                    Divider()
                    ZStack {
                        WebPage(url: url, loading: $loading, failed: $failed, at: $at)
                        if let failed {
                            VStack(spacing: 14) {
                                Text("This page did not load.").font(.title2.bold())
                                Text(failed).foregroundStyle(.secondary)
                                Button("Try again") { self.failed = nil; retry += 1 }
                            }
                            .padding(40).bar()
                        } else if loading {
                            ProgressView("Loading the page…").padding(40).bar()
                        }
                    }
                    .id("\(url.absoluteString) \(retry)")
                        .toolbar {
                            ToolbarItem(placement: .bottomOrnament) {
                                // The page they are on, which a followed link has moved.
                                Button { openURL(at ?? url) } label: { Label("Open in Safari", systemImage: "safari") }
                            }
                        }
                } else {
                    // A picture or a note is the thing itself; nothing to load.
                    ItemDetailView(id: id).id(id)
                }
            } else {
                Text("Nothing in front. Pick a card in the deck.").foregroundStyle(.secondary).frame(maxWidth: .infinity)
            }
        }
        .ornament(attachmentAnchor: .scene(.bottom), contentAlignment: .top) { ActionBar().padding(.top, 70) }
    }
}

/// One page. A new url is a new view (PageView keys it), so there is no
/// "which url is shown" to track here.
private struct WebPage: UIViewRepresentable {
    let url: URL
    @Binding var loading: Bool
    @Binding var failed: String?
    @Binding var at: URL?
    func makeUIView(context: Context) -> WKWebView {
        let w = WKWebView()
        w.allowsBackForwardNavigationGestures = true
        w.navigationDelegate = context.coordinator
        w.uiDelegate = context.coordinator
        w.load(URLRequest(url: url))
        return w
    }
    func updateUIView(_ w: WKWebView, context: Context) {}
    func makeCoordinator() -> Watch { Watch(self) }

    final class Watch: NSObject, WKNavigationDelegate, WKUIDelegate {
        // A link that asks for a new window (target="_blank") opens here:
        // there is one page window.
        func webView(_ w: WKWebView, createWebViewWith c: WKWebViewConfiguration, for a: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if a.targetFrame == nil { w.load(a.request) }
            return nil
        }
        let page: WebPage
        init(_ page: WebPage) { self.page = page }
        func webView(_ w: WKWebView, didStartProvisionalNavigation n: WKNavigation!) { page.loading = true; page.failed = nil; page.at = w.url }
        func webView(_ w: WKWebView, didFinish n: WKNavigation!) { page.loading = false; page.at = w.url }
        func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { stop(e) }
        func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { stop(e) }
        private func stop(_ e: Error) {
            page.loading = false
            // A load replaced by the next one is not a failure.
            if (e as NSError).code != NSURLErrorCancelled { page.failed = e.localizedDescription }
        }
    }
}

// MARK: - Immersive: the arc

/// The room dims and the deck stands around you: seven cards on an arc 1.5 m
/// away at eye height, the front one straight ahead with the bar under it.
/// ponytail: turned with the buttons or by tapping a card, not by dragging
/// the arc; a drag-to-spin gesture when the buttons feel slow. A card moves
/// straight to its next place, 24 degrees on: a chord, close enough to the arc.
struct ArcView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var deck: Deck
    @Environment(\.openWindow) private var openWindow
    private let slots = Array(-3...3)
    @Environment(\.accessibilityReduceMotion) private var still

    /// Where the card `d` places from the front stands; the side ones a size down.
    private func place(_ d: Int) -> Transform {
        let a = Float(d) * 24 * .pi / 180
        return Transform(scale: .init(repeating: d == 0 ? 1 : 0.81),
                         rotation: simd_quatf(angle: -a, axis: [0, 1, 0]),
                         translation: [1.5 * sin(a), 1.35, -1.5 * cos(a)])
    }

    var body: some View {
        // A card is its save, as in the window: on a turn it travels along
        // the arc to its next place.
        let row = slots.filter(deck.shows).compactMap { d in store.item(deck.at(d)).map { (d, $0) } }
        return RealityView { content, attachments in
            let arc = Entity(); arc.name = "arc"
            content.add(arc)
            if let bar = attachments.entity(for: "bar") {
                bar.position = [0, 0.95, -1.4]
                content.add(bar)
            }
        } update: { content, attachments in
            guard let arc = content.entities.first(where: { $0.name == "arc" }) else { return }
            let ids = Set(row.map(\.1.id))
            for old in arc.children where !ids.contains(old.name) { old.removeFromParent() }
            for (d, item) in row {
                guard let e = attachments.entity(for: item.id) else { continue }
                if e.parent == nil || still {
                    e.name = item.id; e.transform = place(d); arc.addChild(e)
                } else {
                    e.move(to: place(d), relativeTo: arc, duration: 0.45, timingFunction: .easeInOut)
                }
            }
        } attachments: {
            ForEach(row, id: \.1.id) { d, item in
                Attachment(id: item.id) {
                    Button { d == 0 ? openWindow(id: "page") : deck.turn(d) } label: { Card(item: item, big: d == 0) }
                        .buttonStyle(.plain)
                        .frame(width: 420, height: 520)
                        .opacity(d == 0 ? 1 : 0.9 - Double(abs(d)) * 0.15)
                        .animation(still ? nil : .easeInOut(duration: 0.45), value: d)
                        .environmentObject(store)
                }
            }
            Attachment(id: "bar") {
                ActionBar(openLabel: "Open") { openWindow(id: "page") }
                    .environmentObject(store).environmentObject(deck)
            }
        }
        .onDisappear { deck.immersed = false }
    }
}
#endif
