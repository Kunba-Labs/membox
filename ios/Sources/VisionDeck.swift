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
        .defaultSize(width: 1560, height: 760)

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
            .onChange(of: store.deckIds(deck.source, deck.query)) { _, ids in deck.reconcile(ids) }
            // A window opened after the library was already loaded sees no change.
            .onAppear { deck.reconcile(store.deckIds(deck.source, deck.query)) }
            // A new source starts at its first card, even when the card that
            // was in front is in it too.
            .onChange(of: deck.source) { _, s in deck.reconcile(store.deckIds(s, deck.query), reshuffle: true, restart: true) }
            // So do new words to find: the best match is in front.
            .onChange(of: deck.query) { _, q in deck.reconcile(store.deckIds(deck.source, q), reshuffle: true, restart: true) }
            .onChange(of: deck.shuffle) { _, _ in deck.reconcile(store.deckIds(deck.source, deck.query), reshuffle: true) }
    }
}

/// Which saves, in which order, and which one is in front.
@MainActor
final class Deck: ObservableObject {
    @Published var source: LibraryView.Selection = .all
    @Published var shuffle = false
    /// Words to find, in the source that is shown; empty for all of it.
    @Published var query = ""
    @Published private(set) var order: [String] = []
    @Published var index = 0
    @Published var immersed = false
    /// The same saves two ways: one in front, or all of them on a wall.
    @Published var grid = false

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

    /// The places within `reach` of `c`, the place in front: a fraction while
    /// a hand pulls the row. A deck shorter than that comes round: each card
    /// stands once, on the side nearer the front. A card at `reach` itself
    /// is a point, and grows from it.
    func places(around c: Double, reach: Int) -> [Int] {
        let n = Double(order.count)
        guard n > 0 else { return [] }
        return (Int(c.rounded(.down)) - reach ... Int(c.rounded(.up)) + reach).filter { d in
            let r = Double(d) - c
            return abs(r) <= Double(reach) && r > -n / 2 && r <= n / 2
        }
    }

    /// The hand let go at place `at`, moving so that it would have stopped at
    /// `heading`. The row rests on the card nearest to where it was left; a
    /// flick carries on, two places at most on a deck long enough.
    func rest(at: Double, heading: Double) {
        guard order.count > 1 else { return }
        let more = Double(max(1, min(2, (order.count - 1) / 2)))
        turn(Int(min(at + more, max(at - more, heading)).rounded()))
    }

    func show(_ id: String) { if let i = order.firstIndex(of: id) { index = i } }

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
    func deckIds(_ source: LibraryView.Selection, _ query: String) -> [String] { items(in: source, query: query).map(\.id) }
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

/// One button, three weights. Primary is the one thing to do next and the
/// only accent fill in a bar; secondary is everything else, on the panel;
/// `on` is a switch that is set, inverted so it reads as a state and not as
/// the primary. `round` is the pair that turns the deck.
struct Press: ButtonStyle {
    var primary = false, on = false, round = false

    func makeBody(configuration c: Configuration) -> some View { Face(style: self, c: c) }

    private struct Face: View {
        let style: Press, c: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var enabled

        private var shape: AnyShape {
            style.round ? AnyShape(Circle()) : AnyShape(RoundedRectangle(cornerRadius: Theme.look == .glass ? 22 : 0, style: .continuous))
        }
        private var ink: Color { style.primary ? Theme.onAccent : style.on ? Theme.ground : Theme.text }
        private var fill: Color { style.primary ? Theme.accent : style.on ? Theme.text : Theme.panel2 }
        private var line: Color { style.primary || style.on ? Color.clear : Theme.text3 }
        // 60 points is the least the eyes pick out reliably.
        private var wide: CGFloat? { style.round ? 72 : nil }
        private var high: CGFloat { style.round ? 72 : 60 }
        private var weight: Font.Weight { style.primary ? .bold : .medium }
        private var dim: Double { !enabled ? 0.35 : c.isPressed ? 0.7 : 1 }
        private var side: CGFloat { style.round ? 0 : style.primary ? 30 : 20 }

