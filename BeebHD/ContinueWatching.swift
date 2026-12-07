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
    /// Finished films/one-offs have nothing left to continue, and a finished episode with no known next one is
    /// kept for 14 days (a new episode may appear), then hidden. Records stay in history (resume points, sync).
    private var visibleRecords: [WatchRecord] {
        let now = Date()
        return history.records.filter { record in
            guard record.completed, record.nextEpisode == nil else { return true }
            if record.show?.singleEpisode == true { return false }
            return now.timeIntervalSince(record.updatedAt) < 14 * 86400
        }
    }
    var body: some View {
        if !visibleRecords.isEmpty {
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
                        ForEach(visibleRecords) { record in
                            Button { open(record) } label: { ContinueCard(record: record).frame(width: CardMetrics.row) }
                                .buttonStyle(ProgrammeCardStyle()).disabled(state.preparing || playback.loading).rememberSidebarFocus()
                                .contextMenu { Button("Remove from Continue Watching") { history.remove(record.id) } }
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
    private func open(_ record: WatchRecord) {
        state.operation?.cancel(); state.preparing = true; state.error = nil
        state.operation = Task { @MainActor in
            defer { state.preparing = false }
            do {
                let (episode, show) = try await ContinueResolver.resolve(record, catalogue: catalogue)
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
/// Works out which episode a Continue Watching entry should play: the same
/// episode to resume, or the next one when the last was finished.
enum ContinueResolver {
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
    let record: WatchRecord
    @Environment(\.isFocused) private var focused
    private var episode: CatalogueEpisode { record.completed ? record.nextEpisode ?? record.episode : record.episode }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgrammeThumbnail(url: episode.programme.image ?? record.show?.image, uhd: episode.programme.uhdListed == true, hdr: episode.programme.hdrListed == true)
                .overlay(alignment: .bottom) {
                    if !record.completed {
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Rectangle().fill(.black.opacity(0.45))
                                Rectangle().fill(Color.pink).frame(width: g.size.width * record.fraction)
                            }
                        }.frame(height: 6).clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 10, bottomTrailingRadius: 10))
                    }
                }
                .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
            Text(record.completed ? (record.nextEpisode == nil ? "Check for next episode" : "Up next") : "Resume · \(record.remainingMinutes) min left")
                .cardDetail().foregroundStyle(.secondary).lineLimit(1).padding(.top, 10)
            Text(record.show?.title ?? episode.programme.showTitle ?? episode.programme.title)
                .cardTitle().lineLimit(1)
                .foregroundStyle(focused ? Color.white : Color.white.opacity(0.8))
            Text(episode.subtitle).cardDetail().foregroundStyle(.secondary).lineLimit(1)
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
    }
}
