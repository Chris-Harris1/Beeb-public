// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import AVKit
#if os(tvOS)
import CoreMedia
#endif

@MainActor private struct PlaybackTracking {
    let history: WatchHistory
    let episode: CatalogueEpisode
    let show: CatalogueShow?
    let next: CatalogueEpisode?
    let resumePosition: Double
}

/// Start-up timings of the latest playback, shown on the Stats overlay ("Start-up" line). Diagnostic only.
@MainActor enum PlaybackStartup {
    private static var began = Date.distantPast
    private(set) static var marks: [(name: String, at: Double)] = []
    static func reset() { began = Date(); marks = [] }
    /// Record a phase as finished now (seconds since the start request); each phase is recorded once.
    static func mark(_ name: String) {
        guard !marks.contains(where: { $0.name == name }) else { return }
        marks.append((name, Date().timeIntervalSince(began)))
    }
    static var lines: [String] {
        guard !marks.isEmpty else { return [] }
        var previous = 0.0
        let phases = marks.map { mark -> String in
            defer { previous = mark.at }
            return String(format: "%@ %.1f", mark.name, mark.at - previous)
        }
        let total = marks.first { $0.name == "play" }.map { String(format: "%.1f s", $0.at) } ?? "…"
        return ["Start-up \(total): " + phases.prefix(3).joined(separator: " "),
                "         " + phases.dropFirst(3).joined(separator: " ")]
    }
}
@MainActor final class PlaybackModel: ObservableObject {
    @Published var loading = false
    /// The player is open but no picture yet: from the start request until the item is actually playing
    /// (or fails, or is stopped). PlaybackScreen shows its loading indicator while this is true.
    @Published private(set) var starting = false
    @Published var status = "Ready to play."
    @Published var error: String?
    @Published var qualityBadge: String?
    @Published var displayTitle = ""
    @Published var displaySubtitle = ""
    @Published private(set) var isLive = false
    /// Start of the programme on air when a live channel was opened (for From start).
    @Published private(set) var liveProgrammeStart: Date?
    @Published private(set) var infoProgramme: Programme?
    @Published private(set) var infoArtwork: Data?
    @Published var additionalStreamError: String?
    @Published private(set) var additionalStreamErrorID = UUID()
    @Published private(set) var switchingAdditionalStream = false
    private var additionalOperation: Task<Void,Never>?
    private var liveUHD: LiveUHDPlaybackAccess?
    @Published var activeSkip: SkipMarker?
    /// The next episode, offered in the last 30 seconds and after the end ("Up Next").
    @Published private(set) var upNext: CatalogueEpisode?
    /// Seconds left before the next episode starts by itself (nil: no countdown running).
    @Published private(set) var upNextCountdown: Int?
    private var upNextTask: Task<Void, Never>?
    /// Subtitle cues fetched while the stream is being resolved (nil result: fetch failed; fetch again later).
    private var cuePrefetch: (version: String, task: Task<[SubtitleCue]?, Never>)?
    /// Settings > Autoplay next episode (default on).
    static var autoplayNext: Bool { UserDefaults.standard.object(forKey: "autoplayNextEpisode") as? Bool ?? true }
    private var skipMarkers = [SkipMarker]()
    private var extrasTasks = [Task<Void, Never>]()
    private var liveSubtitles: LiveSubtitlePlaybackAccess?
    private var subtitleBridge: LocalHLSServer?
    private var clockObserver: Any?
    let player = AVPlayer()
    private var operation: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var generation = UUID()
    private var failedToEndObserver: NSObjectProtocol?
    private var endedObserver: NSObjectProtocol?
    private var tracking: PlaybackTracking?
    private let uhdAccess = UHDPlaybackAccess()
    private let extrasAPI: PlaybackExtrasAPI
    private let sourceResolver: ((Programme, PlaybackQuality) async throws -> PlaybackSource)?
    /// What is playing, so playback can be rebuilt after tvOS tore down the local server while the app was away.
    private enum PlaybackRequest {
        case programme(Programme, require1080: Bool, quality: PlaybackQuality, history: WatchHistory?, show: CatalogueShow?)
        case live(LiveChannel)
        case additional(AdditionalLiveStream)
    }
    private var request: PlaybackRequest?
    /// Set when the app goes to the background with a player open; one recovery is allowed per return.
    private var recoveryArmed = false
    private var foregroundedAt: Date?
    init(sourceResolver: ((Programme, PlaybackQuality) async throws -> PlaybackSource)? = nil, extrasAPI: PlaybackExtrasAPI = PlaybackExtrasAPI()) {
        #if DEBUG
        if sourceResolver == nil, ProcessInfo.processInfo.environment["BEEB_CONTINUE_INFO_TEST"] == "1",
           let raw = ProcessInfo.processInfo.environment["BEEB_PLAYER_URL"], let url = URL(string: raw) {
            self.sourceResolver = { _, _ in PlaybackSource(url: url, requested1080: false) }
        } else { self.sourceResolver = sourceResolver }
        #else
        self.sourceResolver = sourceResolver
        #endif
        self.extrasAPI = extrasAPI
    }
    func start(_ programme: Programme, require1080: Bool = false, quality: PlaybackQuality = .automatic, history: WatchHistory? = nil, show: CatalogueShow? = nil, restart: Bool = false, ready: @escaping () -> Void) {
        start(programme, require1080: require1080, quality: quality, history: history, show: show, resumeAt: restart ? 0 : nil, ready: ready)
    }
    private func start(_ programme: Programme, require1080: Bool, quality: PlaybackQuality, history: WatchHistory?, show: CatalogueShow?, resumeAt: Double?, ready: @escaping () -> Void) {
        let episode = show?.episodes.first { $0.id == programme.id } ?? CatalogueEpisode(programme: programme, subtitle: programme.episodeSubtitle ?? programme.title, duration: "", sliceID: "episodes", seriesTitle: "Episodes")
        let next = show.flatMap { EpisodeSequence.next(after: episode, in: $0) }
        let context = history.map { PlaybackTracking(history: $0, episode: episode, show: show, next: next, resumePosition: resumeAt ?? $0.resumePosition(for: programme.id)) }
        begin(programme: programme, tracking: context, title: programme.showTitle ?? programme.title, subtitle: programme.episodeSubtitle ?? "", minimumHeight: quality == .uhd ? 2160 : (quality == .hd && require1080 ? 1080 : 0), ready: ready) {
            if let sourceResolver = self.sourceResolver { return try await sourceResolver(programme, quality) }
            if quality == .automatic {
                let canTryUHD = UHDIdentityVault.isConfigured || programme.uhdListed == true
                return try await PlaybackPolicy.bestSource(uhd: canTryUHD ? {
                    if UHDIdentityVault.isConfigured { return try await self.uhdAccess.source(for: programme) }
                    return try await UHDService().source(for: programme)
                } : nil, hd: { try await BBCService().source(for: programme, require1080: false) })
            }
            if quality == .uhd {
                if UHDIdentityVault.isConfigured { return try await self.uhdAccess.source(for: programme) }
                return try await UHDService().source(for: programme)
            }
            return try await BBCService().source(for: programme, require1080: require1080)
        }
        request = .programme(programme, require1080: require1080, quality: quality, history: history, show: show)
    }
    func startLive(_ selected: LiveChannel, fromStart: Bool = false, ready: @escaping () -> Void) {
        let channel = RegionalChannels.resolve(selected)
        let programmeStart = selected.current?.start ?? channel.current?.start
        var startAtBeginning = fromStart
        #if DEBUG
        if ProcessInfo.processInfo.environment["BEEB_TEST_FROM_START"] == "1" { startAtBeginning = true }
        #endif
        let wantsStart = startAtBeginning
        begin(title: channel.current?.title ?? channel.title, subtitle: channel.title, minimumHeight: 0, isLive: true, artwork: channel.current?.image ?? selected.current?.image, ready: ready) {
            #if DEBUG
            if ProcessInfo.processInfo.environment["BEEB_LIVE_ROUTE_VALIDATE"] == "1", let raw = ProcessInfo.processInfo.environment["BEEB_PLAYER_URL"], let url = URL(string: raw) { return PlaybackSource(url: url, requested1080: false) }
            #endif
            return try await DiscoveryAPI().liveSource(channel)
        }
        request = .live(selected)
        liveProgrammeStart = programmeStart
        if wantsStart {
            let id = generation
            Task { @MainActor [weak self] in await self?.watchFromStartWhenReady(generation: id) }
        }
    }
    /// Live: jump back to the start of the programme on air (or the earliest point the stream keeps).
    func watchFromStart() {
        guard isLive, let item = player.currentItem else { return }
        guard let start = liveProgrammeStart else { seekToEarliest(); return }
        if item.currentDate() != nil {   // the stream carries clock times: seek straight to the start time
            item.seek(to: start) { [weak self] done in
                if !done { Task { @MainActor [weak self] in self?.seekBack(to: start) } }
            }
        } else { seekBack(to: start) }
    }
    /// Without clock times: the live edge is "now" minus the stream's delay, so step back by the programme's age.
    private func seekBack(to start: Date) {
        guard let range = player.currentItem?.seekableTimeRanges.last?.timeRangeValue else { return }
        let liveDelay = 20.0   // typical BBC live latency; landing a few seconds early beats missing the opening
        let back = max(0, Date().timeIntervalSince(start) - liveDelay)
        let target = max(range.start.seconds + 2, CMTimeRangeGetEnd(range).seconds - back)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    }
    /// Live: jump back to the live edge.
    func goLive() {
        guard isLive, let range = player.currentItem?.seekableTimeRanges.last?.timeRangeValue else { return }
        player.seek(to: CMTimeRangeGetEnd(range))
    }
    private func seekToEarliest() {
        guard let range = player.currentItem?.seekableTimeRanges.first?.timeRangeValue else { return }
        player.seek(to: range.start + CMTime(seconds: 2, preferredTimescale: 600))
    }
    private func watchFromStartWhenReady(generation id: UUID) async {
        // The player opens before the stream is found, so allow for the lookup too: up to 75 s in all.
        for _ in 0..<750 {
            guard generation == id else { return }
            if !loading, player.currentItem?.status == .readyToPlay { watchFromStart(); return }
            if player.currentItem?.status == .failed { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
    /// Red Button from the channel guide: open the event stream directly. Off air, the Live page shows the error.
    func startAdditional(_ stream: AdditionalLiveStream, ready: @escaping () -> Void) {
        guard AdditionalLiveStream.all.contains(where: { $0.id == stream.id }) else { return }
        begin(title: stream.title, subtitle: stream.title, minimumHeight: 0, isLive: true, ready: ready) { [weak self] in
            #if DEBUG
            if ProcessInfo.processInfo.environment["BEEB_LIVE_ROUTE_VALIDATE"] == "1", let raw = ProcessInfo.processInfo.environment["BEEB_PLAYER_URL"], let url = URL(string: raw) { return PlaybackSource(url: url, requested1080: false) }
            #endif
            guard stream.id == "uk_bbc_stream_041" else { return try await DiscoveryAPI().liveSource(LiveChannel(id: stream.id, title: stream.title)) }
            let uhd = LiveUHDPlaybackAccess()
            do {
                let source = try await uhd.source()
                try Task.checkCancellation()
                self?.liveUHD = uhd
                return source
            } catch { uhd.stop(); throw error }
        }
        request = .additional(stream)
        liveProgrammeStart = nil
    }
    /// Resolve first: an off-air event must not destroy the working channel.
    func switchAdditionalStream(_ stream: AdditionalLiveStream) {
        guard isLive, AdditionalLiveStream.all.contains(where: { $0.id == stream.id }) else { return }
        additionalOperation?.cancel(); additionalStreamError = nil; switchingAdditionalStream = true
        let id = generation
        additionalOperation = Task { [weak self] in
            let uhd = stream.id == "uk_bbc_stream_041" ? LiveUHDPlaybackAccess() : nil
            var adopted = false
            defer { if !adopted { uhd?.stop() } }
            do {
                let source: PlaybackSource
                #if DEBUG
                if ProcessInfo.processInfo.environment["BEEB_LIVE_ROUTE_VALIDATE"] == "1", let raw = ProcessInfo.processInfo.environment["BEEB_PLAYER_URL"], let url = URL(string:raw) {
                    if ProcessInfo.processInfo.environment["BEEB_ADDITIONAL_UNAVAILABLE"] == stream.id { throw BBCError.message("This event is currently off air.") }
                    source = PlaybackSource(url:url,requested1080:false)
                } else if let uhd { source = try await uhd.source() }
                else { source = try await DiscoveryAPI().liveSource(LiveChannel(id:stream.id,title:stream.title)) }
                #else
                if let uhd { source = try await uhd.source() }
                else { source = try await DiscoveryAPI().liveSource(LiveChannel(id:stream.id,title:stream.title)) }
                #endif
                try Task.checkCancellation()
                guard let self, self.generation == id, self.isLive else { return }
                // stop() inside begin must not cancel the operation adopting its result.
                self.additionalOperation = nil
                adopted = true
                self.begin(title:stream.title,subtitle:stream.title,minimumHeight:source.requestedHeight ?? 0,isLive:true,ready:{}) {
                    self.liveUHD = uhd
                    return source
                }
                self.request = .additional(stream)
            } catch {
                guard let self, !Task.isCancelled, self.generation == id else { return }
                self.switchingAdditionalStream = false; self.additionalOperation = nil
                self.additionalStreamErrorID = UUID()
                self.additionalStreamError = error.localizedDescription
            }
        }
    }
    private var infoDeferred = false
    private func applyInfo(to item: AVPlayerItem) {
        // Title, subtitle and artwork feed Now Playing (the iPhone remote's tile) through AVKit.
        // Never a description: device crash reports show AVKit's built-in expanding text renderer
        // looping while measuring even short synopses. The synopsis is shown by our bounded Info card.
        #if !os(macOS)
        // Changing externalMetadata while the item is still starting held back the first frame by 1-3 s
        // (Stats "play" phase), so wait until the picture is moving; the start-up watcher applies it then.
        if starting { infoDeferred = true; return }
        func entry(_ identifier: AVMetadataIdentifier, _ value: NSCopying & NSObjectProtocol, dataType: String? = nil) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.identifier = identifier; item.value = value; item.extendedLanguageTag = "und"
            if let dataType { item.dataType = dataType }
            return item.copy() as! AVMetadataItem
        }
        var metadata = [AVMetadataItem]()
        if !displayTitle.isEmpty { metadata.append(entry(.commonIdentifierTitle, displayTitle as NSString)) }
        if !displaySubtitle.isEmpty, displaySubtitle != displayTitle { metadata.append(entry(.iTunesMetadataTrackSubTitle, displaySubtitle as NSString)) }
        if let infoArtwork { metadata.append(entry(.commonIdentifierArtwork, infoArtwork as NSData, dataType: kCMMetadataBaseDataType_JPEG as String)) }
        let current = item.externalMetadata.map { "\($0.identifier?.rawValue ?? "")=\(String(describing: $0.value))" }
        if current != metadata.map({ "\($0.identifier?.rawValue ?? "")=\(String(describing: $0.value))" }) { item.externalMetadata = metadata }
        #endif
    }
    /// Fetch artwork for Info and Now Playing after the item exists, so it never delays start-up.
    private func loadArtwork(from url: URL, item: AVPlayerItem, generation id: UUID) async {
        guard url.scheme == "https" else { return }
        do {
            var request = URLRequest(url: url); request.timeoutInterval = 12
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !Task.isCancelled, generation == id, player.currentItem === item,
                  (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 8_000_000 else { return }
            let jpeg = await Task.detached(priority: .utility) { PlaybackInfoArtwork.jpeg(from: data) }.value
            guard let jpeg, !Task.isCancelled, generation == id, player.currentItem === item else { return }
            infoArtwork = jpeg
            applyInfo(to: item)
        } catch { /* Artwork is optional and must never interrupt playback. */ }
    }
    private func prepareInfo(programme: Programme, versionID: String?, item: AVPlayerItem, generation id: UUID) {
        extrasTasks.append(Task { [weak self] in
            // Fetch missing/full details only for the selected episode, not the catalogue.
            let raw = try? await self?.extrasAPI.episode(programme.id)
            let fresh = raw.flatMap { try? CatalogueAPI.episode($0).programme }
            guard let self, !Task.isCancelled, self.generation == id, self.player.currentItem === item else { return }
            if let versionID, let version = (raw?["versions"] as? [[String: Any]])?.first(where: { $0["id"] as? String == versionID }) {
                self.skipMarkers = SkipMarker.parse(version)
                self.updateTimedControls(at: self.player.currentTime().seconds)
            }
            var details = fresh ?? programme
            if details.summary.isEmpty { details = programme }
            details.durationText = details.durationText ?? programme.durationText
            details.firstBroadcast = details.firstBroadcast ?? programme.firstBroadcast
            details.firstBroadcastDateTime = details.firstBroadcastDateTime ?? programme.firstBroadcastDateTime
            self.infoProgramme = details
            self.applyInfo(to: item)
            guard let url = details.image ?? programme.image else { return }
            await self.loadArtwork(from: url, item: item, generation: id)
        })
    }
    private func begin(programme: Programme? = nil, tracking context: PlaybackTracking? = nil, title: String, subtitle: String, minimumHeight: Int, isLive: Bool = false, artwork: URL? = nil, ready: @escaping () -> Void, resolve: @escaping () async throws -> PlaybackSource) {
        stop(); PlaybackActivity.active = true
        PlaybackStartup.reset()
        if let version = programme?.version, !version.isEmpty {   // subtitles load in parallel with the stream lookup
            let api = extrasAPI
            cuePrefetch = (version, Task { try? await api.subtitles(versionID: version) })
        }
        self.isLive = isLive
        displayTitle = title; displaySubtitle = subtitle
        infoProgramme = programme; infoArtwork = nil
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["BEEB_PLAYER_ARTWORK"], let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
            infoArtwork = PlaybackInfoArtwork.jpeg(from: data)
        }
        #endif
        error = nil; loading = true; starting = true; status = "Finding the best available stream…"
        let id = generation
        // Open the player now, with its loading indicator; the picture appears when the item plays (S7).
        // Frame-rate matching still happens before the item is created, and confirm after it.
        ready()
        operation = Task { [self] in
            defer { if generation == id { loading = false } }
            do {
                let source = try await resolve(); try Task.checkCancellation()
                guard id == generation else { return }
                PlaybackStartup.mark("resolve")
                #if os(tvOS)
                await DisplayMatcher.shared.prepare(for: source)
                try Task.checkCancellation()
                guard id == generation else { return }
                PlaybackStartup.mark("display")
                #endif
                let playbackURL = await nativeSubtitleURL(for: source)
                try Task.checkCancellation()
                guard id == generation else { return }
                PlaybackStartup.mark("subs")
                let item = AVPlayerItem(url: playbackURL)
                Task { [weak self] in   // when the item is ready and when playback actually starts (timings; hides the loading indicator)
                    for _ in 0..<1200 {
                        guard let self, self.generation == id else { return }
                        if item.status == .readyToPlay { PlaybackStartup.mark("ready") }
                        if item.status == .readyToPlay, self.player.timeControlStatus == .playing { PlaybackStartup.mark("play"); self.starting = false
                            if self.infoDeferred { self.infoDeferred = false; self.applyInfo(to: item) }
                            return }
                        if item.status == .failed { self.starting = false; return }
                        do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
                    }
                    if let self, self.generation == id { self.starting = false
                        if self.infoDeferred { self.infoDeferred = false; self.applyInfo(to: item) } }
                }
                applyInfo(to: item)
                failedToEndObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] notification in
                    let failure = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
                    let message = failure?.localizedDescription ?? "The stream could not continue. Close and retry."
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == id else { return }
                        self.checkpoint()
                        if self.recoverIfPossible(failure, item: item) { return }
                        // AVPlayer sometimes carries on after a transient failure: only stop if it really has.
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        guard self.generation == id, self.player.currentItem === item else { return }
                        if item.status != .failed, self.player.timeControlStatus == .playing { return }
                        self.error = message; self.status = "Playback stopped."; self.player.pause()
                    }
                }
                player.replaceCurrentItem(with: item)
                #if os(tvOS)
                DisplayMatcher.shared.confirm(item: item)
                #endif
                if let programme { prepareInfo(programme: programme, versionID: source.versionID, item: item, generation: id) }
                else if let artwork { extrasTasks.append(Task { [weak self] in await self?.loadArtwork(from: artwork, item: item, generation: id) }) }
                clockObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.2, preferredTimescale: 600), queue: .main) { [weak self] time in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == id else { return }
                        self.updateTimedControls(at: time.seconds)
                    }
                }
                #if !os(macOS)
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                try AVAudioSession.sharedInstance().setActive(true)
                #endif
                if let context, context.resumePosition > 0 {
                    status = "Resuming episode…"
                    var waited = 0
                    while item.status != .readyToPlay {
                        if item.status == .failed { throw item.error ?? BBCError.message("Unable to resume this episode.") }
                        guard waited < 300 else { throw BBCError.message("Timed out preparing the saved position. Close and retry.") }
                        try await Task.sleep(nanoseconds: 100_000_000); waited += 1
                    }
                    let duration = item.duration.seconds
                    let position = duration.isFinite && duration > 0 ? min(context.resumePosition, max(0, duration - 2)) : context.resumePosition
                    // Up to 2 s early is fine for a resume and lets AVPlayer start at a nearby segment/keyframe
                    // instead of decoding forward to the exact frame.
                    let sought = await player.seek(to: CMTime(seconds: position, preferredTimescale: 600),
                                                   toleranceBefore: CMTime(seconds: 2, preferredTimescale: 600), toleranceAfter: .zero)
                    try Task.checkCancellation()
                    guard generation == id else { return }
                    guard sought else { throw BBCError.message("Unable to seek to the saved position. Close and retry.") }
                }
                tracking = context
                endedObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == id else { return }
                        self.checkpoint(ended: true)
                        self.episodeEnded()
                    }
                }
                status = "Starting playback…"
                let requiredHeight = max(minimumHeight, source.requestedHeight ?? 0)
                player.play()
                #if DEBUG
                if ProcessInfo.processInfo.environment["BEEB_LIVE_ROUTE_VALIDATE"] == "1" {
                    let values: [String: Any] = ["title": displayTitle, "channel": displaySubtitle, "isLive": isLive]
                    let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Live-launch-validation.json")
                    if let data = try? JSONSerialization.data(withJSONObject: values) { try? data.write(to: file, options: .atomic) }
                }
                #endif
                monitor = Task {
                    var seconds = 0
                    while !Task.isCancelled {
                        do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                        seconds += 1
                        if seconds % 5 == 0 { checkpoint() }
                        if item.status == .failed {
                            if recoverIfPossible(item.error, item: item) { return }
                            error = item.error?.localizedDescription ?? "Playback failed. Close and retry."; player.pause(); return
                        }
                        let size = item.presentationSize
                        if size.height > 0 {
                            let h = Int(size.height.rounded()), w = Int(size.width.rounded())
                            qualityBadge = PlaybackPolicy.badge(height: h, videoRange: source.videoRange)
                            status = player.timeControlStatus == .waitingToPlayAtSpecifiedRate ? "Buffering…" : "Playing"
                            if requiredHeight > 0 && h < requiredHeight { error = "This stream is \(w) × \(h), below your \(requiredHeight)p requirement."; player.pause(); return }
                        } else if seconds >= 40 { error = "No video arrived within 40 seconds. Close and retry."; player.pause(); return }
                    }
                }
            } catch {
                guard !Task.isCancelled, generation == id else { return }
                if recoverIfPossible(error, item: player.currentItem) { return }
                self.error = error.localizedDescription; status = "Unable to start playback."; starting = false
            }
        }
    }
    private func nativeSubtitleURL(for source: PlaybackSource) async -> URL {
        if !source.liveCaptionTemplates.isEmpty {
            let bridge = LiveSubtitlePlaybackAccess()
            liveSubtitles = bridge
            do { return try await bridge.start(source) }
            catch { bridge.stop(); return source.url }
        }
        guard let version = source.versionID else { return source.url }
        do {
            var prefetched: [SubtitleCue]?
            if let cuePrefetch, cuePrefetch.version == version { prefetched = await cuePrefetch.task.value }
            let cues: [SubtitleCue]
            if let prefetched { cues = prefetched } else { cues = try await extrasAPI.subtitles(versionID: version) }
            guard !cues.isEmpty else { return source.url }
            let raw = try await BBCService().fetch(source.url)
            let master = String(decoding: raw, as: UTF8.self)
            guard master.hasPrefix("#EXTM3U") else { return source.url }
            // Existing HLS subtitle renditions already work with the single native control.
            if master.contains("TYPE=SUBTITLES") { return source.url }
            var media = master, mediaBase = source.url
            if master.contains("#EXT-X-STREAM-INF:") {
                let lines = master.components(separatedBy: .newlines)
                guard let index = lines.firstIndex(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }), index + 1 < lines.count,
                      let url = HLSSubtitles.resolve(lines[index + 1], base: source.url) else { return source.url }
                mediaBase = url
                media = String(decoding: try await BBCService().fetch(url), as: UTF8.self)
            }
            var origin: UInt64 = 0
            if !media.contains("#EXT-X-MAP:") {
                guard let segment = media.components(separatedBy: .newlines).first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
                      let url = HLSSubtitles.resolve(segment, base: mediaBase) else { return source.url }
                // The first PES timestamp is in the first few packets: fetch only the first 128 KB of the
                // segment, and the whole segment only if that didn't contain one.
                let head = try? await BBCService().fetchPrefix(url, bytes: 131_072)
                if let head, let pts = HLSSubtitles.firstVideoPTS(head) { origin = pts }
                else {
                    guard let pts = HLSSubtitles.firstVideoPTS(try await BBCService().fetch(url)) else { return source.url }
                    origin = pts
                }
            }
            let assets = try HLSSubtitles.assets(cues: cues, duration: HLSSubtitles.duration(media), master: master, base: source.url, mpegTimestamp: origin)
            try Task.checkCancellation()
            let bridge = LocalHLSServer(); subtitleBridge = bridge
            return try await bridge.start(playlists: assets)
        } catch { return source.url } // Caption failure must never discard an already selected UHD stream.
    }
    func updateTimedControls(at time: Double) {
        let marker = skipMarkers.first { $0.contains(time) }
        if activeSkip != marker { activeSkip = marker }
        // Up Next: the following episode is offered in the last 30 seconds of an on-demand episode.
        var offer: CatalogueEpisode?
        if !isLive, let next = tracking?.next, let duration = player.currentItem?.duration.seconds,
           duration.isFinite, duration > 120, time.isFinite, time >= duration - 30 { offer = next }
        if upNextCountdown == nil, upNext?.id != offer?.id { upNext = offer }
    }
    /// The episode finished: count down 10 seconds, then play the next one (unless autoplay is off).
    private func episodeEnded() {
        guard !isLive, let next = tracking?.next else { return }
        upNext = next
        guard Self.autoplayNext else { return }
        upNextTask?.cancel()
        upNextCountdown = 10
        upNextTask = Task { [weak self] in
            for left in stride(from: 9, through: 0, by: -1) {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                guard let model = self, !Task.isCancelled, model.upNextCountdown != nil else { return }
                model.upNextCountdown = left
            }
            guard let model = self, !Task.isCancelled, model.upNextCountdown == 0 else { return }
            model.playNext()
        }
    }
    /// Stop the countdown but keep the Next episode button.
    func cancelUpNext() {
        upNextTask?.cancel(); upNextTask = nil; upNextCountdown = nil
    }
    func playNext() {
        guard let tracking, let next = upNext ?? tracking.next else { return }
        let history = tracking.history, show = tracking.show
        cancelUpNext(); upNext = nil
        start(next.programme, history: history, show: show) {}
    }
    func skip(_ marker: SkipMarker) {
        guard marker == activeSkip, marker.contains(player.currentTime().seconds) else { return }
        let duration = player.currentItem?.duration.seconds ?? .nan
        guard !duration.isFinite || marker.end < duration else { return }
        player.seek(to: CMTime(seconds: marker.end, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        activeSkip = nil
    }
    func checkpoint(ended: Bool = false) {
        guard let tracking, let item = player.currentItem else { return }
        tracking.history.update(episode: tracking.episode, show: tracking.show, next: tracking.next,
                                position: player.currentTime().seconds, duration: item.duration.seconds, ended: ended)
    }
    func stop() {
        additionalOperation?.cancel(); additionalOperation = nil
        switchingAdditionalStream = false; additionalStreamError = nil
        liveUHD?.stop(); liveUHD = nil
        checkpoint(); tracking = nil; request = nil
        extrasTasks.forEach { $0.cancel() }; extrasTasks = []
        if let clockObserver { player.removeTimeObserver(clockObserver) }; clockObserver = nil
        skipMarkers = []; activeSkip = nil
        upNextTask?.cancel(); upNextTask = nil; upNextCountdown = nil; upNext = nil
        cuePrefetch?.task.cancel(); cuePrefetch = nil
        if let endedObserver { NotificationCenter.default.removeObserver(endedObserver) }; endedObserver = nil
        if let failedToEndObserver { NotificationCenter.default.removeObserver(failedToEndObserver) }; failedToEndObserver = nil
        generation = UUID(); operation?.cancel(); monitor?.cancel(); operation = nil; monitor = nil
        liveSubtitles?.stop(); liveSubtitles = nil
        subtitleBridge?.stop(); subtitleBridge = nil
        uhdAccess.stop()
        PlaybackActivity.active = false
        isLive = false; infoProgramme = nil; infoArtwork = nil
        player.pause(); player.replaceCurrentItem(with: nil); loading = false; starting = false; infoDeferred = false; qualityBadge = nil
    }
    // MARK: Returning from the background
    // Subtitled, live-subtitled and UHD playback is served by a LocalHLSServer on 127.0.0.1. tvOS tears down the
    // app's listening socket while it is suspended, so on return AVPlayer's next request fails ("Could not connect
    // to the server."). Rebuild the same playback, at the same position, instead of showing that error.

    func sceneEnteredBackground() {
        foregroundedAt = nil   // never rebuild (and start playing) while the app is away
        if request != nil { recoveryArmed = true }
    }
    func sceneBecameActive() {
        guard recoveryArmed, request != nil else { return }
        foregroundedAt = Date()
        let item = player.currentItem
        if error != nil || item?.status == .failed {
            _ = recoverIfPossible(item?.error, item: item)
            return
        }
        guard let item, let url = (item.asset as? AVURLAsset)?.url, Self.isLoopback(url) else { return }
        let id = generation
        Task { [weak self] in
            let alive = await Self.serverResponds(url)
            guard let self, !alive, self.generation == id, self.recoveryArmed else { return }
            self.recover()
        }
    }
    /// Recover (once per return to the foreground) from a failure caused by the app having been suspended.
    private func recoverIfPossible(_ failure: Error?, item: AVPlayerItem?) -> Bool {
        guard recoveryArmed, request != nil, let foregroundedAt else { return false }
        let loopback = (item?.asset as? AVURLAsset).map { Self.isLoopback($0.url) } ?? false
        let connection = Self.isConnectionFailure(failure) || Self.isConnectionFailure(log: item?.errorLog())
        let recent = Date().timeIntervalSince(foregroundedAt) < 120
        guard (loopback && (connection || recent)) || (connection && recent) else { return false }
        recover()
        return true
    }
    private enum SubtitleChoice { case off, on(String?) }
    private func recover() {
        guard let request else { return }
        recoveryArmed = false
        let item = player.currentItem
        let time = player.currentTime().seconds
        let position = time.isFinite && time > 1 ? time : nil
        checkpoint()
        // Show the loading screen at once, not the error.
        error = nil; starting = true; status = "Reconnecting…"
        let id = generation
        Task { [weak self] in
            var choice: SubtitleChoice?
            if let item, let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) {
                let option = item.currentMediaSelection.selectedMediaOption(in: group)
                choice = option.map { .on($0.extendedLanguageTag) } ?? .off
            }
            guard let self, self.generation == id else { return }
            switch request {
            case let .programme(programme, require1080, quality, history, show):
                self.start(programme, require1080: require1080, quality: quality, history: history, show: show, resumeAt: position, ready: {})
            case let .live(channel):
                self.startLive(channel, ready: {})
            case let .additional(stream):
                self.startAdditional(stream, ready: {})
            }
            if let choice { await self.restore(choice, generation: self.generation) }
        }
    }
    /// Re-apply the subtitle on/off choice to the rebuilt item once it is ready.
    private func restore(_ choice: SubtitleChoice, generation id: UUID) async {
        for _ in 0..<900 {
            guard generation == id else { return }
            if let item = player.currentItem {
                if item.status == .failed { return }
                if item.status == .readyToPlay {
                    guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible), generation == id else { return }
                    switch choice {
                    case .off: item.select(nil, in: group)
                    case .on(let tag):
                        let options = group.options.filter { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
                        if let option = options.first(where: { $0.extendedLanguageTag == tag }) ?? options.first { item.select(option, in: group) }
                    }
                    return
                }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
    private static func isLoopback(_ url: URL) -> Bool { url.host == "127.0.0.1" || url.host == "localhost" }
    /// Whether the local server still answers (any HTTP response counts; a slow answer is not proof it is gone).
    private static func serverResponds(_ url: URL) async -> Bool {
        var request = URLRequest(url: url); request.httpMethod = "HEAD"; request.timeoutInterval = 3
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        do { _ = try await session.data(for: request); return true }
        catch { return (error as? URLError)?.code == .timedOut }
    }
    private static let connectionCodes: Set<Int> = [NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut, NSURLErrorCannotFindHost]
    private static func isConnectionFailure(_ error: Error?) -> Bool {
        var current = error.map { $0 as NSError }
        for _ in 0..<6 {
            guard let failure = current else { return false }
            if failure.domain == NSURLErrorDomain, connectionCodes.contains(failure.code) { return true }
            if failure.domain == NSPOSIXErrorDomain, [ECONNREFUSED, ECONNRESET, ECONNABORTED, ENOTCONN].contains(Int32(failure.code)) { return true }
            current = failure.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
    private static func isConnectionFailure(log: AVPlayerItemErrorLog?) -> Bool {
        guard let event = log?.events.last else { return false }
        return event.errorDomain == NSURLErrorDomain && connectionCodes.contains(event.errorStatusCode)
    }
    #if DEBUG
    func startLiveLayoutValidation(url: URL) {
        let liveCaptionCheck = ProcessInfo.processInfo.environment["BEEB_LIVE_SUBTITLE_VALIDATE"] == "1"
        begin(title: liveCaptionCheck ? "BBC One" : "Live playback layout check", subtitle: liveCaptionCheck ? "BBC One London" : "BBC Two", minimumHeight: 0, isLive: true, ready: {}) {
            if ProcessInfo.processInfo.environment["BEEB_LIVE_SUBTITLE_VALIDATE"] == "1" {
                return try await DiscoveryAPI().liveSource(LiveChannel(id: "bbc_one_london", title: "BBC One"))
            }
            return PlaybackSource(url: url, requested1080: false)
        }
    }
    #endif
}
#if !os(macOS) // tvOS player chrome; the Mac player lives in Mac/.
/// Native controls and Info with a year-free title/episode line above the scrubber.
struct NativePlayer: UIViewControllerRepresentable {
    @ObservedObject var model: PlaybackModel
    let closeScreen: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIViewController(context: Context) -> PlayerContainerViewController {
        let container = PlayerContainerViewController(badge: context.coordinator.badge)
        let controller = container.playerController
        controller.player = model.player
        controller.delegate = context.coordinator
        container.matchDisplay(to: model.player)
        context.coordinator.container = container
        context.coordinator.close = closeScreen
        container.exitPlayer = closeScreen
        controller.showsPlaybackControls = true
        // Preserve native audio/subtitle settings; our Info action owns the
        // description card and no description is supplied to AVKit.
        controller.playbackControlsIncludeInfoViews = true
        controller.transportBarIncludesTitleView = false
        controller.speeds = model.isLive ? [] : [0.5, 0.75, 1, 1.25, 1.5, 2].map { AVPlaybackSpeed(rate: Float($0), localizedName: "\($0)×") }
        container.configureMenus(isLive:model.isLive)
        container.loadViewIfNeeded()
        return container
    }
    func updateUIViewController(_ container: PlayerContainerViewController, context: Context) {
        let controller = container.playerController
        if model.isLive, !controller.speeds.isEmpty { controller.speeds = [] }
        container.configureMenus(isLive:model.isLive)
        container.chooseAdditional = { [weak model] stream in model?.switchAdditionalStream(stream) }
        container.fromStart = { [weak model] in model?.watchFromStart() }
        container.backToLive = { [weak model] in model?.goLive() }
        container.redAction.attributes = model.switchingAdditionalStream ? [.disabled] : []
        container.reportAdditionalError(model.additionalStreamError, id:model.additionalStreamErrorID)
        container.infoController.configure(model: model)
        let subtitle = model.displaySubtitle
        context.coordinator.badge.configure(quality: model.qualityBadge, title: model.displayTitle, subtitle: subtitle, isLive: model.isLive)
        context.coordinator.close = closeScreen
        container.exitPlayer = closeScreen
        // Skip intro/recap takes priority; otherwise Up Next (with the autoplay countdown and a Cancel).
        let actionsKey = model.activeSkip.map { "skip:\($0.title):\($0.start)" }
            ?? model.upNext.map { "next:\($0.id):\(model.upNextCountdown.map(String.init) ?? "-")" } ?? ""
        if context.coordinator.actionsKey != actionsKey {
            context.coordinator.actionsKey = actionsKey
            context.coordinator.marker = model.activeSkip
            if let marker = model.activeSkip {
                controller.contextualActions = [UIAction(title: marker.title) { [weak model] _ in Task { @MainActor in model?.skip(marker) } }]
            } else if model.upNext != nil {
                let title = model.upNextCountdown.map { "Next episode in \($0)" } ?? "Next episode"
                var actions = [UIAction(title: title, image: UIImage(systemName: "forward.end.fill")) { [weak model] _ in Task { @MainActor in model?.playNext() } }]
                if model.upNextCountdown != nil {
                    actions.append(UIAction(title: "Cancel") { [weak model] _ in Task { @MainActor in model?.cancelUpNext() } })
                }
                controller.contextualActions = actions
            } else {
                controller.contextualActions = []
            }
        }
    }
    @MainActor final class Coordinator: NSObject, @preconcurrency AVPlayerViewControllerDelegate {
        let badge = PlayerQualityOverlay()
        weak var container: PlayerContainerViewController?
        @objc(playerViewController:willTransitionToVisibilityOfTransportBar:withAnimationCoordinator:)
        func playerViewController(_ playerViewController: AVPlayerViewController, willTransitionToVisibilityOfTransportBar visible: Bool, with coordinator: AVPlayerViewControllerAnimationCoordinator) {
            container?.controlsVisible = visible
            let showTitle = visible && container?.infoVisible != true
            self.badge.setControlsVisible(showTitle)
            coordinator.addCoordinatedAnimations({ self.badge.alpha = showTitle ? 1 : 0 }, completion: nil)
        }
        var marker: SkipMarker?
        var actionsKey = ""
        var close: (() -> Void)?
        func playerViewControllerShouldDismiss(_ playerViewController: AVPlayerViewController) -> Bool {
            // AVKit consumes Back to close Info/controls first. It asks for dismissal
            // only once its own UI is closed; dismiss the enclosing SwiftUI cover then.
            close?()
            return false
        }
    }
}
/// Keep the year-free title and outlined quality mark above AVKit’s dimming layer.
final class PlayerContainerViewController: UIViewController, UIGestureRecognizerDelegate {
    let playerController = AVPlayerViewController()
    let infoController = ProgrammeInfoViewController()
    private var backExitArmed = false
    /// When the Info card was last closed: the same Menu press (and an immediate repeat) must not also exit.
    private var infoHiddenAt = Date.distantPast
    private var justClosedInfo: Bool { Date().timeIntervalSince(infoHiddenAt) < 0.6 }
    private var backGesture: PlayerBackGesture?
    var exitPlayer: (() -> Void)?
    private let badge: PlayerQualityOverlay
    var controlsVisible = false
    private(set) var infoVisible = false
    var chooseAdditional: ((AdditionalLiveStream) -> Void)?
    var fromStart: (() -> Void)?
    var backToLive: (() -> Void)?
    lazy var fromStartAction = UIAction(title: "Watch from start", image: UIImage(systemName: "arrow.counterclockwise.circle")) { [weak self] _ in self?.fromStart?() }
    lazy var liveAction = UIAction(title: "Live", image: Self.textIcon("LIVE")) { [weak self] _ in self?.backToLive?() }
    private var liveMenus = false
    private var lastAdditionalError: UUID?
    lazy var redAction = UIAction(title:"Additional streams", image:Self.redIcon()) { [weak self] _ in self?.showAdditionalStreams() }
    lazy var infoAction = UIAction(title: "Info", image: UIImage(systemName: "info.circle")) { [weak self] _ in self?.showInfo() }
    static func textIcon(_ label: String) -> UIImage {
        let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 18, weight: .semibold), .foregroundColor: UIColor.white]
        let text = label as NSString
        let measured = text.size(withAttributes: attributes)
        let size = CGSize(width: max(40, measured.width + 8), height: 34)
        return UIGraphicsImageRenderer(size: size).image { _ in
            text.draw(at: CGPoint(x: (size.width - measured.width) / 2, y: (size.height - measured.height) / 2), withAttributes: attributes)
        }.withRenderingMode(.alwaysTemplate)
    }
    static func redIcon() -> UIImage {
        let size = CGSize(width:40,height:34)
        return UIGraphicsImageRenderer(size:size).image { _ in
            let text = "RED" as NSString
            let attributes: [NSAttributedString.Key:Any] = [.font:UIFont.systemFont(ofSize:18,weight:.semibold),.foregroundColor:UIColor.white]
            let measured = text.size(withAttributes:attributes)
            text.draw(at:CGPoint(x:(size.width-measured.width)/2,y:(size.height-measured.height)/2),withAttributes:attributes)
        }.withRenderingMode(.alwaysTemplate)
    }
    func configureMenus(isLive: Bool) {
        guard liveMenus != isLive || playerController.transportBarCustomMenuItems.isEmpty else { return }
        liveMenus = isLive
        applyMenuItems()
    }
    private func applyMenuItems() {
        statsAction.state = statsOverlay.enabled ? .on : .off
        playerController.transportBarCustomMenuItems = liveMenus ? [fromStartAction, liveAction, redAction, infoAction, statsAction]
                                                                 : [infoAction, statsAction]
    }
    // Personal build: a toggleable stats panel for the video feed (remembered between programmes).
    private let statsOverlay = PlaybackStatsOverlay()
    lazy var statsAction = UIAction(title: "Stats", image: UIImage(systemName: "chart.bar.xaxis")) { [weak self] _ in
        guard let self else { return }
        self.statsOverlay.enabled.toggle()
        self.applyMenuItems()
    }
    private func showAdditionalStreams() {
        guard liveMenus, presentedViewController == nil, !infoVisible else { return }
        backExitArmed = false
        let menu = UIAlertController(title:"Additional streams",message:nil,preferredStyle:.actionSheet)
        for stream in AdditionalLiveStream.all {
            menu.addAction(UIAlertAction(title:stream.title,style:.default) { [weak self, weak menu] _ in
                menu?.dismiss(animated:true) { self?.chooseAdditional?(stream) }
            })
        }
        menu.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.backExitArmed = false
        })
        present(menu,animated:true)
    }
    func reportAdditionalError(_ message: String?, id:UUID) {
        guard let message else { lastAdditionalError = nil; return }
        guard id != lastAdditionalError, viewIfLoaded?.window != nil else { return }
        lastAdditionalError = id
        let alert = UIAlertController(title:"Additional stream unavailable",message:message,preferredStyle:.alert)
        alert.addAction(UIAlertAction(title:"OK",style:.default))
        if let presented = presentedViewController {
            presented.dismiss(animated:true) { [weak self] in self?.present(alert,animated:true) }
        } else { present(alert,animated:true) }
    }
    init(badge: PlayerQualityOverlay) {
        self.badge = badge
        super.init(nibName: nil, bundle: nil)

    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        addChild(playerController)
        let playerView = playerController.view!
        playerView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(playerView)
        NSLayoutConstraint.activate([playerView.leadingAnchor.constraint(equalTo: view.leadingAnchor), playerView.trailingAnchor.constraint(equalTo: view.trailingAnchor), playerView.topAnchor.constraint(equalTo: view.topAnchor), playerView.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
        playerController.didMove(toParent: self)
        badge.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(badge)
        NSLayoutConstraint.activate([badge.leadingAnchor.constraint(equalTo: view.leadingAnchor), badge.trailingAnchor.constraint(equalTo: view.trailingAnchor), badge.topAnchor.constraint(equalTo: view.topAnchor), badge.bottomAnchor.constraint(equalTo: view.bottomAnchor)])
        badge.align(with: playerController.unobscuredContentGuide)
        statsOverlay.attach(to: view, player: { [weak self] in self?.playerController.player })
        addChild(infoController)
        view.addSubview(infoController.view)
        infoController.view.isHidden = true
        infoController.didMove(toParent: self)
        let input = UITapGestureRecognizer(target: self, action: #selector(nonBackInteraction))
        input.allowedPressTypes = [UIPress.PressType.upArrow, .downArrow, .leftArrow, .rightArrow, .select, .playPause].map { NSNumber(value: $0.rawValue) }
        input.cancelsTouchesInView = false; input.delaysTouchesBegan = false; input.delaysTouchesEnded = false
        input.delegate = self
        view.addGestureRecognizer(input)
        let back = PlayerBackGesture(target: self, action: #selector(backPressed(_:)))
        back.minimumPressDuration = 0
        back.allowedPressTypes = [NSNumber(value: UIPress.PressType.menu.rawValue)]
        back.cancelsTouchesInView = true; back.delaysTouchesBegan = false; back.delaysTouchesEnded = false
        back.delegate = self; backGesture = back
        // Register on the window while this player is visible, so AVKit’s
        // reparented Info/focus views cannot bypass the Back handler.
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let backGesture { view.window?.addGestureRecognizer(backGesture) }
    }
    override func viewWillDisappear(_ animated: Bool) {
        // Leaving the player: drop our preference so tvOS returns to the format chosen in
        // Settings > Video and Audio > Format on this Apple TV (nothing here assumes a particular rate).
        DisplayMatcher.shared.reset()
        super.viewWillDisappear(animated)
    }
    override func viewDidDisappear(_ animated: Bool) {
        if let backGesture { backGesture.view?.removeGestureRecognizer(backGesture) }
        super.viewDidDisappear(animated)
    }

    // MARK: Match Content
    // AVPlayerViewController only switches the display mode itself when it owns the screen; here it is embedded,
    // so DisplayMatcher (driven by PlaybackModel, before playback starts) owns the display preference instead.
    func matchDisplay(to player: AVPlayer) {
        playerController.appliesPreferredDisplayCriteriaAutomatically = false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer !== backGesture && otherGestureRecognizer !== backGesture
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer === backGesture
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        infoController.view.frame = CGRect(x: 80, y: view.bounds.height - 340, width: max(1, view.bounds.width - 160), height: 300)
    }
    private func showInfo() {
        infoVisible = true; backExitArmed = false
        infoController.view.isHidden = false
        badge.alpha = 0; badge.setControlsVisible(false)
        setNeedsFocusUpdate(); updateFocusIfNeeded()
    }
    private func hideInfo() {
        infoVisible = false; backExitArmed = true; infoHiddenAt = Date()
        infoController.view.isHidden = true
        badge.alpha = controlsVisible ? 1 : 0; badge.setControlsVisible(controlsVisible)
        setNeedsFocusUpdate(); updateFocusIfNeeded()
    }
    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        infoVisible ? [infoController] : [playerController]
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive press: UIPress) -> Bool {
        if gestureRecognizer !== backGesture, press.type == .select {
            // Note the press without claiming it: a recognised tap cancels the press for AVKit,
            // so the transport bar's own buttons (Watch from start, Live, RED, Info) never fired.
            nonBackInteraction()
            return false
        }
        if gestureRecognizer === backGesture, presentedViewController != nil {
            backExitArmed = true
            return false // Native Back dismisses the stream menu/error first.
        }
        if gestureRecognizer === backGesture, infoVisible || justClosedInfo { return true }   // keep the press away from AVKit
        if gestureRecognizer === backGesture, !backExitArmed, controlsVisible {
            // Leave the first press to AVKit. Do not tear down/recreate its
            // controls while it is closing Info; that can reopen the panel.
            backExitArmed = true
            backTrace("Back: native hide")
            return false
        }
        return true
    }
    @objc private func backPressed(_ gesture: PlayerBackGesture) {
        guard gesture.state == .began else { return }
        if infoVisible {
            backTrace("Back: hide Info")
            // Let the recogniser run to .ended so this press stays consumed. Toggling isEnabled here cancelled it
            // mid-press, UIKit then delivered the same Menu press onward and the full-screen player closed.
            hideInfo()
        } else if justClosedInfo {
            backTrace("Back: ignored right after closing Info")
        } else {
            backTrace("Back: exit")
            exitPlayer?()
        }
    }
    @objc private func nonBackInteraction() { backTrace("Other input"); backExitArmed = false }

}
private final class PlayerBackGesture: UILongPressGestureRecognizer {
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}
@MainActor private func backTrace(_ event: String) {
    #if DEBUG
    if ProcessInfo.processInfo.environment["BEEB_CONTINUE_INFO_TEST"] == "1" {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Back-events.txt")
        let previous = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try? (previous + event + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
    #endif
}
/// An app-owned Info card with fixed, bounded description layout. Avoids
/// AVInfoPanelExpandingSummaryView's TextKit truncation loop on physical tvOS.
final class ProgrammeInfoViewController: UIViewController {
        private let poster = UIImageView()
    private let heading = UILabel()
    private let synopsis = UILabel()
    private let footer = UILabel()
    private let scroll = ProgrammeInfoScrollView()
    private var artwork: Data?
    private var synopsisText = ""
    init() {
        super.init(nibName: nil, bundle: nil)
        title = "Info"
        preferredContentSize = CGSize(width: 1760, height: 300)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(white: 0.12, alpha: 0.95); view.layer.cornerRadius = 24; view.clipsToBounds = true
        poster.contentMode = .scaleAspectFill; poster.clipsToBounds = true
        poster.layer.cornerRadius = 12
        heading.font = .systemFont(ofSize: 28, weight: .semibold); heading.textColor = .white
        synopsis.font = .systemFont(ofSize: 24); synopsis.textColor = .lightGray; synopsis.numberOfLines = 0
        footer.font = .systemFont(ofSize: 23); footer.textColor = .white
        heading.accessibilityIdentifier = "ProgrammeInfoTitle"
        footer.accessibilityIdentifier = "ProgrammeInfoFooter"
        scroll.accessibilityIdentifier = "ProgrammeInfoDescription"
        scroll.addSubview(synopsis)
        for child in [poster, heading, scroll, footer] { view.addSubview(child) }
    }
    override var preferredFocusEnvironments: [UIFocusEnvironment] { [scroll] }
    func configure(model: PlaybackModel) {
        loadViewIfNeeded()
        let text = PlaybackInfoMetadata.synopsis(model.infoProgramme)
        if synopsisText != text { synopsisText = text; synopsis.text = text; scroll.contentOffset = .zero }
        let title = model.infoProgramme?.showTitle ?? model.displayTitle
        let subtitle = model.displaySubtitle
        heading.text = subtitle.isEmpty || title.contains(subtitle) ? title : "\(title) — \(subtitle)"
        let duration = model.player.currentItem?.duration.seconds ?? .nan
        let runtime = model.infoProgramme?.durationText ?? (duration.isFinite && duration > 0 ? "\(max(1, Int(ceil((duration - 0.5) / 60)))) min" : nil)
        footer.text = [model.infoProgramme?.firstBroadcast, runtime, model.qualityBadge].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  •  ")
        if artwork != model.infoArtwork {
            artwork = model.infoArtwork
            poster.image = artwork.flatMap { UIImage(data: $0) }
        }
        view.setNeedsLayout()
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = view.bounds.width
        guard width > 100 else { return }
        let hasArtwork = poster.image != nil
        let imageHeight = max(1, view.bounds.height - 40)
        let imageWidth = imageHeight * 16 / 9
        poster.frame = CGRect(x: 20, y: 20, width: hasArtwork ? imageWidth : 0, height: imageHeight)
        let left: CGFloat = hasArtwork ? imageWidth + 48 : 24
        let available = max(1, width - left - 24)
        heading.frame = CGRect(x: left, y: 18, width: available, height: 38)
        scroll.frame = CGRect(x: left, y: 65, width: available, height: max(40, view.bounds.height - 123))
        // UILabel is measured once at a concrete positive width, without a
        // UITextView, automatic expanding summary, or intrinsic-size constraints.
        let height = synopsis.sizeThatFits(CGSize(width: available, height: .greatestFiniteMagnitude)).height
        synopsis.frame = CGRect(x: 0, y: 0, width: available, height: max(1, height))
        scroll.contentSize = synopsis.frame.size
        footer.frame = CGRect(x: left, y: view.bounds.height - 45, width: available, height: 32)
    }
}
private final class ProgrammeInfoScrollView: UIScrollView {
    override var canBecomeFocused: Bool { true }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let limit = max(0, contentSize.height - bounds.height)
        if presses.contains(where: { $0.type == .downArrow }), contentOffset.y < limit {
            setContentOffset(CGPoint(x: 0, y: min(limit, contentOffset.y + 90)), animated: true); return
        }
        if presses.contains(where: { $0.type == .upArrow }), contentOffset.y > 0 {
            setContentOffset(CGPoint(x: 0, y: max(0, contentOffset.y - 90)), animated: true); return
        }
        super.pressesBegan(presses, with: event)
    }
}

final class PlayerQualityOverlay: UIView {
    #if DEBUG
    static var layoutPassCount = 0
    #endif
    private let label = QualityBadgeLabel()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let liveLabel = UILabel()
    private weak var guide: UILayoutGuide?
    private var subtitle = ""
    private var isLive = false
    private var controlsVisible = false
    private var displayLink: CADisplayLink?
    private var lastGuideFrame: CGRect?
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        label.font = .systemFont(ofSize: 21, weight: .semibold)
        label.textColor = .white
        label.layer.borderWidth = 1
        label.layer.borderColor = UIColor.white.cgColor
        label.layer.cornerRadius = 4
        label.clipsToBounds = true
        label.isHidden = true
        alpha = 0
        addSubview(label)
        titleLabel.font = .systemFont(ofSize: 57, weight: .bold)
        subtitleLabel.font = .systemFont(ofSize: 25, weight: .medium)
        liveLabel.font = .systemFont(ofSize: 21, weight: .bold)
        liveLabel.text = "LIVE"; liveLabel.backgroundColor = .systemRed
        liveLabel.layer.cornerRadius = 4; liveLabel.clipsToBounds = true
        liveLabel.textAlignment = .center
        for text in [titleLabel, subtitleLabel, liveLabel] {
            text.textColor = .white
            addSubview(text)
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func align(with guide: UILayoutGuide) {
        // Read AVKit geometry without constraining AVKit's animated layout guide.
        // Cross-hierarchy constraints can repeatedly invalidate the Info transition.
        self.guide = guide
        setNeedsLayout()
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateDisplayLink()
    }
    func setControlsVisible(_ visible: Bool) {
        controlsVisible = visible
        updateDisplayLink()
        setNeedsLayout()
    }
    private func updateDisplayLink() {
        if controlsVisible && window != nil {
            guard displayLink == nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(sampleGuide))
            link.add(to: .main, forMode: .common)
            displayLink = link
        } else {
            displayLink?.invalidate(); displayLink = nil
        }
    }
    private var guideFrame: CGRect {
        guard let guide, let owner = guide.owningView else { return bounds }
        return convert(guide.layoutFrame, from: owner)
    }
    @objc private func sampleGuide() {
        let frame = guideFrame
        guard frame != lastGuideFrame else { return }
        lastGuideFrame = frame
        setNeedsLayout()
    }
    func configure(quality: String?, title: String, subtitle: String, isLive: Bool) {
        guard label.text != quality || titleLabel.text != title || self.subtitle != subtitle || self.isLive != isLive else { return }
        label.text = quality; label.isHidden = quality == nil
        titleLabel.text = title; subtitleLabel.text = subtitle
        liveLabel.isHidden = !isLive
        self.subtitle = subtitle
        self.isLive = isLive
        setNeedsLayout()
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        #if DEBUG
        Self.layoutPassCount += 1
        #endif
        let frame = guideFrame
        let margin = max(32, bounds.width * 0.0433)
        let left = frame.minX + margin
        let liveWidth: CGFloat = isLive ? 96 : 0
        let badgeSize = label.intrinsicContentSize
        let available = max(0, frame.width * 0.7 - badgeSize.width - 14 - liveWidth)
        let subtitleWidth = min(subtitleLabel.intrinsicContentSize.width, available)
        let metadataY = frame.maxY - 157
        func place(_ view: UIView, _ rect: CGRect) {
            let rect = rect.integral
            if view.frame != rect { view.frame = rect }
        }
        place(titleLabel, CGRect(x: left, y: frame.maxY - 59 - titleLabel.intrinsicContentSize.height,
                                 width: max(0, bounds.width - left - margin), height: titleLabel.intrinsicContentSize.height))
        place(subtitleLabel, CGRect(x: left + liveWidth, y: metadataY - 15, width: subtitleWidth, height: 30))
        place(liveLabel, CGRect(x: left, y: metadataY - 15, width: 76, height: 30))
        place(label, CGRect(x: left + liveWidth + (subtitle.isEmpty ? 0 : subtitleWidth + 14),
                            y: metadataY - badgeSize.height / 2, width: badgeSize.width, height: badgeSize.height))
    }
}
private final class QualityBadgeLabel: UILabel {
    private let insets = UIEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: size.width + insets.left + insets.right, height: size.height + insets.top + insets.bottom)
    }
    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: insets)) }
}
struct PlaybackScreen: View {
    @ObservedObject var model: PlaybackModel
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        ZStack {
            NativePlayer(model: model, closeScreen: { model.stop(); dismiss() }).ignoresSafeArea()
            if model.starting && model.error == nil {
                // Shown from the moment the player opens until the picture starts; Back still leaves (and stops).
                VStack(spacing: 26) {
                    ProgressView().scaleEffect(1.5).padding(.bottom, 10)
                    Text(model.displayTitle).font(.system(size: 44, weight: .bold)).lineLimit(2).multilineTextAlignment(.center)
                    if !model.displaySubtitle.isEmpty, model.displaySubtitle != model.displayTitle {
                        Text(model.displaySubtitle).font(.system(size: 28)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Text(model.status).font(.system(size: 24)).foregroundStyle(.secondary).lineLimit(1)
                }.frame(maxWidth: 1300).padding(60)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // Opaque, so the system player's own spinner and blue backdrop don't show through underneath.
                    .background(Color.beebBackground.ignoresSafeArea())
                    .allowsHitTesting(false).accessibilityElement(children: .combine)
            }
            if let error = model.error {
                VStack(spacing: 24) {
                    Text(error).foregroundStyle(.orange).frame(maxWidth: 850)
                    Button("Close player") { dismiss() }
                    Text("Or press Back.").font(.system(size: 22)).foregroundStyle(.secondary)
                }.padding(35).background(.black.opacity(0.9)).cornerRadius(16)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .beebLaunchLive)) { _ in model.stop(); dismiss() }
        .onChange(of: phase) { _, value in
            if value != .active { model.checkpoint() }
            if value == .background { model.sceneEnteredBackground() }
            if value == .active { model.sceneBecameActive() }
        }
    }
}

#if DEBUG
struct PlayerLayoutValidationView: View {
    @Environment(\.scenePhase) private var phase
    @State private var started = false
    @StateObject private var model = PlaybackModel(sourceResolver: { _, _ in
        guard let raw = ProcessInfo.processInfo.environment["BEEB_PLAYER_URL"], let url = URL(string: raw) else { throw BBCError.message("Missing local test video") }
        return PlaybackSource(url: url, requested1080: false)
    })
    var body: some View {
        PlaybackScreen(model: model).task(id: phase) {
            guard phase == .active, !started else { return }; started = true
            var programme = Programme(id: "p0000001", title: "Playback layout check", summary: "A local playback fixture used to check native programme information.", image: nil, version: "", guidance: "Test guidance.")
            if ProcessInfo.processInfo.environment["BEEB_PLAYER_INFO_STRESS"] == "1" {
                programme = Programme(id: "p0000001", title: "Playback Info stress check", summary: String(repeating: "This is a long programme synopsis for testing the native Info card, expanded description and remote navigation during continuous playback. ", count: 30), image: nil, version: "", guidance: "Test guidance.")
            }
            programme.episodeSubtitle = "Local test clip"
            programme.durationText = "20 secs"; programme.firstBroadcast = "1 Mar 2022"; programme.firstBroadcastDateTime = "2022-03-01T00:00:00.000Z"
            if ProcessInfo.processInfo.environment["BEEB_PLAYER_LIVE_LAYOUT"] == "1",
               let raw = ProcessInfo.processInfo.environment["BEEB_PLAYER_URL"], let url = URL(string: raw) {
                model.startLiveLayoutValidation(url: url)
            } else { model.start(programme) {} }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            let metadata = model.player.currentItem?.externalMetadata ?? []
            let info = try? await metadata.first { $0.identifier == .commonIdentifierDescription }?.load(.stringValue)
            let values: [String: Any] = ["info": info ?? "", "metadataCount": metadata.count, "status": model.status, "error": model.error ?? "", "quality": model.qualityBadge ?? "", "time": model.player.currentTime().seconds.isFinite ? model.player.currentTime().seconds : 0]
            let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Player-state-validation.json")
            if let data = try? JSONSerialization.data(withJSONObject: values) { try? data.write(to: file, options: .atomic) }
            if ProcessInfo.processInfo.environment["BEEB_PLAYER_INFO_STRESS"] == "1" {
                for tick in 1...180 {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled else { return }
                    let pulse: [String: Any] = ["tick": tick, "time": model.player.currentTime().seconds.isFinite ? model.player.currentTime().seconds : 0, "layoutPasses": PlayerQualityOverlay.layoutPassCount, "error": model.error ?? ""]
                    if let data = try? JSONSerialization.data(withJSONObject: pulse) { try? data.write(to: file.deletingLastPathComponent().appendingPathComponent("Info-heartbeat.json"), options: .atomic) }
                }
            }
        }
    }
}
#endif

#if DEBUG
struct ResumeInfoValidationView: View {
    @StateObject private var history = WatchHistory(defaults: UserDefaults(suiteName: "BeebResumeInfoRegression")!)
    @StateObject private var catalogue = CatalogueStore()
    @StateObject private var library = Library(defaults: UserDefaults(suiteName: "BeebResumeInfoRegressionLibrary")!)
    var body: some View {
        VStack {
            Text("Resume Info regression").font(.title)
            ContinueWatchingRow(catalogue: catalogue, library: library)
        }.padding(60).environmentObject(history)
        .task {
            var programme = Programme(id: "p0000001", title: "Resume Info Test", summary: "A short cached episode description with no MORE button.", image: nil, version: "", guidance: nil)
            programme.episodeSubtitle = "Episode 1"; programme.firstBroadcast = "1 March 2022"
            programme.firstBroadcastDateTime = "2022-03-01T00:00:00Z"; programme.durationText = "3 mins"
            let episode = CatalogueEpisode(programme: programme, subtitle: "Episode 1", duration: "3 mins", sliceID: "test", seriesTitle: "Series 1")
            history.update(episode: episode, show: nil, next: nil, position: 12, duration: 180)
        }
    }
}
#endif

#if DEBUG
/// Screenshot harness uses downloaded BBC metadata and a local video fixture.
/// It is excluded from Release builds and never resolves a BBC media stream.
struct ReviewPlaybackView: View {
    @State private var playing = false
    @StateObject private var model = PlaybackModel(sourceResolver: { _, _ in
        guard let raw = ProcessInfo.processInfo.environment["BEEB_PLAYER_URL"], let url = URL(string: raw) else { throw BBCError.message("Missing review video") }
        return PlaybackSource(url: url, requested1080: false)
    })
    var body: some View {
        Button("Play review clip") {
            Task { @MainActor in
                let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("review-episode.json")
                guard let data = try? Data(contentsOf: file), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let raw = (root["episodes"] as? [[String: Any]])?.first,
                      let episode = try? CatalogueAPI.episode(raw) else { return }
                model.start(episode.programme) { playing = true }
            }
        }.fullScreenCover(isPresented: $playing, onDismiss: { model.stop() }) { PlaybackScreen(model: model) }
    }
}
#endif
#endif // !os(macOS)

#if os(tvOS)
/// Match Content: switch the Apple TV to the programme's frame rate before playback starts, so any blank screen
/// while the TV changes mode happens on the loading screen (and at most once).
/// 1. Rate: FRAME-RATE from BBC's master playlist, else from the playlist handed to the player (live and Beeb-built
///    playlists state it), else 50 Hz (UK content is almost always 25 or 50 fps).
/// 2. Apply it with a matching SDR/HLG format and wait for the switch to finish.
/// 3. Once playing, measure the real frame rate and switch again only if it disagrees (e.g. a 24 fps film).
/// Nothing happens unless Settings > Video and Audio > Match Content is on; leaving the player hands the display
/// back to the format chosen in Settings.
@MainActor final class DisplayMatcher {
    static let shared = DisplayMatcher()
    private var appliedRate: Float?
    var requestedRate: Float? { appliedRate }
    private var confirmTask: Task<Void, Never>?