        var body: some View {
            c.label
                .font(.body.weight(weight))
                .labelStyle(Wide(iconOnly: style.round))
                .foregroundStyle(ink)
                .padding(.horizontal, side)
                .frame(width: wide, height: high)
                .background(fill, in: shape)
                .overlay(shape.stroke(line, lineWidth: 1))
                .contentShape(.hoverEffect, shape)
                .hoverEffect()
                .opacity(dim)
        }
    }

    private struct Wide: LabelStyle {
        let iconOnly: Bool
        func makeBody(configuration c: Configuration) -> some View {
            HStack(spacing: 8) {
                c.icon.font(iconOnly ? .title2.weight(.semibold) : .body)
                if !iconOnly { c.title }
            }
        }
    }
}

/// A value for the place `p` from the front. A place is a fraction while a
/// hand pulls the row, so a card is between two places, not at one.
private func mix(_ v: [Double], _ p: Double) -> Double {
    let a = min(abs(p), Double(v.count - 1)), i = Int(a), j = min(i + 1, v.count - 1)
    return v[i] + (v[j] - v[i]) * (a - Double(i))
}

// MARK: - The deck

struct DeckView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var deck: Deck
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @State private var captured: (ids: [String], what: String)?
    @GestureState private var hand: CGFloat = 0
    @State private var demo: CGFloat = 0   // DEBUG: a scripted hand, see `rehearse`
    private var pull: CGFloat { hand + demo }
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        VStack(spacing: 18) {
            if !store.ready {
                ProgressView("Opening your library…")
            } else if deck.immersed {
                // The deck stands around you, with its own bar: a second
                // row here would hang in front of it.
                Color.clear
            } else if deck.grid, deck.current != nil {
                // The tiles carry their own titles: no caption under a wall.
                wall
            } else if let item = store.item(deck.current) {
                // The pair that turns the deck stands at its two ends.
                HStack(spacing: 20) {
                    // Only the pair: a lone card still opens its detail.
                    Button { deck.turn(-1) } label: { Label("Previous", systemImage: "chevron.left") }.disabled(deck.order.count < 2)
                    cards.frame(width: 1360)
                    Button { deck.turn(1) } label: { Label("Next", systemImage: "chevron.right") }.disabled(deck.order.count < 2)
                }
                .buttonStyle(Press(round: true))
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
                    Text(deck.query.isEmpty ? "\(store.sourceName(deck.source)) is empty." : "Nothing matches “\(deck.query)”.").font(.largeTitle.bold())
                    if !deck.query.isEmpty {
                        Button("Clear the search") { deck.query = "" }.buttonStyle(Press(primary: true))
                    } else if deck.source == .all {
                        Text("What you archived is under Archive, in the menu above.").foregroundStyle(.secondary)
                    } else {
                        Button("Show everything") { deck.source = .all }.buttonStyle(Press(primary: true))
                    }
                }
                .padding(40).bar()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Hidden in Immersive, as the bottom bar is: it hung in front of the
        // arc's cards. The arc's own bar has Exit.
        .ornament(visibility: deck.immersed ? .hidden : .automatic, attachmentAnchor: .scene(.top)) { sourceBar }
        .ornament(visibility: deck.immersed ? .hidden : .automatic, attachmentAnchor: .scene(.bottom)) {
            ActionBar(openLabel: "Open", turns: false) { openWindow(id: "page") }
        }
        .modifier(CaptureAsk(captured: $captured))
        #if DEBUG
        .task { await rehearse() }
        #endif
    }

    /// A card is picked: it comes to the front and its detail opens beside
    /// the deck. One tap, on any card, in the row or on the wall.
    private func pick(_ id: String) {
        deck.show(id)
        openWindow(id: "page")
    }

