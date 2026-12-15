import SwiftUI

/// When the page of new features shows by itself.
enum WhatsNew {
    /// Raise when the page gets new features: everyone sees it once more.
    static let version = 6

    // Builds run from Xcode show it on every launch, to try it out.
    private static var shownThisLaunch = false

    @MainActor static var isDue: Bool {
        guard !Demo.isOn, !shownThisLaunch else { return false }
        #if DEBUG
        return true
        #else
        // Nothing new for this iPhone's iOS: the page would only repeat the rows every page shows.
        return UserDefaults.standard.integer(forKey: SettingsKey.whatsNewSeen) < version
            && WhatsNewView.hasContent(page)
        #endif
    }

    static func markSeen() {
        shownThisLaunch = true
        // A build from Xcode shares its data with the TestFlight build on the same iPhone; what it
        // has seen must not count there.
        #if !DEBUG
        let defaults = UserDefaults.standard
        let seen = defaults.integer(forKey: SettingsKey.whatsNewSeen)
        if seen < version {
            defaults.set(seen, forKey: SettingsKey.whatsNewSince)
            defaults.set(version, forKey: SettingsKey.whatsNewSeen)
        }
        #endif
    }

    enum Page: Equatable {
        /// Someone who never saw a page: an introduction to LocSim instead of a list of changes.
        case intro
        /// The features of the versions after this one, at most the newest few.
        case news(since: Int)
    }

    /// Read once when the page opens: marking it seen must not change what it shows.
    static var page: Page {
        UserDefaults.standard.integer(forKey: SettingsKey.whatsNewSeen) == 0 ? .intro : .news(since: since)
    }

    /// The page shows the features of the versions after this one: whoever missed a page sees
    /// its features too. Builds from Xcode show all of them.
    static var since: Int {
        #if DEBUG
        return 0
        #else
        let defaults = UserDefaults.standard
        let seen = defaults.integer(forKey: SettingsKey.whatsNewSeen)
        if seen < version { return seen }
        return defaults.object(forKey: SettingsKey.whatsNewSince) as? Int ?? version - 1
        #endif
    }

    // Builds from Xcode count their sessions apart from the TestFlight build on the same iPhone.
    private static func key(_ name: String) -> String {
        #if DEBUG
        return name + ".debug"
        #else
        return name
        #endif
    }

    /// For the first sessions after an update What's New stands at the top of Settings, then under About.
    static let topSessions = 10
    // Switching to the app under test and back is part of one session.
    private static let sessionGap: TimeInterval = 30 * 60

    static var sessions: Int { UserDefaults.standard.integer(forKey: key(SettingsKey.whatsNewSessions)) }
    static var isOnTop: Bool { sessions <= topSessions }

    /// LocSim came to the front: a new version starts the count again, a return after a while counts.
    static func noteForeground() {
        let defaults = UserDefaults.standard
        if defaults.string(forKey: key(SettingsKey.whatsNewBuild)) != AppLinks.version {
            defaults.set(AppLinks.version, forKey: key(SettingsKey.whatsNewBuild))
            defaults.set(0, forKey: key(SettingsKey.whatsNewSessions))
            defaults.removeObject(forKey: key(SettingsKey.whatsNewLastSeen))
        }
        let lastSeen = defaults.object(forKey: key(SettingsKey.whatsNewLastSeen)) as? Date
        if lastSeen.map({ Date().timeIntervalSince($0) > sessionGap }) ?? true {
            defaults.set(sessions + 1, forKey: key(SettingsKey.whatsNewSessions))
        }
        defaults.set(Date(), forKey: key(SettingsKey.whatsNewLastSeen))
    }

    static func noteBackground() {
        UserDefaults.standard.set(Date(), forKey: key(SettingsKey.whatsNewLastSeen))
    }
}

