import Foundation

/// The programmes the fake BBC was asked for (checks run two at a time).
final class FetchLog: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []
    func add(_ id: String) { lock.lock(); ids.append(id); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return ids }
    func reset() { lock.lock(); ids = []; lock.unlock() }
}
final class TestClock { var now: Date; init(_ now: Date) { self.now = now } }
final class KeptShows { var ids: [String] = [] }

@main struct NewEpisodeTests {
    @MainActor static func main() async throws {
        // Whole seconds, so dates survive the JSON round trips of household sync exactly.
        let now = Date(timeIntervalSinceReferenceDate: 818_000_000)
        let day: TimeInterval = 86400
        func iso(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }
        func episode(_ id: String, series: Int = 1, number: Int, show: String = "b0000001", date: Date? = nil) -> CatalogueEpisode {
            var programme = Programme(id: id, title: "Example", summary: "A synopsis", image: URL(string: "https://example.org/\(id).jpg"), version: "v0000001", guidance: nil)
            programme.showID = show; programme.showTitle = "Example"; programme.episodeSubtitle = "Series \(series): \(number). Episode title"
            return CatalogueEpisode(programme: programme, subtitle: programme.episodeSubtitle!, duration: "1 hour", sliceID: "s\(series)",
                                    seriesTitle: "Series \(series)", parentPosition: number, broadcastDate: date.map(iso))
        }
        func programme(_ id: String, _ episodes: [CatalogueEpisode], single: Bool = false) -> CatalogueShow {
            CatalogueShow(id: id, title: "Programme \(id)", summary: "", image: URL(string: "https://example.org/\(id).jpg"), letter: "p", channel: "BBC",
                          categories: [], expectedEpisodes: episodes.count, singleEpisode: single, episodes: episodes, indexedAt: Date())
        }
        func compact(_ show: CatalogueShow) -> CatalogueShow { var copy = show; copy.episodes = []; copy.indexedAt = nil; return copy }
        func record(_ show: CatalogueShow, _ episode: CatalogueEpisode, completed: Bool = true, next: CatalogueEpisode? = nil, at: Date, found: Date? = nil) -> WatchRecord {
            WatchRecord(id: show.id, episode: episode, show: compact(show), nextEpisode: next, position: completed ? 3600 : 600, duration: 3600,
                        completed: completed, updatedAt: at, newEpisodeAt: found)
        }

        // Which finished programmes are watched for a new episode.
        let e1 = episode("p0000001", number: 1), e2 = episode("p0000002", number: 2), e3 = episode("p0000003", number: 3)
        let drama = programme("b0000001", [e2, e1])
        precondition(NewEpisodes.awaitsNewEpisode(record(drama, e2, at: now - day), now: now), "A finished episode with nothing after it is watched for a new one")
        precondition(!NewEpisodes.awaitsNewEpisode(record(drama, e1, next: e2, at: now), now: now), "A known next episode needs no check")
        precondition(!NewEpisodes.awaitsNewEpisode(record(drama, e2, completed: false, at: now), now: now), "A part-watched episode needs no check")
        precondition(!NewEpisodes.awaitsNewEpisode(record(drama, e2, at: now - 43 * day), now: now), "Only programmes finished in the last six weeks")
        let film = programme("b0000009", [episode("p0000090", number: 1, show: "b0000009")], single: true)
        precondition(!NewEpisodes.awaitsNewEpisode(record(film, film.episodes[0], at: now), now: now), "Films and one-offs are never checked")

        // Which programmes are due a check.
        let s1 = episode("p0000021", number: 1, show: "b0000002"), s2 = episode("p0000022", number: 2, show: "b0000002")
        let s3 = episode("p0000023", number: 3, show: "b0000002"), s4 = episode("p0000024", number: 4, show: "b0000002"), s5 = episode("p0000025", number: 5, show: "b0000002")
        let followed = programme("b0000002", [s2, s1])
        let longAgo = record(programme("b0000003", [e1]), e1, at: now - 60 * day)
        var due = NewEpisodes.due(records: [record(drama, e2, at: now - 3600), longAgo], saved: [compact(followed), compact(drama), compact(film)], nextCheck: [:], now: now)
        precondition(due.map(\.id) == ["b0000001", "b0000002"], "Finished programmes first, then Saved ones, each once; never films; long-finished ones only when Saved")
        due = NewEpisodes.due(records: [record(drama, e2, at: now - 3600)], saved: [compact(followed)], nextCheck: ["b0000001": now + 600, "b0000002": now - 1], now: now)
        precondition(due.map(\.id) == ["b0000002"], "A programme checked in the last hour waits its turn")
        // Opening Beeb: anything not checked in the last few minutes is due, however recently its hour started.
        let checkedAt: (TimeInterval) -> Date = { ago in now - ago + NewEpisodes.checkInterval }
        due = NewEpisodes.due(records: [record(drama, e2, at: now - 3600)], saved: [compact(followed)],
                              nextCheck: ["b0000001": checkedAt(20 * 60), "b0000002": checkedAt(2 * 60)], now: now, opening: true)
        precondition(due.map(\.id) == ["b0000001"], "Opening Beeb checks a programme checked 20 minutes ago, not one checked 2 minutes ago")
        due = NewEpisodes.due(records: [record(drama, e2, at: now - 3600)], saved: [compact(followed)],
                              nextCheck: ["b0000001": checkedAt(20 * 60), "b0000002": checkedAt(2 * 60)], now: now)
        precondition(due.isEmpty, "Without opening, both wait for their hour")

        // A watched programme: the episode after the one finished, once it's out.
        let finished = record(drama, e2, at: now - 7 * day)
        var outcome = NewEpisodes.outcome(record: finished, isSaved: false, savedAt: nil, alert: nil, fresh: programme("b0000001", [e3, e2, e1]), now: now)
        precondition(outcome.recordNext?.id == e3.id && outcome.saved == nil, "A newer episode after the one finished is found (BBC lists newest first)")
        outcome = NewEpisodes.outcome(record: finished, isSaved: false, savedAt: nil, alert: nil, fresh: programme("b0000001", [e2, e1]), now: now)
        precondition(outcome == NewEpisodes.Outcome(), "No newer episode yet: nothing changes")
        outcome = NewEpisodes.outcome(record: record(drama, e2, at: now - 50 * day), isSaved: false, savedAt: nil, alert: nil, fresh: programme("b0000001", [e3, e2, e1]), now: now)
        precondition(outcome.recordNext == nil, "Not after six weeks, unless Saved")
        outcome = NewEpisodes.outcome(record: record(drama, e2, at: now - 200 * day), isSaved: true, savedAt: now - 300 * day, alert: nil, fresh: programme("b0000001", [e3, e2, e1]), now: now)
        precondition(outcome.recordNext?.id == e3.id, "A Saved programme's finished record gets its new episode at any age")

        // A Saved programme's baseline.
        let savedAt = now - 30 * day, later = now + 7 * day
        let first = NewEpisodes.outcome(record: nil, isSaved: true, savedAt: savedAt, alert: nil, fresh: followed, now: now).saved
        precondition(first?.baseline?.id == s2.id && first?.pending == nil, "First check: the newest episode becomes the baseline, with no card")
        precondition(first?.baseline?.programme.image == nil && first?.baseline?.programme.summary.isEmpty == true, "Baselines keep only what ordering needs")
        outcome = NewEpisodes.outcome(record: nil, isSaved: true, savedAt: savedAt, alert: first, fresh: followed, now: now + 3 * 3600)
        precondition(outcome.saved == nil, "Nothing new: nothing to change or sync")
        let found = NewEpisodes.outcome(record: nil, isSaved: true, savedAt: savedAt, alert: first, fresh: programme("b0000002", [s3, s2, s1]), now: later).saved
        precondition(found?.pending?.id == s3.id && found?.foundAt == later && found?.updatedAt == later && found?.baseline?.id == s2.id, "A newer episode becomes the new episode")
        outcome = NewEpisodes.outcome(record: nil, isSaved: true, savedAt: savedAt, alert: found, fresh: programme("b0000002", [s4, s3, s2, s1]), now: later + day)
        precondition(outcome.saved == nil, "Further episodes don't replace the first new one")
        outcome = NewEpisodes.outcome(record: nil, isSaved: true, savedAt: savedAt, alert: found, fresh: programme("b0000002", [s4, s2]), now: later + day)
        precondition(outcome.saved?.pending?.id == s4.id, "A new episode that has left iPlayer gives way to the next one")
        outcome = NewEpisodes.outcome(record: nil, isSaved: true, savedAt: savedAt, alert: found, fresh: programme("b0000002", []), now: later + day)
        precondition(outcome.saved == nil, "An empty episode list changes nothing")
        var batch = NewEpisodes.outcome(record: nil, isSaved: true, savedAt: savedAt, alert: first, fresh: programme("b0000002", [s5, s4, s3, s2, s1]), now: later).saved!
        precondition(batch.pending?.id == s3.id && batch.latest?.id == s5.id, "A batch of new episodes starts at its first")
        batch.acknowledge(at: later + 60)
        precondition(batch.pending == nil && batch.baseline?.id == s5.id && batch.updatedAt == later + 60, "Watching or removing it moves the baseline past the batch")
        outcome = NewEpisodes.outcome(record: nil, isSaved: true, savedAt: savedAt, alert: batch, fresh: programme("b0000002", [s5, s4, s3, s2, s1]), now: later + 4 * 3600)
        precondition(outcome.saved == nil, "So the card doesn't come back for the same batch")
        let resaved = NewEpisodes.outcome(record: nil, isSaved: true, savedAt: later + 600, alert: first, fresh: programme("b0000002", [s3, s2, s1]), now: later + 3600).saved
        precondition(resaved?.pending == nil && resaved?.baseline?.id == s3.id && resaved?.since == later + 3600, "Episodes already out when a programme is (re)saved never count as new")
        // Nothing on iPlayer at the first check; old episodes coming back aren't new, a returning series is.
        let empty = NewEpisodes.outcome(record: nil, isSaved: true, savedAt: savedAt, alert: nil, fresh: programme("b0000004", []), now: now).saved!
        precondition(empty.baseline == nil && empty.since == now, "Nothing out at the first check: no baseline yet")
        let repeatEpisode = episode("p0000041", number: 1, show: "b0000004", date: now - 400 * day)
        let repeats = NewEpisodes.outcome(record: nil, isSaved: true, savedAt: savedAt, alert: empty, fresh: programme("b0000004", [repeatEpisode]), now: now + day).saved
        precondition(repeats?.pending == nil && repeats?.baseline?.id == repeatEpisode.id, "Old episodes coming back aren't new; they become the baseline")
        let returning1 = episode("p0000051", series: 2, number: 1, show: "b0000004", date: now + 60 * day)
        let returning2 = episode("p0000052", series: 2, number: 2, show: "b0000004", date: now + 67 * day)
        let comeback = NewEpisodes.outcome(record: nil, isSaved: true, savedAt: savedAt, alert: empty, fresh: programme("b0000004", [returning2, returning1]), now: now + 70 * day).saved
        precondition(comeback?.pending?.id == returning1.id, "A programme back months later: its first new episode")
        // A history record wins.
        outcome = NewEpisodes.outcome(record: record(followed, s1, completed: false, at: now), isSaved: true, savedAt: savedAt, alert: found,
                                      fresh: programme("b0000002", [s4, s3, s2, s1]), now: later + day)
        precondition(outcome.saved?.pending == nil && outcome.saved?.baseline?.id == s4.id && outcome.recordNext == nil, "With a history record there's no second card; the baseline keeps up")

        // Visibility and order.
        let c1 = episode("p0000061", number: 1, show: "b0000005")
        let d1 = episode("p0000071", number: 1, show: "b0000006"), d2 = episode("p0000072", number: 2, show: "b0000006")
        let f2 = episode("p0000082", number: 2, show: "b0000007")
        let g1 = episode("p0000091", number: 1, show: "b0000008"), g2 = episode("p0000092", number: 2, show: "b0000008")
        let resume = record(programme("b0000005", [c1]), c1, completed: false, at: now - 60)
        let upNext = record(programme("b0000006", [d2, d1]), d1, next: d2, at: now - 120)
        let nothingAfter = record(programme("b0000007", [f2]), f2, at: now - 30)
        let newEpisode = record(programme("b0000008", [g2, g1]), g1, next: g2, at: now - 20 * day, found: now)
        let alert = SavedEpisodeAlert(baseline: s2.orderingOnly, since: savedAt, pending: s3, latest: s3.orderingOnly, foundAt: now - 30, updatedAt: now - 30)
        let items = NewEpisodes.continueItems(records: [nothingAfter, resume, upNext, newEpisode], alerts: ["b0000002": alert, "b0000099": alert],
                                              saved: [compact(followed)])
        precondition(items.map(\.id) == ["b0000008", "b0000002", "b0000005", "b0000006"], "Newest first, a new episode at the front; no placeholder for a finished programme with nothing after it")
        precondition(items.map(\.label) == ["New episode", "New episode", "Resume · 50 min left", "Up next"], "Card labels")
        precondition(items[0].episode.id == g2.id && items[1].episode.id == s3.id && items[1].title == followed.title, "New episode cards show the new episode")
        precondition(items[1].progress == nil && items[2].progress.map { abs($0 - 1.0 / 6) < 0.01 } == true, "Only part-watched episodes have a progress line")
        let one = NewEpisodes.continueItems(records: [record(followed, s1, completed: false, at: now - 600)], alerts: ["b0000002": alert], saved: [compact(followed)])
        precondition(one.count == 1 && one[0].label.hasPrefix("Resume"), "The history record's card wins: one card per programme")
        precondition(NewEpisodes.continueItems(records: [], alerts: ["b0000002": alert], saved: []).isEmpty, "No card once the programme isn't Saved")

        // WatchHistory: applying checks, persistence, watching and removing.
        let suite = "BeebNewEpisodeTests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = WatchHistory(defaults: defaults)
        history.update(episode: e2, show: drama, next: nil, position: 3600, duration: 3600, ended: true, now: now - day)
        let finishedAt = history.records[0].updatedAt
        precondition(NewEpisodes.continueItems(records: history.records, alerts: history.savedAlerts, saved: []).isEmpty, "Finished with nothing after it: not shown")
        let dramaNow = programme("b0000001", [e3, e2, e1])
        precondition(history.applyCheck(dramaNow, for: "b0000001", isSaved: false, now: now), "A new episode gives a card")
        let alerted = history.records[0]
        precondition(alerted.hasNewEpisode && alerted.nextEpisode?.id == e3.id && alerted.newEpisodeAt == now, "The record gets the new episode")
        precondition(alerted.updatedAt == finishedAt.addingTimeInterval(0.001), "Only a hair newer, so anything newer from the other Apple TV still wins")
        precondition(history.progress(for: e3.id) == nil && history.progress(for: e2.id)?.completed == true, "Nothing is marked watched by a check")
        precondition(WatchHistory(defaults: defaults).records[0].hasNewEpisode, "The new episode persists")
        history.update(episode: e3, show: dramaNow, next: nil, position: 60, duration: 3600, now: now + 600)
        precondition(!history.records[0].completed && !history.records[0].hasNewEpisode, "Watching it turns the card into Resume")

        precondition(!history.applyCheck(followed, for: "b0000002", isSaved: true, savedAt: savedAt, now: now), "First check of a Saved programme: no card")
        precondition(history.savedAlerts["b0000002"]?.baseline?.id == s2.id && history.savedAlertsNeedSync, "Its baseline is kept, to sync")
        precondition(history.applyCheck(programme("b0000002", [s3, s2, s1]), for: "b0000002", isSaved: true, savedAt: savedAt, now: later), "A new episode of a Saved programme gives a card")
        let cards = NewEpisodes.continueItems(records: history.records, alerts: history.savedAlerts, saved: [compact(followed)])
        precondition(cards.first?.id == "b0000002" && cards.first?.episode.id == s3.id && cards.first?.label == "New episode", "It leads Continue Watching")
        history.dismissSavedAlert("b0000002", now: later + 60)
        precondition(history.savedAlerts["b0000002"]?.pending == nil && history.savedAlerts["b0000002"]?.baseline?.id == s3.id, "Removing the card moves the baseline on")
        precondition(!history.applyCheck(programme("b0000002", [s3, s2, s1]), for: "b0000002", isSaved: true, savedAt: savedAt, now: later + 4 * 3600), "So it doesn't come back")
        let s4Out = programme("b0000002", [s4, s3, s2, s1])
        precondition(history.applyCheck(s4Out, for: "b0000002", isSaved: true, savedAt: savedAt, now: later + 7 * day), "The next new episode does")
        history.update(episode: s4, show: s4Out, next: nil, position: 30, duration: 3600, now: later + 7 * day + 60)
        precondition(history.savedAlerts["b0000002"]?.pending == nil && history.savedAlerts["b0000002"]?.baseline?.id == s4.id, "Watching it clears the card for good")
        precondition(history.progress(for: s3.id) == nil && history.progress(for: s4.id)?.completed == false, "Only what was actually watched has progress")
        precondition(WatchHistory(defaults: defaults).savedAlerts == history.savedAlerts, "Saved programmes' states persist")

        // Household sync: the new state travels, and old builds can't undo it.
        let data = try JSONEncoder().encode(alerted)
        let decoded = try JSONDecoder().decode(WatchRecord.self, from: data)
        precondition(decoded.hasNewEpisode && decoded.newEpisodeAt == alerted.newEpisodeAt, "The new-episode state is part of the synced record")
        var legacyJSON = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        legacyJSON.removeValue(forKey: "newEpisodeAt")
        let legacy = try JSONDecoder().decode(WatchRecord.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
        precondition(legacy.newEpisodeAt == nil && !legacy.hasNewEpisode && legacy.nextEpisode?.id == e3.id, "Records from older builds still decode (as Up next)")
        func json(_ record: WatchRecord) -> Any { try! JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) }
        let syncSuite = "BeebNewEpisodeSyncTests-" + UUID().uuidString
        let syncDefaults = UserDefaults(suiteName: syncSuite)!
        defer { syncDefaults.removePersistentDomain(forName: syncSuite) }
        let tv = WatchHistory(defaults: syncDefaults)
        tv.update(episode: e2, show: drama, next: nil, position: 3600, duration: 3600, ended: true, now: now - day)
        let plain = tv.records[0]
        var fromOtherTV = plain
        fromOtherTV.nextEpisode = e3; fromOtherTV.newEpisodeAt = now; fromOtherTV.updatedAt = plain.updatedAt.addingTimeInterval(0.001)
        tv.adopt(["records": [json(fromOtherTV)], "removed": [String: Double]()])
        precondition(tv.records[0].hasNewEpisode && tv.records[0].nextEpisode?.id == e3.id, "A new episode found by the other Apple TV arrives through sync")
        tv.adopt(["records": [json(plain)], "removed": [String: Double]()])
        precondition(tv.records[0].hasNewEpisode, "An older build's copy of the record (without the new state) doesn't undo it")
        var watchingThere = plain
        watchingThere.episode = e3; watchingThere.completed = false; watchingThere.position = 300; watchingThere.updatedAt = now + 600
        tv.adopt(["records": [json(watchingThere)], "removed": [String: Double]()])
        precondition(tv.records[0].episode.id == e3.id && !tv.records[0].completed && !tv.records[0].hasNewEpisode, "Starting the new episode on the other Apple TV wins")

        let older = SavedEpisodeAlert(baseline: s2.orderingOnly, since: savedAt, updatedAt: now - 100)
        var newer = older; newer.pending = s3; newer.updatedAt = now
        let merged = NewEpisodes.merged(local: ["b0000002": older, "b0000010": older], remote: ["b0000002": newer, "b0000011": older])
        precondition(merged["b0000002"] == newer && merged.count == 3, "Per programme the newest change wins, and programmes from both Apple TVs are kept")
        precondition(NewEpisodes.merged(local: ["b0000002": newer], remote: ["b0000002": older])["b0000002"] == newer, "An older remote state doesn't undo a newer local one")
        func alertsReply(_ shows: [String: SavedEpisodeAlert], at: Date) -> [String: Any] {
            let showsJSON = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(shows))
            let entry: [String: Any] = ["id": "newEpisodes", "updatedAt": at.timeIntervalSinceReferenceDate, "shows": showsJSON]
            return ["records": [entry], "removed": [String: Double]()]
        }
        let local = history.savedAlerts["b0000002"]!
        var staleRemote = local; staleRemote.pending = s3; staleRemote.updatedAt = local.updatedAt - 1000
        let otherProgramme = SavedEpisodeAlert(baseline: nil, since: now, updatedAt: now)
        history.adoptSavedAlerts(alertsReply(["b0000002": staleRemote, "b0000012": otherProgramme], at: now + 1))
        precondition(history.savedAlerts["b0000002"] == local && history.savedAlerts["b0000012"] == otherProgramme, "Merged programme by programme through sync")
        precondition(history.savedAlertsNeedSync, "What the server lacks goes back up on the next sync")
        history.adoptSavedAlerts(alertsReply(history.savedAlerts, at: now + 2))
        precondition(!history.savedAlertsNeedSync && history.savedAlerts.count == 2, "Once the server has everything there's nothing more to send")