    private var window: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
    }

    func prepare(for source: PlaybackSource) async {
        confirmTask?.cancel()
        guard let window, window.avDisplayManager.isDisplayCriteriaMatchingEnabled else { return }
        var stated = source.frameRate.map { Float($0) }
        if stated == nil { stated = await Self.statedRate(in: source.url)?.rate }
        let rate = stated.flatMap(Self.standardFrameRate) ?? 50   // BBC states FRAME-RATE in its master playlists
        // Back pressed while the rate was being looked up: the player has already reset the display; don't switch it.
        guard !Task.isCancelled else { return }
        guard let format = Self.format(height: source.requestedHeight ?? 1080, hlg: source.videoRange == "HLG") else { return }
        apply(AVDisplayCriteria(refreshRate: rate, formatDescription: format), rate: rate, in: window)
        // Hold playback until the TV has switched, so the opening seconds aren't lost behind a blank screen.
        try? await Task.sleep(nanoseconds: 300_000_000)
        var waited = 0
        while window.avDisplayManager.isDisplayModeSwitchInProgress, waited < 60 {
            try? await Task.sleep(nanoseconds: 100_000_000); waited += 1
        }
    }

    func confirm(item: AVPlayerItem) {
        confirmTask?.cancel()
        confirmTask = Task { [weak self] in
            var previous: Float = 0
            for _ in 0..<60 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { return }
                guard let video = item.tracks.first(where: { $0.assetTrack?.mediaType == .video }), let track = video.assetTrack else { continue }
                let fps = video.currentVideoFrameRate
                defer { previous = fps }
                // Start-up readings are meaningless (e.g. 10 fps): wait for two agreeing, plausible readings.
                guard (20...65).contains(fps), abs(fps - previous) < 0.5, let measured = Self.standardFrameRate(fps) else { continue }
                if let applied = self.appliedRate, Self.displayRate(applied) == Self.displayRate(measured) { return }
                guard let window = self.window, window.avDisplayManager.isDisplayCriteriaMatchingEnabled,
                      let format = try? await track.load(.formatDescriptions).first, !Task.isCancelled else { return }
                self.apply(AVDisplayCriteria(refreshRate: measured, formatDescription: format), rate: measured, in: window)
                return
            }
        }
    }

    func reset() {
        confirmTask?.cancel(); confirmTask = nil
        appliedRate = nil
        window?.avDisplayManager.preferredDisplayCriteria = nil
    }

    private func apply(_ criteria: AVDisplayCriteria, rate: Float, in window: UIWindow) {
        window.avDisplayManager.preferredDisplayCriteria = criteria
        appliedRate = rate
    }

    /// Nearest broadcast/film frame rate, or nil if the measurement isn't close to any of them.
    static func standardFrameRate(_ measured: Float) -> Float? {
        let rates: [Float] = [23.976, 24, 25, 29.97, 30, 50, 59.94, 60]
        guard let best = rates.min(by: { abs($0 - measured) < abs($1 - measured) }), abs(best - measured) < 1.0 else { return nil }
        return best
    }

    /// The display mode a content rate ends up in: 25 fps plays at 50 Hz and 30 at 60, so 50 and 25 need no
    /// second switch.
    static func displayRate(_ rate: Float) -> Float {
        switch rate {
        case 24.9...25.1: return 50
        case 29.9...29.98: return 59.94
        case 29.99...30.1: return 60
        default: return rate
        }
    }

    /// FRAME-RATE of the first variant in a master playlist, if the URL serves one.
    static func statedRate(in url: URL) async -> (rate: Float, line: String)? {
        var request = URLRequest(url: url); request.timeoutInterval = 3
        guard let (data, _) = try? await URLSession.shared.data(for: request), data.count < 2_000_000 else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        for line in text.components(separatedBy: .newlines) where line.hasPrefix("#EXT-X-STREAM-INF:") {
            guard let range = line.range(of: "FRAME-RATE=") else { continue }
            let value = line[range.upperBound...].prefix { $0.isNumber || $0 == "." }
            if let rate = Float(value) { return (rate, line) }
        }
        return nil
    }

    /// A stand-in video format so the TV can switch before the first frame: H.264/SDR (BT.709) or HEVC/HLG
    /// (BT.2020), at the requested height.
    static func format(height: Int, hlg: Bool) -> CMFormatDescription? {
        let h = height > 0 ? height : 1080
        let w = h >= 2160 ? 3840 : h >= 1080 ? 1920 : 1280
        let extensions: [CFString: Any] = hlg ? [
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_2020,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020,
        ] : [
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
        ]
        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: nil, codecType: hlg ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                                       width: Int32(w), height: Int32(h), extensions: extensions as CFDictionary,
                                       formatDescriptionOut: &format)
        return format
    }
}

