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
    /// When a background check found `nextEpisode` after the episode had been finished: the card says "New episode"
    /// (not "Up next") and moves to the front. Optional, so history saved or synced by older builds still decodes;
    /// older builds ignore it and show the card as "Up next".
    var newEpisodeAt: Date? = nil
    var target: Programme? { completed ? nextEpisode?.programme : episode.programme }
    var fraction: Double { min(1, max(0, position / max(1, duration))) }
    var remainingMinutes: Int { max(1, Int(ceil((duration - position) / 60))) }
    /// A finished episode whose next episode turned up later.
    var hasNewEpisode: Bool { completed && nextEpisode != nil && newEpisodeAt != nil }
    /// Continue Watching order: finding a new episode moves the programme to the front.
    var sortDate: Date { max(updatedAt, newEpisodeAt ?? updatedAt) }
}

/// New-episode state of one Saved programme (per profile, shared by the household through sync).
/// - `baseline`: the newest episode when the programme was first checked after being saved, or when its last new
///   episode was watched or removed. Only episodes after it count as new. Nil when nothing was on iPlayer then: an
///   episode released since `since` counts instead.
/// - `pending`: the first episode after the baseline, once one turns up (its "New episode" card).
/// - `latest`: the newest episode when `pending` was found. Watching or removing the card moves the baseline here,
///   so the rest of the same batch doesn't bring the card straight back.
struct SavedEpisodeAlert: Codable, Equatable {
    var baseline: CatalogueEpisode?
    var since: Date
    var pending: CatalogueEpisode? = nil
    var latest: CatalogueEpisode? = nil
    var foundAt: Date? = nil
    var updatedAt: Date
    /// The new episode was watched, or its card removed: only later episodes count from now on.
    mutating func acknowledge(at now: Date) {
        guard let pending else { return }
        baseline = latest ?? pending.orderingOnly
        self.pending = nil; latest = nil; foundAt = nil; updatedAt = now
    }
}

extension CatalogueEpisode {
    /// Only what episode ordering needs (series, position, date, slice), for new-episode baselines.
    var orderingOnly: CatalogueEpisode {
        let source = programme
        var copy = Programme(id: source.id, title: source.title, summary: "", image: nil, version: "", guidance: nil)
        copy.showID = source.showID
        return CatalogueEpisode(programme: copy, subtitle: subtitle, duration: "", sliceID: sliceID, seriesTitle: seriesTitle,
                                parentPosition: parentPosition, broadcastDate: broadcastDate)
    }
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

extension EpisodeSequence {
    /// The newest episode in story order: the last one, then on through `next(after:)` while it finds a later one,
    /// so no episode already listed ever counts as after it.
    static func newest(in show: CatalogueShow) -> CatalogueEpisode? {
        guard var current = ordered(show.episodes).last else { return nil }
        var seen: Set<String> = [current.id]
        while let later = next(after: current, in: show), seen.insert(later.id).inserted { current = later }
        return current
    }
    /// The first episode in story order released after `cutoff` (nil when none is, or none has a release date).
    static func firstReleased(after cutoff: Date, in show: CatalogueShow) -> CatalogueEpisode? {
        ordered(show.episodes.filter { episode in date(episode).map { $0 > cutoff } ?? false }).first
    }
}

/// One Continue Watching card: a viewing-history record, or a new episode of a Saved programme.
enum ContinueItem: Identifiable {
    case record(WatchRecord)
    case saved(show: CatalogueShow, alert: SavedEpisodeAlert, episode: CatalogueEpisode)
    var id: String {
        switch self {
        case .record(let record): return record.id
        case .saved(let show, _, _): return show.id
        }
    }
    var sortDate: Date {
        switch self {
        case .record(let record): return record.sortDate
        case .saved(_, let alert, _): return alert.foundAt ?? alert.updatedAt
        }
    }
    /// The episode the card shows and plays: the part-watched one, else the next or new one.
    var episode: CatalogueEpisode {
        switch self {
        case .record(let record): return record.completed ? record.nextEpisode ?? record.episode : record.episode
        case .saved(_, _, let episode): return episode
        }
    }
    var title: String {
        switch self {
        case .record(let record): return record.show?.title ?? episode.programme.showTitle ?? episode.programme.title
        case .saved(let show, _, _): return show.title
        }
    }
    var showImage: URL? {
        switch self {
        case .record(let record): return record.show?.image
        case .saved(let show, _, _): return show.image
        }
    }
    /// How far the part-watched episode has got; nil for next and new episodes.
    var progress: Double? {
        if case .record(let record) = self, !record.completed { return record.fraction }
        return nil
    }
    /// The line above the title.
    var label: String {
        switch self {
        case .record(let record):
            if !record.completed { return "Resume · \(record.remainingMinutes) min left" }
            return record.hasNewEpisode ? "New episode" : "Up next"
        case .saved: return "New episode"
        }
    }
}

/// "New episode" in Continue Watching, as decisions without the network (WatchHistory.checkForNewEpisodes runs the
/// checks): which programmes to check, what a fresh episode list means for them, and which cards to show.
enum NewEpisodes {
    /// Each programme is checked at most this often (the times are kept per profile, on each Apple TV); while Beeb
    /// stays open on Home it looks again this often too.
    static let checkInterval: TimeInterval = 3600
    /// When Beeb is opened or comes back to the front, every programme is checked again unless it was checked in
    /// the last few minutes (so flicking in and out, or Control Centre, doesn't repeat the requests).
    static let openingGap: TimeInterval = 5 * 60
    /// A failed check is tried again after this long.
    static let retryInterval: TimeInterval = 30 * 60
    /// A finished programme is watched for a new episode for this long; a Saved one always.
    static let watchedWindow: TimeInterval = 42 * 86400
    /// Programmes checked at a time.
    static let concurrency = 2
    /// Saved programmes with new-episode state kept (the household server keeps up to 300 Saved programmes).
    static let alertLimit = 300

