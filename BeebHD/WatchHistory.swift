// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Combine

struct WatchRecord: Codable, Identifiable {
    let id: String
    var episode: CatalogueEpisode
    var show: CatalogueShow?
    var nextEpisode: CatalogueEpisode?
    var position: Double
    var duration: Double
    var completed: Bool
    var updatedAt: Date
    var target: Programme? { completed ? nextEpisode?.programme : episode.programme }
    var fraction: Double { min(1, max(0, position / max(1, duration))) }
    var remainingMinutes: Int { max(1, Int(ceil((duration - position) / 60))) }
}

/// How far one episode has been watched, so programme pages can mark watched and part-watched episodes.
/// Completion is sticky: rewatching the start of a finished episode doesn't un-mark it (Mark unwatched does).
struct EpisodeProgress: Codable, Equatable {
    var position: Double
    var duration: Double
    var completed: Bool
    var updatedAt: Date
    var fraction: Double { min(1, max(0, position / max(1, duration))) }
}

enum EpisodeSequence {
    // Compiled once: building regexes and date formatters per comparison made sorting long shows very slow.
    private static let seasonPattern = try! NSRegularExpression(pattern: "\\b(?:series|season)\\s+(\\d+)\\b", options: .caseInsensitive)
    private static let positionPattern = try! NSRegularExpression(pattern: "^\\s*(?:episode\\s+)?(\\d+)(?:[.:]\\s*|\\s+|$)", options: .caseInsensitive)
    private static let fractionalDates: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return formatter
    }()
    private static let plainDates = ISO8601DateFormatter()
    private static func number(_ text: String, _ expression: NSRegularExpression) -> Int? {
        guard let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return Int(text[range])
    }
    private static func season(_ episode: CatalogueEpisode) -> Int? {
        number(episode.seriesTitle + " " + episode.subtitle, seasonPattern)
    }
    private static func position(_ episode: CatalogueEpisode) -> Int? {
        if let value = episode.parentPosition, value > 0 { return value }
        let subtitle = episode.subtitle.components(separatedBy: ": ").last ?? episode.subtitle
        return number(subtitle, positionPattern)
    }
    private static func date(_ episode: CatalogueEpisode) -> Date? {
        guard let value = episode.broadcastDate else { return nil }
        return fractionalDates.date(from: value) ?? plainDates.date(from: value)
    }
    /// BBC pages may arrive newest-first. Use explicit episode positions, then dates,
    /// and preserve source order when no comparable ordering metadata is supplied.
    static func ordered(_ episodes: [CatalogueEpisode]) -> [CatalogueEpisode] {
        // Work out each episode's keys once (not twice per comparison), then sort on them.
        let keyed = episodes.enumerated().map { offset, episode in
            (episode: episode, season: season(episode) ?? Int.max, position: position(episode) ?? Int.max,
             date: date(episode) ?? .distantFuture, offset: offset)
        }
        return keyed.sorted { a, b in
            if a.season != b.season { return a.season < b.season }
            if a.position != b.position { return a.position < b.position }
            if a.date != b.date { return a.date < b.date }
            return a.offset < b.offset
        }.map(\.episode)
    }
    private static let titleYearPattern = try! NSRegularExpression(pattern: "^\\s*((?:19|20)\\d{2})(?!\\d)")
    private static let extrasPattern = try! NSRegularExpression(
        pattern: "\\b(?:extras?|specials?|clips?|bonus|behind the scenes|highlights?|compilations?|trailers?|previews?|unseen|best of|shorts?)\\b",
        options: .caseInsensitive)
    /// BBC can send several separate groups with the same title (Strictly: four "Series 24 Extras" slices).
    /// Groups with the same display title become one, keeping the first group's id and dropping repeated episodes.
    static func mergedSeries(_ series: [CatalogueSeries]) -> [CatalogueSeries] {
        var order = [String](), merged = [String: CatalogueSeries](), seen = [String: Set<String>]()
        for group in series {
            let key = group.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var ids = seen[key] ?? []
            let added = group.episodes.filter { ids.insert($0.id).inserted }
            seen[key] = ids
            if let existing = merged[key] {
                merged[key] = CatalogueSeries(id: existing.id, title: existing.title, episodes: existing.episodes + added)
            } else {
                order.append(key)
                merged[key] = CatalogueSeries(id: group.id, title: group.title, episodes: added)
            }
        }
        return order.compactMap { merged[$0] }
    }
    /// "Series 24", "Series 24 Extras", "2026: …"; else the series most of the group's episode subtitles name.
    private static func seriesNumber(_ group: CatalogueSeries) -> Int? {
        if let n = number(group.title, seasonPattern) ?? number(group.title, titleYearPattern) { return n }
        var counts = [Int: Int]()
        for episode in group.episodes { if let n = number(episode.subtitle, seasonPattern) { counts[n, default: 0] += 1 } }
        return counts.max { ($0.value, $0.key) < ($1.value, $1.key) }?.key
    }
    /// Programme-page series tabs, with same-titled groups merged. Numbered series run oldest first (or newest
    /// first), each followed by its extras, specials and clips; an unnumbered group joins the series broadcast
    /// nearest to it (within six weeks). Groups that can't be tied to a series go at the end, by date.
    static func orderedSeries(_ series: [CatalogueSeries], newestFirst: Bool = false) -> [CatalogueSeries] {
        let groups = mergedSeries(series)
        struct Key { let series: CatalogueSeries; var number: Int?; var extra: Bool; let first: Date?; let last: Date?; let offset: Int }
        var keys = groups.enumerated().map { offset, group -> Key in
            let dates = group.episodes.compactMap(date)
            let title = group.title
            let extra = extrasPattern.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) != nil
            return Key(series: group, number: seriesNumber(group), extra: extra, first: dates.min(), last: dates.max(), offset: offset)
        }
        let spans = keys.compactMap { key -> (Int, Date, Date)? in
            guard !key.extra, let n = key.number, let first = key.first, let last = key.last else { return nil }
            return (n, first, last)
        }
        for index in keys.indices where keys[index].number == nil {
            guard let first = keys[index].first, let last = keys[index].last else { continue }
            let nearest = spans.map { n, start, end -> (Int, TimeInterval) in
                (n, last < start ? start.timeIntervalSince(last) : first > end ? first.timeIntervalSince(end) : 0)
            }.min { $0.1 < $1.1 }
            if let nearest, nearest.1 <= 42 * 86400 { keys[index].number = nearest.0; keys[index].extra = true }
        }
        return keys.sorted { a, b in
            switch (a.number, b.number) {
            case let (x?, y?):
                if x != y { return newestFirst ? x > y : x < y }
                if a.extra != b.extra { return !a.extra }
                return a.offset < b.offset
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil):
                switch (a.last, b.last) {
                case let (x?, y?) where x != y: return newestFirst ? x > y : x < y
                case (_?, nil): return true
                case (nil, _?): return false
                default: return a.offset < b.offset
                }
            }
        }.map(\.series)
    }
    static func next(after current: CatalogueEpisode, in show: CatalogueShow) -> CatalogueEpisode? {
        let candidates = show.episodes.filter { $0.id != current.id }
        if let order = position(current) {
            if let series = season(current) {
                // Sort by BBC episode position and explicit series number, rather
                // than assuming the API is oldest-first (some shows are reversed).
                let numbered = candidates.compactMap { episode -> (CatalogueEpisode, Int, Int)? in
                    guard let s = season(episode), let p = position(episode), s > series || (s == series && p > order) else { return nil }
                    return (episode, s, p)
                }
                if let next = numbered.min(by: { ($0.1, $0.2) < ($1.1, $1.2) }) { return next.0 }
            } else {
                let sameSeries = candidates.filter { $0.sliceID == current.sliceID && position($0).map { $0 > order } == true }
                if let next = sameSeries.min(by: { position($0)! < position($1)! }) { return next }
            }
        }
        if let released = date(current) {
            return candidates.filter { date($0).map { $0 > released } == true }
                .min { date($0)! < date($1)! }
        }
        // Without ordering metadata, leave the programme available to browse
        // rather than guessing that a reversed API list is chronological.
        return nil
    }
}