        // The background check itself, with a fake BBC: throttled, retried after a failure, quiet during playback.
        let log = FetchLog()
        let bbc: [String: CatalogueShow] = ["b0000001": dramaNow, "b0000002": followed]
        let fetch: (CatalogueShow) async throws -> CatalogueShow = { show in
            log.add(show.id)
            guard let fresh = bbc[show.id] else { throw BBCError.message("Offline") }
            return fresh
        }
        let runSuite = "BeebNewEpisodeRunTests-" + UUID().uuidString
        let runDefaults = UserDefaults(suiteName: runSuite)!
        defer { runDefaults.removePersistentDomain(forName: runSuite) }
        let runner = WatchHistory(defaults: runDefaults)
        runner.update(episode: e2, show: drama, next: nil, position: 3600, duration: 3600, ended: true, now: now - day)
        let unreachable = programme("b0000013", [episode("p0000131", number: 1, show: "b0000013")])
        let clock = TestClock(now)
        let kept = KeptShows()
        let savedList = [compact(followed), compact(unreachable)]
        await runner.checkForNewEpisodes(saved: savedList, fetch: fetch, keep: { _, id in kept.ids.append(id) }, clock: { clock.now })
        precondition(Set(log.all) == ["b0000001", "b0000002", "b0000013"] && log.all.count == 3, "Each due programme is checked once")
        precondition(runner.records[0].hasNewEpisode && kept.ids == ["b0000001"], "The finished programme gets its new episode, kept in memory for a quick start")
        precondition(runner.savedAlerts["b0000002"]?.baseline?.id == s2.id && runner.savedAlerts["b0000002"]?.pending == nil, "The Saved programme gets its baseline")
        precondition(runner.nextNewEpisodeCheck(for: "b0000002") == now + NewEpisodes.checkInterval, "Checked again in an hour")
        precondition(runner.nextNewEpisodeCheck(for: "b0000013") == now + NewEpisodes.retryInterval, "A failed check is tried again in half an hour")
        log.reset(); clock.now = now + 600
        await runner.checkForNewEpisodes(saved: savedList, fetch: fetch, clock: { clock.now })
        precondition(log.all.isEmpty, "Nothing is checked again within the throttle")
        clock.now = now + 31 * 60
        await runner.checkForNewEpisodes(saved: savedList, fetch: fetch, clock: { clock.now })
        precondition(log.all == ["b0000013"], "The failed check is retried after half an hour")
        log.reset(); clock.now = now + NewEpisodes.checkInterval + 60
        let reloaded = WatchHistory(defaults: runDefaults)
        precondition(reloaded.nextNewEpisodeCheck(for: "b0000002") == now + NewEpisodes.checkInterval, "Check times persist")
        let playing = Task { @MainActor in
            await runner.checkForNewEpisodes(saved: savedList, fetch: fetch, busy: { true }, clock: { clock.now })
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        playing.cancel()
        await playing.value
        precondition(log.all.isEmpty, "Nothing is fetched while something plays")
        await runner.checkForNewEpisodes(saved: savedList, fetch: fetch, clock: { clock.now })
        precondition(Set(log.all) == ["b0000002", "b0000013"], "After an hour the Saved programmes are checked again (the watched one already has its new episode)")
        print("PASS: new-episode candidates and throttling, watched and Saved new episodes, baselines, placeholders gone, card order, persistence, sync merge, background check")
    }
}