    /// The classical view: every save of the source on one wall, in the
    /// deck's order. The one the deck is on is ruled in the accent.
    private var wall: some View {
        // The deck's own card, not the iPad's tile: a title here is read
        // from across a room.
        Masonry(items: deck.order.compactMap { store.item($0) }, column: 300) { item in
            Button { pick(item.id) } label: {
                Card(item: item).aspectRatio(4.0 / 5.0, contentMode: .fit)
                    .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(Theme.accent, lineWidth: item.id == deck.current ? 4 : 0))
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens its detail")
        }
        .frame(maxWidth: 1360)
        .bar()
        // Clear of the two bars, which stand half over the window's edges.
        .padding(.vertical, 56)
    }

    private func caption(_ item: Item) -> String {
        [item.domain, "\(deck.index + 1) of \(deck.order.count)"].compactMap { $0 }.joined(separator: " · ")
    }

    private let step = 330.0   // points of hand travel for one place

    /// Five cards: the front one flat, two each side turned away and dimmed.
    /// A card is its save, not its place. The row is under the hand: it moves
    /// with the drag for as many places as the hand goes, forward and back,
    /// and comes to rest on the nearest card when the hand lets go.
    private var cards: some View {
        // Reduce Motion: the cards change places at once, with no travel.
        let n = deck.order.count, follow = !still && n > 1 ? pull : 0
        let c = -follow / step   // the place in front now, a fraction mid-drag
        let row = deck.places(around: c, reach: 3).compactMap { d in store.item(deck.at(d)).map { (d, $0) } }
        return ZStack {
            ForEach(row, id: \.1.id) { d, item in
                let p = Double(d) - c, way: Double = p < 0 ? -1 : 1
                Button { pick(item.id) } label: {
                    Card(item: item, big: true, front: d == 0)
                }
                .buttonStyle(.plain)
                // One layout for every place, and the card is scaled: a title
                // that wraps anew at each width showed two settings at once.
                .frame(width: 380, height: 460)
                .scaleEffect(mix([1, 0.74, 0.53, 0], p))
                .transition(.identity)
                .rotation3DEffect(.degrees(-way * mix([0, 38, 52, 60], p)), axis: (0, 1, 0))
                .offset(x: way * mix([0, 330, 570, 700], p))
                // ponytail: shallow. A plain window clips what sits far
                // behind its plane; the outer pair vanished at -200.
                .offset(z: mix([0, -30, -60, -60], p))
                // Dimmed in its own colours, with nothing see-through laid on
                // it: a translucent layer on a card that stands behind was
                // drawn over the card in front while the row moved. A card
                // leaves the row by shrinking to nothing, never by fading.
                .colorMultiply(Color(white: 1 - mix([0, 0.3, 0.55, 0.55], p)))
                .zIndex(-abs(p))
                .accessibilityLabel("\(item.kindLabel), \(item.title)")
                .accessibilityHint("Opens its detail")
            }
        }
        .frame(height: 460)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())   // a drag may start between the cards
        .animation(still ? nil : .spring(duration: 0.5), value: deck.index)
        .animation(still ? nil : .spring(duration: 0.5), value: pull == 0)
        // A short deck's card changes side as it comes round: it swings, not jumps.
        .animation(still ? nil : .spring(duration: 0.5), value: n < 7 ? row.map(\.0) : [])
        // Before the cards' own taps: a drag that starts on a card is a drag.
        .highPriorityGesture(DragGesture(minimumDistance: 12)
            .updating($hand) { g, hand, _ in hand = g.translation.width }
            .onEnded { g in letGo(at: g.translation.width, heading: g.predictedEndTranslation.width) })
    }

    private func letGo(at x: CGFloat, heading: CGFloat) {
        deck.rest(at: -x / step, heading: -heading / step)
    }

    #if DEBUG
    /// MEMBOX_REHEARSE=drag|grid|pick|immersive|arc: a scripted hand, for a
    /// recording where no hand can reach (the simulator, from a script).
    private func rehearse() async {
        guard let what = ProcessInfo.processInfo.environment["MEMBOX_REHEARSE"] else { return }
        try? await Task.sleep(for: .seconds(4))
        switch what {
        case "grid": deck.grid = true
        case "search": deck.query = "photo"
        case "pick": if let id = deck.at(1) { pick(id) }
        case "immersive", "arc": await immerse(true)
        default:
            // Left 2.4 places, back to 0.6, then lets go.
            for (from, to) in [(0.0, -2.4), (-2.4, -0.6)] {
                for i in 1...60 {
                    let t = Double(i) / 60, ease = t * t * (3 - 2 * t)
                    demo = (from + (to - from) * ease) * step
                    try? await Task.sleep(for: .milliseconds(16))
                }
            }
            let x = demo
            demo = 0; letGo(at: x, heading: x)
        }
    }
    #endif

    private func immerse(_ on: Bool) async {
        if on {
            let r = await openImmersiveSpace(id: "arc")
            deck.immersed = r == .opened
            print("membox immersive: \(r)")
        } else {
            await dismissImmersiveSpace(); deck.immersed = false
        }
    }

    /// What the deck shows and how. All of it is secondary: nothing here is
    /// the next thing to do.
    private var sourceBar: some View {
        HStack(spacing: 10) {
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
            .buttonStyle(Press())
            // Search in what is shown. The deck narrows as the words change.
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.text2)
                TextField("Search", text: $deck.query)
                    .textFieldStyle(.plain).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.search)
                if !deck.query.isEmpty {
                    Button { deck.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.text2) }
                        .buttonStyle(.plain).frame(width: 44, height: 60).contentShape(.hoverEffect, Rectangle()).hoverEffect()
                        .accessibilityLabel("Clear the search")
                }
            }
            .padding(.leading, 16).padding(.trailing, deck.query.isEmpty ? 16 : 4)
            .frame(width: 280, height: 60)
            .background(Theme.panel2).overlay(Rectangle().stroke(Theme.text3, lineWidth: 1))
            // Carousel or grid: two halves of one switch.
            HStack(spacing: 0) {
                Button { deck.grid = false } label: { Label("Carousel", systemImage: "rectangle.stack") }.buttonStyle(Press(on: !deck.grid))
                Button { deck.grid = true } label: { Label("Grid", systemImage: "square.grid.2x2") }.buttonStyle(Press(on: deck.grid))
            }
            .disabled(deck.immersed)   // the arc is neither
            Button { deck.shuffle.toggle() } label: { Label("Shuffle", systemImage: "shuffle") }
                .buttonStyle(Press(on: deck.shuffle))
                .accessibilityAddTraits(deck.shuffle ? .isSelected : [])
            Button { Task { await immerse(!deck.immersed) } } label: { Label("Immersive", systemImage: "circle.dotted.circle") }
                .buttonStyle(Press(on: deck.immersed))
                .accessibilityAddTraits(deck.immersed ? .isSelected : [])
            // The system paste control: the tap is the permission (§1.1).
            PasteButton(supportedContentTypes: [.image, .url, .plainText]) { providers in
                store.capture(providers) { ids, what in captured = (ids, what) }
            }
            .tint(Theme.panel2)
            MoreMenu().buttonStyle(Press())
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
    /// The deck window has its own pair at the ends of the row.
    var turns = true
    var open: () -> Void = {}

    var body: some View {
        HStack(spacing: 10) {
            if turns {
                Button { deck.turn(-1) } label: { Label("Previous", systemImage: "chevron.left") }.disabled(deck.order.count < 2)
            }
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
                Button(openLabel, action: open).buttonStyle(Press(primary: true))
            }
            if turns {
                Button { deck.turn(1) } label: { Label("Next", systemImage: "chevron.right") }.disabled(deck.order.count < 2)
            }
        }
        .buttonStyle(Press())
        .disabled(deck.current == nil)
        .padding(12).bar()
    }
}