/// New features, shown once after an update and from Settings.
struct WhatsNewView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Pushed in Settings: no navigation of its own and no button to close it.
    var fromSettings = false
    @State private var page = WhatsNew.page

    private var title: Text {
        !fromSettings && page == .intro ? Text("What LocSim Can Do") : Text("What's New in LocSim")
    }

    var body: some View {
        if fromSettings {
            list.navigationTitle("What's New")
        } else {
            NavigationStack {
                list
                    // Large titles never wrap, so at accessibility sizes the title moves into the list.
                    .navigationTitle(dynamicTypeSize.isAccessibilitySize ? Text(verbatim: "") : title)
                    .navigationBarTitleDisplayMode(dynamicTypeSize.isAccessibilitySize ? .inline : .large)
                    .safeAreaInset(edge: .bottom) {
                        Button {
                            dismiss()
                        } label: {
                            Text("Continue")
                                .font(.body.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                        .primaryButton()
                        .padding()
                    }
            }
            .onAppear(perform: WhatsNew.markSeen)
        }
    }

    private var list: some View {
        List {
            if !fromSettings, dynamicTypeSize.isAccessibilitySize {
                title
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
            }
            Section {
                ForEach(Array(Self.rows(page, fromSettings: fromSettings).enumerated()), id: \.offset) { _, shown in
                    row(shown.item, note: shown.note)
                }
            }
        }
    }

    private struct Item {
        /// The version of the page the feature came with.
        let version: Int
        let title: LocalizedStringKey
        let symbol: String
        let color: Color
        let text: LocalizedStringKey
        var link: (title: LocalizedStringKey, url: URL)? = nil
        /// Hidden on earlier versions of iOS, which do not have the feature.
        var minimumOS = 0
    }

    /// After an update the page lists at most this many changes, the newest first.
    private static let newsLimit = 5

    private static func available(_ item: Item) -> Bool {
        let os = OperatingSystemVersion(majorVersion: item.minimumOS, minorVersion: 0, patchVersion: 0)
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(os)
    }

    private static func newest(since: Int) -> [Item] {
        Array(news.filter { available($0) && $0.version > since }.prefix(newsLimit))
    }

    /// Something for this iPhone besides the fixed rows.
    static func hasContent(_ page: WhatsNew.Page) -> Bool {
        switch page {
        case .intro: return intro.contains(where: available)
        case .news(let since): return !newest(since: since).isEmpty
        }
    }

    /// The introduction for someone new, or the newest changes; the fixed rows below either.
    /// Settings shows the newest changes. Builds from Xcode show everything, with a note.
    private static func rows(_ page: WhatsNew.Page, fromSettings: Bool) -> [(item: Item, note: String?)] {
        let fixedRows: [(item: Item, note: String?)] = fixed.map { (item: $0, note: nil) }
        #if DEBUG
        let introRows: [(item: Item, note: String?)] = intro.filter(available).map {
            (item: $0, note: "Introduction: shown only to people new to LocSim")
        }
        let newsRows: [(item: Item, note: String?)] = newest(since: 0).map {
            (item: $0, note: $0.version < WhatsNew.version ? "From page \($0.version): shown only to people who did not see it" : nil)
        }
        return introRows + newsRows + fixedRows
        #else
        let main: [Item]
        switch (fromSettings, page) {
        case (false, .intro): main = intro.filter(available)
        case (false, .news(let since)): main = newest(since: since)
        case (true, _): main = newest(since: 0)
        }
        return main.map { (item: $0, note: nil) } + fixedRows
        #endif
    }

    /// For someone who opens LocSim for the first time, after the setup.
    private static let intro = [
        Item(version: 0, title: "Set a Location", symbol: "location.fill", color: .blue,
             text: "Search for a place or coordinates, or touch and hold the map, then tap Set Location. Clear brings your real location back."),
        Item(version: 0, title: "Move Here", symbol: "point.topleft.down.to.point.bottomright.curvepath", color: .blue,
             text: "With a location set, drop a pin and tap Move Here. The location moves there in a straight line or along roads, by car or on foot."),
        Item(version: 0, title: "Favorites", symbol: "star.fill", color: .yellow,
             text: "Save places with the star and routes with the bookmark. Under Favorites they are one tap away, and with iCloud Sync on all your devices."),
        Item(version: 0, title: "GPX Files", symbol: "square.and.arrow.down", color: .indigo,
             text: "Open GPX files from Files or AirDrop to add their places to your favorites or play their tracks at the recorded speeds."),
        Item(version: 0, title: "Shortcuts and Widgets", symbol: "square.grid.2x2.fill", color: .purple,
             text: "Set a favorite or start a saved route from Shortcuts or with Siri. The widget shows on the Home Screen whether a location is simulated, and a tap on a favorite sets it."),
    ]

    /// On every page.
    private static let fixed = [
        Item(version: 0, title: "Translators Wanted", symbol: "character.bubble.fill", color: .purple,
             text: "Help translate LocSim into your language. All you need is your native language and English, no technical knowledge.",
             link: (title: "Help Translate", url: AppLinks.translationDiscussion)),
        Item(version: 0, title: "Questions & Ideas", symbol: "bubble.left.and.bubble.right.fill", color: .green,
             text: "Ask a question or share an idea in GitHub Discussions, in any language, from Settings.",
             link: (title: "Ask a Question", url: AppLinks.discussions)),
    ]

    /// New features, the newest first; `version` is the page they came with.
    private static let news = [
        Item(version: 6, title: "Saved Routes", symbol: "bookmark.fill", color: .blue,
             text: "Save a route with the bookmark in Move Here, in the route bar or when you open a GPX track. Under Favorites > Routes it plays the same way again, also from Shortcuts. With iCloud Sync on, your routes are on all your devices."),
        Item(version: 5, title: "Control Center Switch", symbol: "switch.2", color: .orange,
             text: "From iOS 26, the Simulated Location switch in Control Center sets the last location again or restores the real one. To add it, tap + in Control Center, then Add a Control, and search for LocSim.", minimumOS: 26),
        Item(version: 4, title: "Pair on This iPhone", symbol: "iphone.radiowaves.left.and.right", color: .blue,
             text: "From iOS 27, LocSim can create the pairing file on this iPhone: Pair on This iPhone under Settings > Pairing. You confirm in the Settings app with your passcode and a code from LocSim. On earlier versions of iOS, the setup still needs a computer once.", minimumOS: 27),
        Item(version: 3, title: "Disk Image from a Mac", symbol: "externaldrive.fill.badge.plus", color: .gray,
             text: "Instead of the download, LocSim can use the Developer Disk Image from a Mac with Xcode: choose it in Settings with Import Disk Image…, which shows while no disk image is downloaded."),
        Item(version: 3, title: "Simplified Chinese", symbol: "character.book.closed.fill", color: .orange,
             text: "LocSim is now also in Simplified Chinese. It uses your iPhone's language, or the one set for LocSim in the Settings app."),
        Item(version: 2, title: "GPX Files", symbol: "square.and.arrow.down", color: .indigo,
             text: "Open GPX files from Files, AirDrop or Import in Favorites and add their places to your favorites. Export Favorites shares yours as a GPX file."),
        Item(version: 2, title: "Play Tracks", symbol: "play.fill", color: .teal,
             text: "Play a track or route from a GPX file at the speeds it was recorded at, 2× or 4× faster, or at a speed you choose."),
        Item(version: 1, title: "Move Here", symbol: "point.topleft.down.to.point.bottomright.curvepath", color: .blue,
             text: "With a location set, drop a pin and tap Move Here. The location moves there in a straight line or along roads, by car or on foot."),
        Item(version: 1, title: "Speed", symbol: "speedometer", color: .orange,
             text: "Choose a speed, enter your own, or use Automatic, which goes by the roads it knows. Pause or end the route at any time."),
        Item(version: 1, title: "Notifications", symbol: "bell.badge.fill", color: .red,
             text: "LocSim tells you when the simulated location ended in the background, and when a route may move again after its break."),
    ]

    private func row(_ item: Item, note: String?) -> some View {
        HStack(alignment: .top, spacing: 14) {
            RowTile(symbol: item.symbol, color: item.color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.headline)
                    Text(item.text)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    // Only in builds from Xcode, which show every row.
                    if let note {
                        Text(verbatim: note)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                // The link stays an element of its own, so VoiceOver can open it.
                .accessibilityElement(children: .combine)
                if let link = item.link {
                    Link(destination: link.url) {
                        Label(link.title, systemImage: "arrow.up.right")
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}