/// Personal build: a panel of live stats for the playing stream (toggled from the player's Stats menu button).
@MainActor final class PlaybackStatsOverlay {
    private static let key = "BeebStatsOverlay"
    private let label = UILabel()
    private weak var host: UIView?
    private var player: () -> AVPlayer? = { nil }
    private var timer: Task<Void, Never>?
    private var formatItem: ObjectIdentifier?
    private var videoFormat = "…", audioFormat = "…"

    var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: Self.key) }
        set { UserDefaults.standard.set(newValue, forKey: Self.key); update() }
    }

    func attach(to view: UIView, player: @escaping () -> AVPlayer?) {
        host = view; self.player = player
        label.numberOfLines = 0
        label.font = .monospacedSystemFont(ofSize: 22, weight: .medium)
        label.textColor = .white
        label.backgroundColor = UIColor.black.withAlphaComponent(0.65)
        label.layer.cornerRadius = 10; label.clipsToBounds = true
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -60),
                                     label.topAnchor.constraint(equalTo: view.topAnchor, constant: 40),
                                     label.widthAnchor.constraint(lessThanOrEqualToConstant: 760)])
        update()
    }

    private func update() {
        label.isHidden = !enabled
        timer?.cancel(); timer = nil
        guard enabled else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled, let self {
                await self.refresh()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func refresh() async {
        guard let host else { return }
        host.bringSubviewToFront(label)
        guard let player = player(), let item = player.currentItem else { label.text = "  No stream  "; return }
        if formatItem != ObjectIdentifier(item) { formatItem = ObjectIdentifier(item); videoFormat = "…"; audioFormat = "…" }
        let tracks = item.tracks
        let video = tracks.first { $0.assetTrack?.mediaType == .video }
        let audio = tracks.first { $0.assetTrack?.mediaType == .audio }
        if videoFormat == "…", let track = video?.assetTrack, let f = try? await track.load(.formatDescriptions).first { videoFormat = Self.describeVideo(f) }
        if audioFormat == "…", let track = audio?.assetTrack, let f = try? await track.load(.formatDescriptions).first { audioFormat = Self.describeAudio(f) }

        let size = item.presentationSize
        let h = Int(size.height.rounded()), w = Int(size.width.rounded())
        let badge = PlaybackPolicy.badge(height: h, videoRange: nil) ?? "-"
        let fps = video?.currentVideoFrameRate ?? 0
        let manager = host.window?.avDisplayManager
        let display = DisplayMatcher.shared.requestedRate.map { String(format: "%.3g Hz requested", $0) } ?? "device default"
        let event = item.accessLog()?.events.last
        func mbps(_ bits: Double?) -> String { guard let bits, bits > 0 else { return "-" }; return String(format: "%.1f Mb/s", bits / 1_000_000) }
        let now = item.currentTime().seconds
        let ahead = item.loadedTimeRanges.map(\.timeRangeValue).first { $0.start.seconds <= now && now <= $0.end.seconds }
            .map { max(0, $0.end.seconds - now) } ?? 0
        var variant = "-"
        if let uri = event?.uri, let range = uri.range(of: "video=[0-9]+", options: .regularExpression) { variant = String(uri[range]) }
        let lines = [
            "Picture  \(w)x\(h) (\(badge))  \(fps > 0 ? String(format: "%.2f fps", fps) : "- fps")",
            "Video    \(videoFormat)",
            "Display  \(display)\(manager?.isDisplayModeSwitchInProgress == true ? ", switching…" : "")",
            "         Match Content \(manager?.isDisplayCriteriaMatchingEnabled == true ? "on" : "off")",
            "Variant  \(mbps(event?.indicatedBitrate)) advertised  \(variant)",
            "Network  \(mbps(event?.observedBitrate)) throughput",
            "Bitrate  \(mbps(event?.averageVideoBitrate)) video avg",
            String(format: "Buffer   %.0f s ahead", ahead),
            "Frames   \(event.map { String($0.numberOfDroppedVideoFrames) } ?? "-") dropped  \(event.map { String($0.numberOfStalls) } ?? "-") stalls",
            "Audio    \(audioFormat)",
        ] + PlaybackStartup.lines
        label.text = "\n" + lines.map { "  " + $0 + "  " }.joined(separator: "\n") + "\n"
    }

    private static func fourCC(_ code: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }
        return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "?"
    }
    static func describeVideo(_ f: CMFormatDescription) -> String {
        let codec: String
        switch CMFormatDescriptionGetMediaSubType(f) {
        case kCMVideoCodecType_H264: codec = "H.264"
        case kCMVideoCodecType_HEVC: codec = "HEVC"
        default: codec = fourCC(CMFormatDescriptionGetMediaSubType(f))
        }
        let transfer = CMFormatDescriptionGetExtension(f, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
        let range = transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) ? "HLG"
                  : transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) ? "PQ (HDR10)" : "SDR"
        return "\(codec), \(range)"
    }
    static func describeAudio(_ f: CMFormatDescription) -> String {
        guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(f)?.pointee else { return "-" }
        let codec: String
        switch asbd.mFormatID {
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2: codec = "AAC"
        case kAudioFormatAC3: codec = "Dolby Digital"
        case kAudioFormatEnhancedAC3: codec = "Dolby Digital Plus"
        default: codec = fourCC(asbd.mFormatID)
        }
        return "\(codec), \(asbd.mChannelsPerFrame) ch, \(Int(asbd.mSampleRate / 1000)) kHz"
    }
}
#endif