/// One save as a card: its page shot from the top, or a flat block of its
/// kind's colour with the title on it — the tile, at room size.
struct Card: View {
    let item: Item
    var big = false
    /// The card in front: it plays its page and has the lighter rule.
    var front: Bool?
    /// False where the title stands apart from the picture (the arc).
    var titled = true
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
                if front ?? big, let full = item.pageShot.flatMap({ store.blobURL($0) }).flatMap({ UIImage(contentsOfFile: $0.path) }) {
                    // At a pace the page can be read in passing: 40 points a second.
                    PanShot(image: full, speed: 40).transition(.opacity.animation(.easeOut(duration: 0.25)))
                }
            }
            if titled {
                VStack(alignment: .leading, spacing: 6) {
                    Label3(item.kindLabel, color: Theme.text)
                    Text(item.title).font(big ? .title2.bold() : .headline).lineLimit(3).multilineTextAlignment(.leading)
                }
                .foregroundStyle(Theme.text)
                .padding(big ? 20 : 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                // Solid: the picture under a see-through plate read as a ghost
                // of the page behind the title.
                .background(Theme.ground)
            }
        }
        // Shape is the look's: square and ruled under Bauhaus, soft and
        // borderless under Glass (Theme mirrors tokens.css).
        .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
            .strokeBorder(front ?? big ? Theme.text3 : Theme.rule, lineWidth: Theme.tileBorder))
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
    @State private var back = 0
    @State private var canBack = false

    var body: some View {
        HStack(spacing: 0) {
            if let id = deck.current, let item = store.item(id) {
                if let u = item.url, let url = URL(string: u) {
                    // What membox knows about it: the iPad's inspector, as is.
                    ItemDetailView(id: id, wholePage: false).frame(width: 440).id(id)
                        // Read from across a room, and blue is for Open alone.
                        .dynamicTypeSize(.xxLarge).tint(Theme.text)
                        // Nothing in the inspector is the next thing to do.
                        .buttonStyle(Press())
                    Divider()
                    ZStack {
                        WebPage(url: url, loading: $loading, failed: $failed, at: $at, back: back, canBack: $canBack)
                        if let failed {
                            VStack(spacing: 14) {
                                Text("This page did not load.").font(.title2.bold())
                                Text(failed).foregroundStyle(.secondary)
                                Button("Try again") { self.failed = nil; retry += 1 }.buttonStyle(Press(primary: true))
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
                                HStack(spacing: 10) {
                                    // Back in the page, apart from Previous in the deck:
                                    // a followed link must have a way home.
                                    Button { back += 1 } label: { Label("Back", systemImage: "arrow.uturn.backward") }.disabled(!canBack)
                                    Button { openURL(at ?? url) } label: { Label("Open in Safari", systemImage: "safari") }
                                }
                                .buttonStyle(Press())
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
    /// Back was pressed this many times; the page goes back once for each.
    var back = 0
    @Binding var canBack: Bool
    func makeUIView(context: Context) -> WKWebView {
        let w = WKWebView()
        w.allowsBackForwardNavigationGestures = true
        w.navigationDelegate = context.coordinator
        w.uiDelegate = context.coordinator
        w.load(URLRequest(url: url))
        return w
    }
    func updateUIView(_ w: WKWebView, context: Context) {
        if context.coordinator.back != back { context.coordinator.back = back; w.goBack() }
    }
    func makeCoordinator() -> Watch { Watch(self) }

    final class Watch: NSObject, WKNavigationDelegate, WKUIDelegate {
        // A link that asks for a new window (target="_blank") opens here:
        // there is one page window.
        func webView(_ w: WKWebView, createWebViewWith c: WKWebViewConfiguration, for a: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if a.targetFrame == nil { w.load(a.request) }
            return nil
        }
        let page: WebPage
        var back = 0
        init(_ page: WebPage) { self.page = page }
        func webView(_ w: WKWebView, didStartProvisionalNavigation n: WKNavigation!) { page.loading = true; page.failed = nil; page.at = w.url; page.canBack = w.canGoBack }
        func webView(_ w: WKWebView, didFinish n: WKNavigation!) { page.loading = false; page.at = w.url; page.canBack = w.canGoBack }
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
/// It is the window's row bent round: the same card, dimmed the same way,
/// under the hand in the same way.
///
/// The cards are pictures here, not buttons. A card that moves under the
/// hand would move the very space its own gesture is measured in, so the
/// drag and the tap are read from the entities, in the room's space.
struct ArcView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var deck: Deck
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @Environment(\.accessibilityReduceMotion) private var still
    /// Places the hand has turned the arc since it took hold.
    @State private var hand = 0.0
    /// The hand's angle round the viewer when it took hold; nil with no hand on.
    @State private var from: Double?

    private let gap = 24.0      // degrees between two cards
    /// Metres from the floor to the middle of a card. Below a seated eye, so
    /// the arc opens in the lower half of the view: tune it on the headset.
    private let height: Float = 1.2
    /// A picture as wide as a page is: 16 to 10, 0.47 m at 1360 points to the
    /// metre, with its title under it.
    private let picture = CGSize(width: 640, height: 400)
    private let radius = 1.5    // metres
    /// Metres the hand travels for one place. The arc is 0.63 m from card to
    /// card, further than an arm moves in comfort: tune it on the headset.
    private let travel = 0.35

    /// Where a card stands `p` places from the front: the front one a size
    /// up, and a card four places out is a point.
    private func place(_ p: Double) -> Transform {
        let a = Float(p * gap * .pi / 180), r = Float(radius)
        return Transform(scale: .init(repeating: Float(max(0.001, mix([1.25, 1, 1, 1, 0], p)))),
                         rotation: simd_quatf(angle: -a, axis: [0, 1, 0]),
                         translation: [r * sin(a), height, -r * cos(a)])
    }

    private func pick(_ id: String) {
        deck.show(id)
        openWindow(id: "page")
    }

    /// The angle of a point of the room round the viewer, in degrees to the right.
    private func angle(_ p: SIMD3<Float>) -> Double { Double(atan2(p.x, -p.z)) * 180 / .pi }

    var body: some View {
        // Reduce Motion: the cards change places at once, with no travel.
        let c = still || deck.order.count < 2 ? 0 : hand
        let row = deck.places(around: c, reach: 4).compactMap { d in store.item(deck.at(d)).map { (d, $0) } }
        return RealityView { content, attachments in
            let arc = Entity(); arc.name = "arc"
            content.add(arc)
            // A drag may start between the cards: an unseen wall behind them.
            let wall = Entity(); wall.name = "wall"
            wall.position = [0, height, -Float(radius) - 0.2]
            wall.components.set(InputTargetComponent())
            wall.components.set(CollisionComponent(shapes: [.generateBox(width: 8, height: 2.4, depth: 0.01)]))
            content.add(wall)
            if let bar = attachments.entity(for: "bar") {
                bar.position = [0, height - 0.33, -1.3]   // close under the front card's title, a step nearer
                content.add(bar)
            }
        } update: { content, attachments in
            guard let arc = content.entities.first(where: { $0.name == "arc" }) else { return }
            let ids = Set(row.map(\.1.id))
            for old in arc.children where !ids.contains(old.name) { old.removeFromParent() }
            for (d, item) in row {
                guard let e = attachments.entity(for: item.id) else { continue }
                let to = place(Double(d) - c)
                if e.parent == nil {
                    e.name = item.id; e.transform = to
                    e.components.set(InputTargetComponent())
                    e.components.set(HoverEffectComponent())
                    // The picture and its title, 1360 points to the metre.
                    e.components.set(CollisionComponent(shapes: [.generateBox(width: 0.47, height: 0.4, depth: 0.01)]))
                    arc.addChild(e)
                } else if still {
                    e.transform = to
                } else if from != nil, distance(e.position, to.translation) < 0.7 {
                    // Under the hand: where the hand is, with no easing after it.
                    e.stopAllAnimations(); e.transform = to
                } else if from != nil {
                    // More than a place away in one step: a short deck's card
                    // changing side. It swings round, as in the window.
                    e.move(to: to, relativeTo: arc, duration: 0.3, timingFunction: .easeOut)
                } else {
                    e.move(to: to, relativeTo: arc, duration: 0.45, timingFunction: .easeOut)
                }
            }
        } attachments: {
            ForEach(row, id: \.1.id) { d, item in
                Attachment(id: item.id) {
                    // The picture has the whole card; its title floats under it.
                    VStack(alignment: .leading, spacing: 14) {
                        Card(item: item, big: true, front: d == 0, titled: false)
                            .frame(width: picture.width, height: picture.height)
                        VStack(alignment: .leading, spacing: 6) {
                            Label3(item.kindLabel, color: Theme.text2)
                            Text(item.title).font(.title.bold()).foregroundStyle(Theme.text)
                                .lineLimit(2).multilineTextAlignment(.leading)
                        }
                        // Two lines' room always: every card is one height.
                        .frame(width: picture.width, height: 110, alignment: .topLeading)
                    }
                        // Dimmed in its own colours, never see-through.
                        .colorMultiply(Color(white: 1 - mix([0, 0.25, 0.4, 0.55, 0.55], Double(d) - c)))
                        .allowsHitTesting(false)   // the entity takes the hand
                        .accessibilityElement()
                        .accessibilityLabel("\(item.kindLabel), \(item.title)")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { pick(item.id) }
                        .environmentObject(store)
                }
            }
            Attachment(id: "bar") {
                // The window's pair at the two ends, and its own way out: the
                // window with the switch may be closed.
                HStack(spacing: 14) {
                    Button { deck.turn(-1) } label: { Label("Previous", systemImage: "chevron.left") }
                        .buttonStyle(Press(round: true)).disabled(deck.order.count < 2)
                    ActionBar(openLabel: "Open", turns: false) { openWindow(id: "page") }
                    Button { deck.turn(1) } label: { Label("Next", systemImage: "chevron.right") }
                        .buttonStyle(Press(round: true)).disabled(deck.order.count < 2)
                    Button { Task { await dismissImmersiveSpace(); deck.immersed = false } } label: { Label("Exit", systemImage: "xmark") }
                        .buttonStyle(Press()).padding(12).bar()
                }
                .environmentObject(store).environmentObject(deck)
            }
        }
        .gesture(DragGesture(minimumDistance: 0.01).targetedToAnyEntity()
            .onChanged { v in
                // A card or the wall behind them: never the bar.
                guard v.entity.name == "wall" || v.entity.parent?.name == "arc" else { return }
                let a = angle(v.convert(v.location3D, from: .local, to: .scene))
                guard let from else { from = a; return }
                hand = turned(from: from, to: a)
            }
            .onEnded { v in
                let end = from.map { turned(from: $0, to: angle(v.convert(v.predictedEndLocation3D, from: .local, to: .scene))) } ?? hand
                let at = hand
                from = nil; hand = 0
                deck.rest(at: at, heading: end)
            })
        .simultaneousGesture(SpatialTapGesture().targetedToAnyEntity().onEnded { v in
            if v.entity.parent?.name == "arc" { pick(v.entity.name) }   // a card, and nothing else
        })
        .onDisappear { deck.immersed = false }
        #if DEBUG
        .task { await rehearse() }
        #endif
    }

    /// Places the arc has turned for a hand that went from one angle to
    /// another: the hand going right brings the cards right, so the place in
    /// front goes down.
    private func turned(from: Double, to: Double) -> Double {
        -(to - from) * .pi / 180 * radius / travel
    }

    #if DEBUG
    /// MEMBOX_REHEARSE=arc: a scripted hand on the arc, as in the window.
    private func rehearse() async {
        guard ProcessInfo.processInfo.environment["MEMBOX_REHEARSE"] == "arc" else { return }
        try? await Task.sleep(for: .seconds(3))
        from = 0
        for (a, b) in [(0.0, 2.4), (2.4, 0.6)] {
            for i in 1...60 {
                let t = Double(i) / 60, ease = t * t * (3 - 2 * t)
                hand = a + (b - a) * ease
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        let at = hand
        from = nil; hand = 0
        deck.rest(at: at, heading: at)
    }
    #endif
}
#endif
