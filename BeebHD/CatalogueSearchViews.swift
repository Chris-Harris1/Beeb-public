// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

struct UHDCategoryView: View {
    @ObservedObject var index: CatalogueIndexStore
    @ObservedObject var catalogue: CatalogueStore
    @ObservedObject var library: Library
    @Environment(\.scenePhase) private var phase
    private var shows: [CatalogueShow] { index.uhd }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                Text("4K UHD").font(.largeTitle).bold()
                if let error = index.error { Text(error).font(.callout).foregroundStyle(.orange) }
                HStack {
                    Text("\(shows.count) programmes").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button { index.requestRefresh() } label: {
                        Label("Check for updates", systemImage:"arrow.clockwise")
                    }.disabled(index.loading).rememberSidebarFocus()
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: CardMetrics.row), spacing: 28)], spacing: 30) {
                    ForEach(shows) { show in
                        NavigationLink { CatalogueShowView(show: show, catalogue: catalogue, library: library, preferUHDSeries: true) } label: {
                            ShowCard(show: show)
                        }.buttonStyle(ProgrammeCardStyle()).rememberSidebarFocus()
                    }
                }
                if shows.isEmpty && !index.loading { Text("No UHD listings are currently saved. Check for updates to retry.") }
            }.padding(60)
        }.beebPageBackground()
    }
}

private struct SearchRequest: Hashable { let query: String; let revision: Int; var kids = false }

/// The last few searches, kept on this Apple TV only.
enum RecentSearches {
    private static let key = "BeebRecentSearches"
    static func load() -> [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }
    static func add(_ raw: String) {
        let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard term.count >= 2 else { return }
        var list = load().filter { $0.caseInsensitiveCompare(term) != .orderedSame }
        list.insert(term, at: 0)
        UserDefaults.standard.set(Array(list.prefix(8)), forKey: key)
    }
    static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}

/// Programmes opened from Search results, newest first, kept on this Apple TV only.
enum RecentSearchShows {
    private static let key = "BeebRecentSearchShows"
    static func load() -> [CatalogueShow] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([CatalogueShow].self, from: data)) ?? []
    }
    static func add(_ show: CatalogueShow) {
        var entry = show
        entry.episodes = []   // the tile only needs id, title and artwork; the page loads episodes on open
        var list = load().filter { $0.id != show.id }
        list.insert(entry, at: 0)
        if let data = try? JSONEncoder().encode(Array(list.prefix(10))) { UserDefaults.standard.set(data, forKey: key) }
    }
    static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}

