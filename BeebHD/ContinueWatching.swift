// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

@MainActor private final class ContinueState: ObservableObject {
    @Published var preparing = false
    @Published var playing = false
    @Published var error: String?
    @Published var browse: CatalogueShow?
    var operation: Task<Void, Never>?
}
struct ContinueWatchingRow: View {
    @EnvironmentObject private var history: WatchHistory
    @ObservedObject var catalogue: CatalogueStore
    @ObservedObject var library: Library
    @StateObject private var state = ContinueState()
    @StateObject private var playback = PlaybackModel()
    /// False while Home is a hidden kept tab (Settings › Remember place in each tab); always true otherwise.
    @Environment(\.beebTabActive) private var tabActive
    /// Part-watched, next and new episodes, newest first (NewEpisodes.continueItems). A finished episode with nothing
    /// after it isn't shown; it comes back as "New episode" when the background check finds one.
    private var items: [ContinueItem] {
        NewEpisodes.continueItems(records: history.records, alerts: history.savedAlerts, saved: library.saved)
    }
    var body: some View {
        let items = self.items
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 20) {   // progress beside the title, so the row doesn't jump down
                    Text("Continue Watching").font(.title2).bold()
                    if state.preparing || playback.loading {
                        ProgressView()
                        Text("Getting your episode…").font(.callout).foregroundStyle(.secondary)
                    }
                }
                if let error = state.error ?? playback.error { Text(error).font(.callout).foregroundStyle(.orange) }
                if let warning = history.warning { Text(warning).font(.callout).foregroundStyle(.orange) }
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 28) {
                        ForEach(items) { item in
                            Button { open(item) } label: { ContinueCard(item: item).frame(width: CardMetrics.row) }
                                .buttonStyle(ProgrammeCardStyle()).disabled(state.preparing || playback.loading).rememberSidebarFocus()
                                .contextMenu { Button("Remove from Continue Watching") { remove(item) } }
                        }
                    }.padding(.vertical, 30).padding(.horizontal, 24)
                }.scrollClipDisabled().padding(.horizontal, -24)
            }
            .fullScreenCover(isPresented: $state.playing, onDismiss: { playback.stop() }) { PlaybackScreen(model: playback) }
            .sheet(item: $state.browse) { CatalogueShowView(show: $0, catalogue: catalogue, library: library) }
            .onDisappear {
                if !state.playing { state.operation?.cancel(); playback.stop() }
            }
            // Home hidden behind another kept tab: as if it had disappeared, so the player can't open over that tab.
            .onChange(of: tabActive) { _, active in
                if !active && !state.playing { state.operation?.cancel(); playback.stop() }
            }
        }
    }
    /// A history record leaves the row (and history); a Saved programme's new episode is dismissed until a later one.
    private func remove(_ item: ContinueItem) {
        switch item {
        case .record(let record): history.remove(record.id)
        case .saved(let show, _, _): history.dismissSavedAlert(show.id)
        }
    }
    private func open(_ item: ContinueItem) {
        state.operation?.cancel(); state.preparing = true; state.error = nil
        state.operation = Task { @MainActor in
            defer { state.preparing = false }
            do {
                let (episode, show) = try await ContinueResolver.resolve(item, catalogue: catalogue)
                guard let episode else {
                    state.error = "No next episode is currently available."
                    state.browse = show
                    return
                }
                playback.start(episode.programme, history: history, show: show) { state.playing = true }
            } catch { if !Task.isCancelled { state.error = error.localizedDescription } }
        }
    }
}
/// Home: a quiet look for new episodes (WatchHistory.checkForNewEpisodes) a little after Home appears or the app
/// comes back to the front, so start-up and a straight-away pick from Continue Watching go first, then every hour
/// while Beeb stays open on Home. Opening Beeb checks everything not checked in the last few minutes; otherwise each
/// programme waits an hour between checks. It stops when Home goes or leaves the front, or the profile changes.
struct NewEpisodeChecks: ViewModifier {
    let catalogue: CatalogueStore
    let library: Library
    @EnvironmentObject private var history: WatchHistory
    @Environment(\.scenePhase) private var phase
    @Environment(\.beebTabActive) private var tabActive
    /// Beeb has been launched or brought back to the front since the last check.
    @State private var opened = true
    func body(content: Content) -> some View {
        content.task(id: "\(phase == .active && tabActive)-\(history.profileID)") {
            #if DEBUG
            if ProcessInfo.processInfo.environment["BEEB_UI_PREVIEW"] != nil || ProcessInfo.processInfo.environment["BEEB_LIVE_ROUTE_VALIDATE"] == "1" { return }
            #endif
            guard phase == .active, tabActive else { return }
            do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { return }
            let store = catalogue
            while !Task.isCancelled {
                let opening = opened
                opened = false
                await history.checkForNewEpisodes(saved: library.saved, savedAt: library.savedDates, opening: opening,
                                                  fetch: { show in try await store.latest(show) },
                                                  busy: { PlaybackActivity.active },
                                                  keep: { fresh, id in store.remember(fresh, for: id) })
                // Still open on Home: look again in an hour.
                do { try await Task.sleep(nanoseconds: UInt64(NewEpisodes.checkInterval * 1_000_000_000)) } catch { return }
            }
        }
        .onChange(of: phase) { _, now in if now == .active { opened = true } }
    }
}
/// Works out which episode a Continue Watching entry should play: the same
/// episode to resume, or the next one when the last was finished.
enum ContinueResolver {
    @MainActor static func resolve(_ item: ContinueItem, catalogue: CatalogueStore) async throws -> (CatalogueEpisode?, CatalogueShow?) {
        switch item {
        case .record(let record):
            return try await resolve(record, catalogue: catalogue)
        case .saved(let show, let alert, let episode):
            // A Saved programme's new episode: play it while it's on iPlayer, else the next one after the baseline.
            var current = show
            do { current = try await catalogue.open(show) }
            catch { if Task.isCancelled { throw CancellationError() } }
            try Task.checkCancellation()
            guard current.indexedAt != nil else { return (episode, current) }
            if let listed = current.episodes.first(where: { $0.id == episode.id }) { return (listed, current) }
            return (alert.baseline.flatMap { EpisodeSequence.next(after: $0, in: current) }, current)
        }
    }
    @MainActor static func resolve(_ record: WatchRecord, catalogue: CatalogueStore) async throws -> (CatalogueEpisode?, CatalogueShow?) {
        var show = record.show
        if let saved = show {
            do { show = try await catalogue.open(saved) }
            catch { if Task.isCancelled { throw CancellationError() }; if record.target == nil { throw error } }
        }
        try Task.checkCancellation()
        let episode: CatalogueEpisode?
        if record.completed {
            if let show {
                let availableKnownNext = show.indexedAt == nil ? record.nextEpisode : record.nextEpisode.flatMap { next in show.episodes.first { $0.id == next.id } }
                episode = EpisodeSequence.next(after: record.episode, in: show) ?? availableKnownNext
            }
            else { episode = record.nextEpisode }
        } else { episode = show?.episodes.first { $0.id == record.episode.id } ?? record.episode }
        return (episode, show)
    }
}
// progress line on the picture, label above the title (official-app style).
struct ContinueCard: View {
    let item: ContinueItem
    @Environment(\.isFocused) private var focused
    private var episode: CatalogueEpisode { item.episode }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgrammeThumbnail(url: episode.programme.image ?? item.showImage, uhd: episode.programme.uhdListed == true, hdr: episode.programme.hdrListed == true)
                .overlay(alignment: .bottom) {
                    if let fraction = item.progress {
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Rectangle().fill(.black.opacity(0.45))
                                Rectangle().fill(Color.pink).frame(width: g.size.width * fraction)
                            }
                        }.frame(height: 6).clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10))
                    }
                }
                .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
            Text(item.label)
                .cardDetail().foregroundStyle(.secondary).lineLimit(1).padding(.top, 10)
            Text(item.title)
                .cardTitle().lineLimit(1)
                .foregroundStyle(focused ? Color.white : Color.white.opacity(0.8))
            Text(episode.subtitle).cardDetail().foregroundStyle(.secondary).lineLimit(1)
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
    }
}