    /// Finished, with no known next episode, in the last six weeks, and not a film or one-off.
    static func awaitsNewEpisode(_ record: WatchRecord, now: Date) -> Bool {
        record.completed && record.nextEpisode == nil && record.show.map { !$0.singleEpisode } == true
            && now.timeIntervalSince(record.updatedAt) < watchedWindow
    }
    /// The programmes due a check: recently finished ones first, then Saved ones (films and one-offs never).
    /// `opening`: Beeb has just been opened, so anything not checked in the last `openingGap` is due.
    static func due(records: [WatchRecord], saved: [CatalogueShow], nextCheck: [String: Date], now: Date, opening: Bool = false) -> [CatalogueShow] {
        let dueBy = opening ? now.addingTimeInterval(checkInterval - openingGap) : now
        let finished = records.filter { awaitsNewEpisode($0, now: now) }.sorted { $0.updatedAt > $1.updatedAt }.compactMap(\.show)
        var seen = Set<String>(), shows = [CatalogueShow]()
        for show in finished + saved where !show.singleEpisode {
            guard seen.insert(show.id).inserted else { continue }
            if (nextCheck[show.id] ?? .distantPast) <= dueBy { shows.append(show) }
        }
        return shows
    }
    /// What one fresh episode list means for a programme.
    struct Outcome: Equatable {
        /// The finished episode's history record gets this as its new episode.
        var recordNext: CatalogueEpisode?
        /// The Saved programme's new state (nil: unchanged).
        var saved: SavedEpisodeAlert?
    }
    /// - A finished record with nothing after it (in the last six weeks, or any time for a Saved programme) gets the
    ///   episode after the one finished, if there is one now.
    /// - A Saved programme: the first check after it was saved notes its newest episode as the baseline, with no
    ///   card. Later, the first episode after the baseline becomes its "New episode". A history record wins (no
    ///   second card): the baseline just keeps up, so nothing already out returns as new if that card is removed.
    static func outcome(record: WatchRecord?, isSaved: Bool, savedAt: Date?, alert: SavedEpisodeAlert?,
                        fresh: CatalogueShow, now: Date) -> Outcome {
        var result = Outcome()
        if let record, record.completed, record.nextEpisode == nil, record.show?.singleEpisode != true,
           isSaved || now.timeIntervalSince(record.updatedAt) < watchedWindow {
            result.recordNext = EpisodeSequence.next(after: record.episode, in: fresh)
        }
        guard isSaved else { return result }
        let newest = EpisodeSequence.newest(in: fresh)?.orderingOnly
        // State from before the programme was (last) saved doesn't count: start again.
        guard let alert, savedAt.map({ alert.since >= $0 }) ?? true else {
            result.saved = SavedEpisodeAlert(baseline: newest, since: max(now, savedAt ?? now), updatedAt: now)
            return result
        }
        var entry = alert
        if record != nil {
            entry.pending = nil; entry.latest = nil; entry.foundAt = nil
            if let newest { entry.baseline = newest }
        } else if !fresh.episodes.isEmpty {   // an empty list (nothing on iPlayer just now) changes nothing
            if let pending = entry.pending, !fresh.episodes.contains(where: { $0.id == pending.id }) {
                entry.pending = nil; entry.latest = nil; entry.foundAt = nil   // it has left iPlayer: look again
            }
            if entry.pending == nil {
                if let found = firstNew(after: entry, in: fresh) {
                    entry.pending = found; entry.latest = newest; entry.foundAt = now
                } else if entry.baseline == nil {
                    entry.baseline = newest   // episodes again, but none new: they become the baseline
                }
            }
        }
        if !sameState(entry, alert) { entry.updatedAt = now; result.saved = entry }
        return result
    }
    /// The first episode after the baseline; without one (nothing was on iPlayer), the first released since then.
    private static func firstNew(after alert: SavedEpisodeAlert, in show: CatalogueShow) -> CatalogueEpisode? {
        if let baseline = alert.baseline { return EpisodeSequence.next(after: baseline, in: show) }
        return EpisodeSequence.firstReleased(after: alert.since.addingTimeInterval(-86400), in: show)
    }
    private static func sameState(_ a: SavedEpisodeAlert, _ b: SavedEpisodeAlert?) -> Bool {
        guard var b else { return false }
        b.updatedAt = a.updatedAt
        return a == b
    }
    /// Continue Watching, newest first: part-watched episodes, next and new episodes, and new episodes of Saved
    /// programmes that have no history record of their own (the record's card wins). A finished episode with
    /// nothing after it isn't shown: its record stays in history (resume points, sync) and its card comes back
    /// when a new episode is found.
    static func continueItems(records: [WatchRecord], alerts: [String: SavedEpisodeAlert], saved: [CatalogueShow]) -> [ContinueItem] {
        var items = records.filter { !$0.completed || $0.nextEpisode != nil }.map(ContinueItem.record)
        let historyIDs = Set(records.map(\.id))
        var seen = Set<String>()
        for show in saved where !historyIDs.contains(show.id) {
            guard seen.insert(show.id).inserted, let alert = alerts[show.id], let episode = alert.pending else { continue }
            items.append(.saved(show: show, alert: alert, episode: episode))
        }
        return items.enumerated().sorted { a, b in
            a.element.sortDate != b.element.sortDate ? a.element.sortDate > b.element.sortDate : a.offset < b.offset
        }.map(\.element)
    }
    /// Two Apple TVs' Saved new-episode states: per programme, the newest change wins.
    static func merged(local: [String: SavedEpisodeAlert], remote: [String: SavedEpisodeAlert]) -> [String: SavedEpisodeAlert] {
        var result = local
        for (id, alert) in remote where result[id].map({ alert.updatedAt > $0.updatedAt }) ?? true { result[id] = alert }
        return capped(result)
    }
    /// At most `alertLimit` programmes, keeping the most recently changed.
    static func capped(_ alerts: [String: SavedEpisodeAlert]) -> [String: SavedEpisodeAlert] {
        guard alerts.count > alertLimit else { return alerts }
        let kept = alerts.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(alertLimit)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }
}

/// One programme's background check, with what was known when it started: a result worked out away from the main
/// thread is used only if nothing changed meanwhile.
struct NewEpisodeCheck {
    let show: CatalogueShow
    let record: WatchRecord?
    let isSaved: Bool
    let savedAt: Date?
    let alert: SavedEpisodeAlert?
    let now: Date
    func outcome(with fresh: CatalogueShow) -> NewEpisodes.Outcome {
        NewEpisodes.outcome(record: record, isSaved: isSaved, savedAt: savedAt, alert: alert, fresh: fresh, now: now)
    }
}
private enum NewEpisodeCheckResult {
    case checked(CatalogueShow, NewEpisodes.Outcome)
    case failed
    /// Cancelled because playback started (or the check was stopped): not a failure.
    case stopped
}
private enum NewEpisodeBatchEvent {
    case done(String, NewEpisodeCheckResult)
    case playbackStarted
    case watcherStopped
}
/// Saved new-episode states as stored on this Apple TV; `updatedAt` is the synced record's time.
private struct SavedAlertsFile: Codable {
    var updatedAt: Date
    var shows: [String: SavedEpisodeAlert]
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
    /// New episodes of Saved programmes (by programme id); see SavedEpisodeAlert and checkForNewEpisodes.
    @Published private(set) var savedAlerts: [String: SavedEpisodeAlert] = [:]
    /// The profile whose history is loaded (the new-episode check restarts when it changes).
    @Published private(set) var profileID = ""
    /// Time of this profile's synced Saved new-episode record, and whether it has changes the server hasn't had.
    private var savedAlertsAt = Date(timeIntervalSinceReferenceDate: 0)
    private(set) var savedAlertsNeedSync = false
    private var lastAlertSync = Date.distantPast
    /// When each programme is next due a new-episode check (this Apple TV only).
    private var nextCheck: [String: Date] = [:]
    private static var savedAlertsKey: String { "newEpisodeAlerts-v1-" + ProfileStore.currentID }
    private static var checksKey: String { "newEpisodeChecks-v1-" + ProfileStore.currentID }
    private static let savedAlertsRecordID = "newEpisodes"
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
        profileID = ProfileStore.currentID
        savedAlerts = [:]; savedAlertsAt = Date(timeIntervalSinceReferenceDate: 0); savedAlertsNeedSync = false
        lastAlertSync = .distantPast; nextCheck = [:]
        if let data = defaults.data(forKey: Self.savedAlertsKey), let file = try? JSONDecoder().decode(SavedAlertsFile.self, from: data) {
            savedAlerts = file.shows; savedAlertsAt = file.updatedAt
        }
        if let data = defaults.data(forKey: Self.checksKey), let saved = try? JSONDecoder().decode([String: Date].self, from: data) { nextCheck = saved }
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
        // Watching a Saved programme clears its "New episode" card for good (its own record takes over).
        if var alert = savedAlerts[id], alert.pending != nil { alert.acknowledge(at: now); setSavedAlert(alert, for: id) }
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
        // Saved programmes' new episodes change rarely: sent when they have, else picked up every five minutes.
        if savedAlertsNeedSync || Date().timeIntervalSince(lastAlertSync) > 300 { await syncSavedAlerts(profile: profile) }
    }
    /// Saved programmes' new-episode states travel as one record ("newEpisodes") of the existing "settings" kind
    /// under the profile's own id, which older builds never send, so the server needs no change. The server keeps
    /// whichever whole record is newer; the states inside are merged programme by programme here, and a merge the
    /// server lacks goes back up on the next sync.
    private func syncSavedAlerts(profile: String) async {
        guard let shows = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(savedAlerts)) else { return }
        let record: [String: Any] = ["id": Self.savedAlertsRecordID, "updatedAt": savedAlertsAt.timeIntervalSinceReferenceDate, "shows": shows]
        guard let reply = await BeebSyncClient.exchange(kind: "settings", profile: profile, records: [record], removed: [:]),
              profile == ProfileStore.currentID else { return }
        lastAlertSync = Date()
        adoptSavedAlerts(reply)
    }
    /// Merges the household's Saved new-episode states with this Apple TV's: per programme, the newest change wins.
    func adoptSavedAlerts(_ reply: [String: Any]) {
        guard let item = (reply["records"] as? [[String: Any]])?.first(where: { $0["id"] as? String == Self.savedAlertsRecordID }) else {
            if !savedAlerts.isEmpty { savedAlertsNeedSync = true }
            return
        }
        let remoteAt = Date(timeIntervalSinceReferenceDate: item["updatedAt"] as? Double ?? 0)
        var remote: [String: SavedEpisodeAlert] = [:]
        let decoder = JSONDecoder()
        for (id, value) in item["shows"] as? [String: Any] ?? [:] {
            guard let data = try? JSONSerialization.data(withJSONObject: value),
                  let alert = try? decoder.decode(SavedEpisodeAlert.self, from: data) else { continue }
            remote[id] = alert
        }
        let merged = NewEpisodes.merged(local: savedAlerts, remote: remote)
        if merged != savedAlerts { savedAlerts = merged }
        if merged == remote {
            savedAlertsAt = remoteAt; savedAlertsNeedSync = false
        } else {
            // Newer than the server's copy, so it replaces it next time.
            savedAlertsAt = max(Date(), remoteAt.addingTimeInterval(0.001)); savedAlertsNeedSync = true
        }
        persistSavedAlerts()
    }
    private func persistSavedAlerts() {
        if let data = try? JSONEncoder().encode(SavedAlertsFile(updatedAt: savedAlertsAt, shows: savedAlerts)) {
            defaults.set(data, forKey: Self.savedAlertsKey)
        }
    }
    private func setSavedAlert(_ alert: SavedEpisodeAlert, for id: String) {
        var alerts = savedAlerts
        alerts[id] = alert
        savedAlerts = NewEpisodes.capped(alerts)
        savedAlertsAt = max(Date(), savedAlertsAt.addingTimeInterval(0.001)); savedAlertsNeedSync = true
        persistSavedAlerts()
        scheduleHASync()
    }
    /// "Remove from Continue Watching" on a Saved programme's new episode: it comes back only for a later episode.
    func dismissSavedAlert(_ id: String, now: Date = Date()) {
        guard var alert = savedAlerts[id], alert.pending != nil else { return }
        alert.acknowledge(at: now)
        setSavedAlert(alert, for: id)
    }

    // MARK: - New episodes (quiet background check)
    /// Looks for newer episodes of programmes finished in the last six weeks with nothing after them (not films or
    /// one-offs) and of every Saved programme, each at most every hour (a failed check is tried again after
    /// half an hour), or, when `opening` (Beeb has just been opened), anything not checked in the last few minutes. Two at a time, never while something plays (`busy`; checks under way are cancelled when
    /// playback starts and tried again once it ends), and only for the profile it started with.
    /// `fetch` returns a programme's current episode list; `keep` hears of programmes that now have a new-episode
    /// card, with their fresh copy (so choosing the card can start at once).
    func checkForNewEpisodes(saved: [CatalogueShow], savedAt: [String: Date] = [:], opening: Bool = false,
                             fetch: @escaping (CatalogueShow) async throws -> CatalogueShow,
                             busy: @escaping @MainActor () -> Bool = { false },
                             keep: @escaping @MainActor (CatalogueShow, String) -> Void = { _, _ in },
                             clock: @escaping () -> Date = { Date() }) async {
        let profile = ProfileStore.currentID
        let savedIDs = Set(saved.map(\.id))
        var queue = NewEpisodes.due(records: records, saved: saved, nextCheck: nextCheck, now: clock(), opening: opening)
        while !queue.isEmpty {
            while busy() {
                do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
            }
            guard !Task.isCancelled, profile == ProfileStore.currentID else { return }
            let now = clock()
            let checks = queue.prefix(NewEpisodes.concurrency).map { show in
                NewEpisodeCheck(show: show, record: records.first(where: { $0.id == show.id }), isSaved: savedIDs.contains(show.id),
                                savedAt: savedAt[show.id], alert: savedAlerts[show.id], now: now)
            }
            let results = await Self.run(checks, fetch: fetch, busy: busy)
            guard !Task.isCancelled, profile == ProfileStore.currentID else { return }
            for check in checks {
                let id = check.show.id
                switch results[id] {
                case .checked(let fresh, let outcome)?:
                    if applyCheck(fresh, for: id, isSaved: check.isSaved, savedAt: check.savedAt, now: now, precomputed: (check: check, outcome: outcome)) {
                        keep(fresh, id)
                    }
                    nextCheck[id] = now.addingTimeInterval(NewEpisodes.checkInterval)
                case .failed?:
                    nextCheck[id] = now.addingTimeInterval(NewEpisodes.retryInterval)
                case .stopped?, nil:
                    continue   // stopped for playback: stays queued until it ends
                }
                queue.removeAll { $0.id == id }
            }
            saveChecks(now: now)
            do { try await Task.sleep(nanoseconds: 300_000_000) } catch { return }
        }
    }
    /// One batch of checks together, off the main thread; if playback starts meanwhile, the requests still under way
    /// are cancelled.
    private static func run(_ checks: [NewEpisodeCheck], fetch: @escaping (CatalogueShow) async throws -> CatalogueShow,
                            busy: @escaping @MainActor () -> Bool) async -> [String: NewEpisodeCheckResult] {
        await withTaskGroup(of: NewEpisodeBatchEvent.self, returning: [String: NewEpisodeCheckResult].self) { group in
            for check in checks {
                group.addTask(priority: .utility) {
                    do {
                        let fresh = try await fetch(check.show)
                        return .done(check.show.id, .checked(fresh, check.outcome(with: fresh)))
                    } catch {
                        return .done(check.show.id, Task.isCancelled ? .stopped : .failed)
                    }
                }
            }
            group.addTask(priority: .utility) {
                while !Task.isCancelled {
                    if await busy() { return .playbackStarted }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                return .watcherStopped
            }
            var results: [String: NewEpisodeCheckResult] = [:]
            while let event = await group.next() {
                switch event {
                case .done(let id, let result):
                    results[id] = result
                    if results.count == checks.count { group.cancelAll() }   // all back: stop the watcher
                case .playbackStarted:
                    group.cancelAll()
                case .watcherStopped:
                    break
                }
            }
            return results
        }
    }
    /// Applies one programme's fresh episode list (see NewEpisodes.outcome) and returns whether the programme now
    /// has a new-episode card. Never touches per-episode progress: nothing is marked watched.
    @discardableResult
    func applyCheck(_ fresh: CatalogueShow, for id: String, isSaved: Bool, savedAt: Date? = nil, now: Date = Date(),
                    precomputed: (check: NewEpisodeCheck, outcome: NewEpisodes.Outcome)? = nil) -> Bool {
        let record = records.first { $0.id == id }
        let alert = savedAlerts[id]
        let outcome: NewEpisodes.Outcome
        if let precomputed, precomputed.check.record?.updatedAt == record?.updatedAt,
           precomputed.check.record?.episode.id == record?.episode.id, precomputed.check.alert == alert {
            outcome = precomputed.outcome
        } else {
            outcome = NewEpisodes.outcome(record: record, isSaved: isSaved, savedAt: savedAt, alert: alert, fresh: fresh, now: now)
        }
        if let next = outcome.recordNext, let index = records.firstIndex(where: { $0.id == id }) {
            var updated = records[index]
            updated.nextEpisode = next
            updated.newEpisodeAt = now
            // A hair newer, so household sync passes it on (older builds keep it and show "Up next"), while anything
            // really newer from the other Apple TV, such as starting the new episode there, still wins.
            updated.updatedAt = updated.updatedAt.addingTimeInterval(0.001)
            records[index] = updated
            persist()
        }
        if let changed = outcome.saved { setSavedAlert(changed, for: id) }
        if let current = records.first(where: { $0.id == id }) { return current.hasNewEpisode }
        return isSaved && savedAlerts[id]?.pending != nil
    }
    /// When a programme is next due a check (nil: due now).
    func nextNewEpisodeCheck(for id: String) -> Date? { nextCheck[id] }
    private func saveChecks(now: Date) {
        nextCheck = nextCheck.filter { now.timeIntervalSince($0.value) < 30 * 86400 }
        if let data = try? JSONEncoder().encode(nextCheck) { defaults.set(data, forKey: Self.checksKey) }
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
    func adopt(_ reply: [String: Any]) {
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