@MainActor final class WatchHistory: ObservableObject {
    @Published private(set) var records: [WatchRecord] = []
    @Published private(set) var warning: String?
    private let defaults: UserDefaults
    // Household sync: per-profile storage + sync state
    private static var key: String { "continueWatching-v1-" + ProfileStore.currentID }
    private static var removedKey: String { "continueWatching-removed-v1-" + ProfileStore.currentID }
    private var removed: [String: Date] = [:]
    /// Per-episode progress (Continue Watching keeps one record per programme, so earlier episodes would be forgotten).
    @Published private(set) var episodes: [String: EpisodeProgress] = [:]
    private var episodesRemoved: [String: Date] = [:]
    private static var episodesKey: String { "episodeProgress-v1-" + ProfileStore.currentID }
    private static var episodesRemovedKey: String { "episodeProgress-removed-v1-" + ProfileStore.currentID }
    static let episodeLimit = 600
    private var syncTask: Task<Void, Never>?
    private var lastSync = Date.distantPast
    private var observers: [NSObjectProtocol] = []
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        ProfileStore.migrateLegacy(defaults)   // Household sync
        loadLocal()
        startHASync()
    }
    private func loadLocal() {
        records = []; removed = [:]
        if let data = defaults.data(forKey: Self.key) {
            do {
                records = try JSONDecoder().decode([WatchRecord].self, from: data)
                    .filter { $0.position.isFinite && $0.duration.isFinite && $0.position >= 0 && $0.duration > 0 }
                    .sorted { $0.updatedAt > $1.updatedAt }
            } catch { warning = "Viewing history could not be read. New progress can still be saved." }
        }
        if let data = defaults.data(forKey: Self.removedKey),
           let saved = try? JSONDecoder().decode([String: Date].self, from: data) { removed = saved }
        episodes = [:]; episodesRemoved = [:]
        if let data = defaults.data(forKey: Self.episodesKey),
           let saved = try? JSONDecoder().decode([String: EpisodeProgress].self, from: data) { episodes = saved.filter { $0.value.duration > 0 } }
        if let data = defaults.data(forKey: Self.episodesRemovedKey),
           let saved = try? JSONDecoder().decode([String: Date].self, from: data) { episodesRemoved = saved }
    }
    func progress(for episodeID: String) -> EpisodeProgress? { episodes[episodeID] }
    /// Mark watched / Mark unwatched on the episode screen. Unwatched forgets the episode's progress.
    func setWatched(_ episodeID: String, _ watched: Bool, now: Date = Date()) {
        if watched {
            var value = episodes[episodeID] ?? EpisodeProgress(position: 1, duration: 1, completed: true, updatedAt: now)
            value.completed = true; value.position = value.duration; value.updatedAt = now
            episodes[episodeID] = value; episodesRemoved[episodeID] = nil
        } else {
            episodes[episodeID] = nil; episodesRemoved[episodeID] = now
        }
        persistEpisodes()
    }
    private func recordEpisode(_ id: String, position: Double, duration: Double, completed: Bool, now: Date) {
        var value = episodes[id] ?? EpisodeProgress(position: 0, duration: duration, completed: false, updatedAt: now)
        if abs(value.position - position) < 0.5, value.duration == duration, value.completed || !completed { return }
        value.position = min(position, duration); value.duration = duration
        value.completed = value.completed || completed; value.updatedAt = now
        episodes[id] = value; episodesRemoved[id] = nil
        if episodes.count > Self.episodeLimit {
            for key in episodes.sorted(by: { $0.value.updatedAt < $1.value.updatedAt }).prefix(episodes.count - Self.episodeLimit).map(\.key) { episodes[key] = nil }
        }
        persistEpisodes()
    }
    private func persistEpisodes() {
        if let data = try? JSONEncoder().encode(episodes) { defaults.set(data, forKey: Self.episodesKey) }
        if let data = try? JSONEncoder().encode(episodesRemoved) { defaults.set(data, forKey: Self.episodesRemovedKey) }
        scheduleHASync()
    }
    static func isComplete(position: Double, duration: Double, ended: Bool = false) -> Bool {
        guard position.isFinite, duration.isFinite, duration > 0 else { return false }
        return ended || (position / duration >= 0.95 && duration - position <= 120)
    }
    func resumePosition(for episodeID: String) -> Double {
        guard let record = records.first(where: { $0.episode.id == episodeID }), !record.completed else { return 0 }
        return record.position
    }
    func update(episode: CatalogueEpisode, show: CatalogueShow?, next: CatalogueEpisode?, position: Double, duration: Double, ended: Bool = false, now: Date = Date()) {
        guard position.isFinite, duration.isFinite, duration > 0, position >= 0, position >= 5 || ended else { return }
        let id = show?.id ?? episode.programme.showID ?? episode.id
        let completed = Self.isComplete(position: position, duration: duration, ended: ended)
        recordEpisode(episode.id, position: position, duration: duration, completed: completed, now: now)
        if let old = records.first(where: { $0.id == id }), old.episode.id == episode.id,
           abs(old.position - position) < 0.5, old.completed == completed { return }
        var compact = show
        compact?.episodes = []; compact?.indexedAt = nil
        let oldNext = records.first { $0.id == id && $0.episode.id == episode.id }?.nextEpisode
        let record = WatchRecord(id: id, episode: episode, show: compact, nextEpisode: next ?? oldNext,
                                 position: min(position, duration), duration: duration, completed: completed, updatedAt: now)
        records.removeAll { $0.id == id }; records.insert(record, at: 0)
        records = Array(records.prefix(40)); persist()
    }
    func remove(_ id: String) {
        records.removeAll { $0.id == id }
        removed[id] = Date(); saveRemoved()   // Household sync
        persist()
    }
    private func persist() {
        do { defaults.set(try JSONEncoder().encode(records), forKey: Self.key); warning = nil }
        catch { warning = "Viewing progress could not be saved." }
        scheduleHASync()   // Household sync
    }

    // MARK: - Household sync (optional household sync)
    private func saveRemoved() {
        if let data = try? JSONEncoder().encode(removed) { defaults.set(data, forKey: Self.removedKey) }
    }
    private func startHASync() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AppLifecycle.willEnterForeground, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.scheduleHASync(now: true) } })
        observers.append(nc.addObserver(forName: AppLifecycle.didEnterBackground, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.scheduleHASync(now: true) } })
        observers.append(nc.addObserver(forName: ProfileStore.changed, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.loadLocal(); self?.scheduleHASync(now: true) } })
        scheduleHASync(now: true)
        // Pick up the other Apple TV's progress while Beeb sits open: check once a minute while on screen.
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard let self else { return }
                if AppLifecycle.isActive, Date().timeIntervalSince(self.lastSync) > 55 {
                    self.scheduleHASync(now: true)
                }
            }
        }
    }
    /// Debounced: 3 s after the last change, but at least every 30 s while changes keep coming (playback).
    private func scheduleHASync(now: Bool = false) {
        let overdue = Date().timeIntervalSince(lastSync) > 30
        if overdue, syncTask != nil, !now { return }
        syncTask?.cancel()
        let delay: UInt64 = (now || overdue) ? 0 : 3_000_000_000
        syncTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard !Task.isCancelled else { return }
            await self?.haSync()
            self?.syncTask = nil
        }
    }
    private func haSync() async {
        lastSync = Date()
        let profile = ProfileStore.currentID
        guard let recordsJSON = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(records)),
              let reply = await BeebSyncClient.exchange(kind: "history", profile: profile, records: recordsJSON,
                                                        removed: removed.mapValues { $0.timeIntervalSinceReferenceDate }),
              profile == ProfileStore.currentID else { return }   // ignore a reply for a profile we've switched away from
        adopt(reply)
        let episodeRecords: [[String: Any]] = episodes.map { id, value in
            ["id": id, "position": value.position, "duration": value.duration, "completed": value.completed,
             "updatedAt": value.updatedAt.timeIntervalSinceReferenceDate]
        }
        guard let episodeReply = await BeebSyncClient.exchange(kind: "episodes", profile: profile, records: episodeRecords,
                                                               removed: episodesRemoved.mapValues { $0.timeIntervalSinceReferenceDate }),
              profile == ProfileStore.currentID else { return }
        adoptEpisodes(episodeReply)
    }
    /// Per episode the newest change wins; Mark unwatched (a removal) wins over progress that isn't newer.
    func adoptEpisodes(_ reply: [String: Any]) {
        var merged = episodes
        for item in reply["records"] as? [[String: Any]] ?? [] {
            guard let id = item["id"] as? String, let duration = item["duration"] as? Double, duration > 0, duration.isFinite,
                  let position = item["position"] as? Double, position.isFinite else { continue }
            let value = EpisodeProgress(position: max(0, min(position, duration)), duration: duration,
                                        completed: item["completed"] as? Bool ?? false,
                                        updatedAt: Date(timeIntervalSinceReferenceDate: item["updatedAt"] as? Double ?? 0))
            if merged[id].map({ value.updatedAt > $0.updatedAt }) ?? true { merged[id] = value }
        }
        var gone = episodesRemoved
        for (id, t) in reply["removed"] as? [String: Double] ?? [:] {
            let date = Date(timeIntervalSinceReferenceDate: t)
            if gone[id].map({ date > $0 }) ?? true { gone[id] = date }
        }
        for (id, t) in gone {
            if let value = merged[id] { if value.updatedAt > t { gone[id] = nil } else { merged[id] = nil } }
        }
        if merged.count > Self.episodeLimit {
            for key in merged.sorted(by: { $0.value.updatedAt < $1.value.updatedAt }).prefix(merged.count - Self.episodeLimit).map(\.key) { merged[key] = nil }
        }
        if merged != episodes || gone != episodesRemoved {
            episodes = merged; episodesRemoved = gone
            if let data = try? JSONEncoder().encode(episodes) { defaults.set(data, forKey: Self.episodesKey) }
            if let data = try? JSONEncoder().encode(episodesRemoved) { defaults.set(data, forKey: Self.episodesRemovedKey) }
        }
    }
    /// Merge the server's state with whatever changed locally while the request was in flight.
    private func adopt(_ reply: [String: Any]) {
        let decoder = JSONDecoder()
        let incoming: [WatchRecord] = (reply["records"] as? [Any] ?? []).compactMap { item in
            guard let data = try? JSONSerialization.data(withJSONObject: item) else { return nil }
            return try? decoder.decode(WatchRecord.self, from: data)
        }.filter { $0.position.isFinite && $0.duration.isFinite && $0.position >= 0 && $0.duration > 0 }
        var gone = removed
        for (id, t) in reply["removed"] as? [String: Double] ?? [:] {
            let date = Date(timeIntervalSinceReferenceDate: t)
            if gone[id].map({ date > $0 }) ?? true { gone[id] = date }
        }
        var byID: [String: WatchRecord] = [:]
        for record in records + incoming where byID[record.id].map({ record.updatedAt > $0.updatedAt }) ?? true {
            byID[record.id] = record
        }
        for (id, t) in gone {
            if let record = byID[id] { if record.updatedAt > t { gone[id] = nil } else { byID[id] = nil } }
        }
        let merged = Array(byID.values.sorted { $0.updatedAt > $1.updatedAt }.prefix(40))
        let encoder = JSONEncoder()
        if (try? encoder.encode(merged)) != (try? encoder.encode(records)) {
            records = merged
            if let data = try? encoder.encode(records) { defaults.set(data, forKey: Self.key) }
        }
        if gone != removed { removed = gone; saveRemoved() }
    }
}