struct CatalogueSearchView: View {
    @ObservedObject var index: CatalogueIndexStore
    @ObservedObject var catalogue: CatalogueStore
    @ObservedObject var library: Library
    @Environment(\.scenePhase) private var phase
    /// The last query, kept while the app runs so switching tabs and back doesn't clear Search.
    nonisolated(unsafe) static var lastQuery = ""
    @State private var query = CatalogueSearchView.lastQuery
    @State private var results: [CatalogueShow] = []
    @State private var searching = false
    @State private var recent: [String] = RecentSearches.load()
    @State private var recentShows: [CatalogueShow] = RecentSearchShows.load().filter { !ProfileStore.shared.kidsMode || $0.isForChildren }
    @ObservedObject private var profiles = ProfileStore.shared
    /// Kids profile: only CBeebies/CBBC programmes, and no Popular row (that's BBC's general homepage list).
    private var kids: Bool { profiles.kidsMode }
    private var popular: HomeRow? {
        guard !kids else { return nil }
        let rows = catalogue.home?.rows ?? []
        return rows.first { $0.title.localizedCaseInsensitiveContains("popular") } ?? rows.first
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("\(results.count) \(results.count == 1 ? "result" : "results")").font(.title3)
                    // The index is local, so one lazy grid instead of 30-at-a-time pages.
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: CardMetrics.row), spacing: 28)], spacing: 30) {
                        ForEach(results) { show in
                            NavigationLink {
                                CatalogueShowView(show: show, catalogue: catalogue, library: library)
                                    .onAppear { RecentSearchShows.add(show) }
                            } label: { ShowCard(show: show) }.buttonStyle(ProgrammeCardStyle()).rememberSidebarFocus().programmeMenu(show, library: library)
                        }
                    }
                    if searching { ProgressView("Searching…") }
                    else if results.isEmpty { Text("No results.") }
                } else {
                    // Empty search: recent searches and what's popular.
                    if !recentShows.isEmpty {
                        Text("Recent searches").font(.title3).bold()
                        // One tile per recent search (the programme opened, or the search's top match), then Clear.
                        ScrollView(.horizontal) {
                            LazyHStack(spacing: 28) {
                                ForEach(recentShows) { show in
                                    NavigationLink { CatalogueShowView(show: show, catalogue: catalogue, library: library) } label: { ShowCard(show: show).frame(width: CardMetrics.row) }
                                        .buttonStyle(ProgrammeCardStyle()).rememberSidebarFocus().programmeMenu(show, library: library)
                                }
                                Button("Clear", systemImage: "xmark") {
                                    RecentSearches.clear(); RecentSearchShows.clear(); recent = []; recentShows = []
                                }.rememberSidebarFocus()
                            }.padding(.vertical, 20).padding(.horizontal, 8)
                        }.scrollClipDisabled().focusSection()
                    }
                    if let popular, !popular.shows.isEmpty {
                        Text(popular.title).font(.title3).bold()
                        ScrollView(.horizontal) {
                            LazyHStack(spacing: 28) {
                                ForEach(popular.shows) { show in
                                    NavigationLink { CatalogueShowView(show: show, catalogue: catalogue, library: library) } label: { ShowCard(show: show).frame(width: CardMetrics.row) }
                                        .buttonStyle(ProgrammeCardStyle()).rememberSidebarFocus().programmeMenu(show, library: library)
                                }
                            }.padding(.vertical, 20).padding(.horizontal, 8)
                        }.scrollClipDisabled().focusSection()
                    }
                }
            }.padding(60)
        }
        .searchable(text: $query, prompt: "Search")
        .onChange(of: query) { _, value in Self.lastQuery = value }
        .onAppear { Task { await refreshRecent() } }   // back from a programme opened from the results
        .task(id: SearchRequest(query: query, revision: index.searchRevision, kids: kids)) {
            guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                results = []; searching = false; await refreshRecent(); return
            }
            searching = true
            do {
                // Coalesce partial dictated words without delaying the text field.
                try await Task.sleep(for: .milliseconds(120))
                let all = try await index.search(query)
                let matches = kids ? all.filter(\.isForChildren) : all
                try Task.checkCancellation()
                results = matches; searching = false
                // Remember a search once it has settled (no typing for 2 s) and found something.
                if !matches.isEmpty {
                    try await Task.sleep(for: .seconds(2))
                    RecentSearches.add(query)
                }
            } catch { if !Task.isCancelled { searching = false } }
        }
        #if DEBUG
        .onAppear { if let preview = ProcessInfo.processInfo.environment["BEEB_SEARCH_QUERY"] { query = preview } }
        #endif
    }

    /// Recent searches as tiles: programmes opened from Search first, then the top match of each typed search
    /// that didn't open one (so older searches show a tile too).
    private func refreshRecent() async {
        recent = RecentSearches.load()
        let kidsOnly = kids
        var shows = RecentSearchShows.load().filter { !kidsOnly || $0.isForChildren }
        for term in recent where shows.count < 10 {
            guard let top = try? await index.search(term).first(where: { !kidsOnly || $0.isForChildren }) else { continue }
            if !shows.contains(where: { $0.id == top.id }) { shows.append(top) }
        }
        recentShows = shows
    }
}
#if DEBUG
/// Render the real cached UHD screen without a live catalogue refresh during UI validation.
struct UHDLayoutValidationView: View {
    @StateObject private var index = CatalogueIndexStore()
    @StateObject private var catalogue = CatalogueStore()
    @StateObject private var library = Library()
    @StateObject private var history = WatchHistory()
    var body: some View {
        NavigationStack { UHDCategoryView(index: index, catalogue: catalogue, library: library) }
            .environmentObject(history).task { await index.prepare() }
    }
}
#endif
