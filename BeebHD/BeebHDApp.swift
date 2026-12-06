// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

@main struct BeebHDApp: App {
    init() {
        // Artwork comes through AsyncImage, which uses the shared URL cache; the default is tiny, so pictures
        // reloaded (grey flicker) whenever a row scrolled back or a page reopened.
        URLCache.shared = URLCache(memoryCapacity: 64 * 1024 * 1024, diskCapacity: 400 * 1024 * 1024)
    }
    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.environment["BEEB_REVIEW_PLAYER"] == "1" { ReviewPlaybackView().preferredColorScheme(.dark) }
            else if ProcessInfo.processInfo.environment["BEEB_CONTINUE_INFO_TEST"] == "1" { ResumeInfoValidationView().preferredColorScheme(.dark) }
            else if ProcessInfo.processInfo.environment["BEEB_PLAYER_LAYOUT"] == "1" { PlayerLayoutValidationView().preferredColorScheme(.dark) }
            else if ProcessInfo.processInfo.environment["BEEB_UHD_LAYOUT"] == "1" { UHDLayoutValidationView().preferredColorScheme(.dark) }
            else if ProcessInfo.processInfo.environment["BEEB_IDENTITY_VALIDATE"] == "1" { IdentityValidationView().preferredColorScheme(.dark) }
            else if ProcessInfo.processInfo.environment["BEEB_EXTRAS_VALIDATE"] == "1" { ExtrasValidationView().preferredColorScheme(.dark) }
            else if ProcessInfo.processInfo.environment["BEEB_PROGRESS_VALIDATE"] == "1" { ProgressValidationView().preferredColorScheme(.dark) }
            else if ["detail", "history", "programme"].contains(ProcessInfo.processInfo.environment["BEEB_UI_PREVIEW"] ?? "") { HistoryLayoutValidationView().preferredColorScheme(.dark) }
            else if ProcessInfo.processInfo.environment["BEEBHD_UHD_VALIDATE"] == "1" { UHDValidationView().preferredColorScheme(.dark) }
            else { HomeView().preferredColorScheme(.dark) }
            #else
            HomeView().preferredColorScheme(.dark)
            #endif
        }
    }
}
extension Color {
    /// The app's one background colour (dark purple). Every page and sheet sits on it, opaque, and artwork fades into it.
    static let beebBackground = Color(red: 0.035, green: 0.015, blue: 0.055)
}
extension View {
    /// Opaque app background for a full-screen page or sheet, so the system blur of the screen underneath never shows through.
    func beebPageBackground() -> some View {
        background(Color.beebBackground.ignoresSafeArea()).presentationBackground(Color.beebBackground)
    }
}
// title always; synopsis only on the focused card (like the official app).
struct ProgrammeCard: View {
    let programme: Programme
    /// Watched episodes get a WATCHED mark and dimmed artwork; part-watched ones a progress line.
    var progress: EpisodeProgress? = nil
    @Environment(\.isFocused) private var focused
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgrammeThumbnail(url: programme.image, uhd: programme.uhdListed == true, hdr: programme.hdrListed == true)
                .opacity(progress?.completed == true && !focused ? 0.55 : 1)
                .overlay(alignment: .topLeading) {
                    if progress?.completed == true {
                        CardBadge(text: "WATCHED", systemImage: "checkmark", background: Color(red: 0.12, green: 0.55, blue: 0.27)).padding(10)
                    } else if programme.leavingSoon {
                        CardBadge(text: "LEAVING SOON", foreground: .black, background: .orange).padding(10)
                    }
                }
                .overlay(alignment: .bottom) {
                    if let progress, !progress.completed, progress.fraction > 0.02 {
                        GeometryReader { geometry in
                            ZStack(alignment: .leading) {
                                Rectangle().fill(.white.opacity(0.3))
                                Rectangle().fill(Color.pink).frame(width: geometry.size.width * progress.fraction)
                            }
                        }.frame(height: 6).clipShape(Capsule()).padding(.horizontal, 10).padding(.bottom, 10)
                    }
                }
                .accessibilityValue(progress?.completed == true ? "Watched" : progress.map { $0.fraction > 0.02 ? "\(Int($0.fraction * 100))% watched" : "" } ?? "")
                .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
            Text(programme.episodeSubtitle ?? programme.title).cardTitle().lineLimit(1)
                .foregroundStyle(focused ? Color.white : Color.white.opacity(0.75)).padding(.top, 8)
            let meta = programme.metadataLine
            if !meta.isEmpty {
                Text(meta).cardDetail().foregroundStyle(programme.leavingSoon ? Color.orange : Color.secondary).lineLimit(1)
            }
            Text(programme.summary).font(.system(size: 22)).foregroundStyle(.secondary).lineLimit(2)
                .frame(maxWidth: .infinity, minHeight: 56, maxHeight: 56, alignment: .topLeading)
                .opacity(focused ? 1 : 0)
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
    }
}
struct DetailView: View {
    @StateObject private var state = DetailViewState()
    let programme: Programme
    var show: CatalogueShow? = nil
    @ObservedObject var library: Library
    /// Start playing as soon as the sheet opens (Play/Pause pressed on an episode card).
    var playImmediately = false
    @StateObject private var playback = PlaybackModel()
    @EnvironmentObject private var history: WatchHistory
    @Environment(\.dismiss) private var dismiss
    private var details: Programme { state.fresh ?? programme }
    @FocusState private var playFocused: Bool
    @State private var expanded = false
    private func clock(_ seconds: Double) -> String {
        let t = max(0, Int(seconds))
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
    /// Same artwork at backdrop size (BBC image URLs carry the size in the path).
    private var backdropURL: URL? {
        guard let url = details.image ?? programme.image else { return nil }
        let text = url.absoluteString
        for small in ["/640x360/", "/960x540/"] where text.contains(small) {
            return URL(string: text.replacingOccurrences(of: small, with: "/1920x1080/")) ?? url
        }
        return url
    }
    /// channel · first broadcast · duration · days left
    private var metadata: [(String, Bool)] {
        var parts = [(String, Bool)]()
        if let channel = show?.channel, !channel.isEmpty { parts.append((channel, false)) }
        if let aired = Programme.parseDate(details.firstBroadcastDateTime ?? programme.firstBroadcastDateTime) {
            parts.append(("First shown " + aired.formatted(date: .abbreviated, time: .omitted), false))
        }
        if let duration = details.durationText ?? programme.durationText, !duration.isEmpty { parts.append((duration, false)) }
        let timed = details.availableUntil != nil ? details : programme
        if timed.leavingSoon { parts.append((timed.daysLeftText.map { "LEAVING SOON · " + $0 } ?? "LEAVING SOON", true)) }
        else if let left = timed.daysLeftText { parts.append((left, false)) }
        return parts
    }
    var body: some View {
        let resume = history.resumePosition(for: programme.id)
        let watched = history.progress(for: programme.id)?.completed == true
        ZStack(alignment: .bottomLeading) {
            // Artwork as a backdrop on the right, fading into the background so the text stays readable.
            // The artwork itself is masked (no dark layer over it), then a scrim of the background colour keeps the text area near-solid.
            Color.beebBackground.ignoresSafeArea()
            GeometryReader { geometry in
                AsyncImage(url: backdropURL) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: { Color.clear }
                .frame(width: geometry.size.width * 0.62, height: geometry.size.height)
                .clipped()
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .white, location: 0.55)],
                                     startPoint: .leading, endPoint: .trailing))
                .mask(LinearGradient(stops: [.init(color: .white, location: 0), .init(color: .white, location: 0.6), .init(color: .clear, location: 1)],
                                     startPoint: .top, endPoint: .bottom))
                .frame(maxWidth: .infinity, alignment: .trailing)
            }.ignoresSafeArea()
            LinearGradient(stops: [.init(color: .beebBackground, location: 0), .init(color: .beebBackground, location: 0.45),
                                   .init(color: .beebBackground.opacity(0), location: 0.8)],
                           startPoint: .leading, endPoint: .trailing).ignoresSafeArea()
            LinearGradient(stops: [.init(color: .beebBackground.opacity(0), location: 0.35), .init(color: .beebBackground.opacity(0.85), location: 1)],
                           startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 14) {
                Text(programme.showTitle ?? programme.title).font(.system(size: 54, weight: .bold)).lineLimit(2)
                if let subtitle = programme.episodeSubtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 30, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack(spacing: 14) {
                    if details.uhdListed == true { UHDListedBadge(hdr: details.hdrListed == true) }
                    ForEach(Array(metadata.enumerated()), id: \.offset) { index, part in
                        if index > 0 { Text("·").foregroundStyle(.secondary) }
                        Text(part.0).foregroundStyle(part.1 ? Color.orange : Color.secondary)
                            .fontWeight(part.1 ? .bold : .regular)
                    }
                }.font(.system(size: 24)).lineLimit(1)
                // medium synopsis, inline More/Less for the long one fetched on open.
                let shortText = programme.summary
                let longText = details.summary.count > shortText.count ? details.summary : shortText
                Text(expanded ? longText : shortText).font(.system(size: 26)).foregroundStyle(.white.opacity(0.88))
                    .lineLimit(expanded ? 14 : 4).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 1000, alignment: .leading)
                    .animation(.easeOut(duration: 0.2), value: expanded)
                if longText.count > shortText.count + 30 {
                    Button(expanded ? "Less" : "More") { expanded.toggle() }.buttonStyle(TextLinkButtonStyle())
                }
                if details.uhdListed == true && !UHDIdentityVault.isConfigured {
                    Text("Choose Enable BBC UHD in Settings to set up 4K playback. Until then, this episode will play in HD.")
                        .font(.system(size: 22)).foregroundStyle(.secondary)
                }
                if let guidance = programme.guidance, !guidance.isEmpty {
                    Label(guidance, systemImage: "exclamationmark.triangle.fill").font(.system(size: 22)).foregroundStyle(.orange)
                }
                if let error = playback.error { Text(error).foregroundStyle(.orange).font(.system(size: 22)) }
                else if playback.loading { Text(playback.status).font(.system(size: 22)).foregroundStyle(.secondary) }
                HStack(spacing: 20) {
                    Button {
                        playback.start(programme, history: history, show: show) { state.playing = true }
                    } label: {
                        HStack(spacing: 12) {
                            if playback.loading { ProgressView() } else { Image(systemName: "play.fill") }
                            Text(playback.loading ? "Finding stream…" : resume > 0 ? "Resume \(clock(resume))" : "Play")
                        }
                    }.buttonStyle(PrimaryPlayButtonStyle()).focused($playFocused).disabled(playback.loading)
                        .accessibilityLabel(playback.loading ? "Finding the best stream" : "Play at the best available quality")
                    if !playback.loading, resume > 0 {
                        Button { playback.start(programme, history: history, show: show, restart: true) { state.playing = true } } label: {
                            Label("Start over", systemImage: "arrow.counterclockwise")
                        }
                    }
                    if !playback.loading {
                        Button { history.setWatched(programme.id, !watched) } label: {
                            Label(watched ? "Watched" : "Mark watched", systemImage: watched ? "checkmark.circle.fill" : "checkmark.circle")
                        }.accessibilityLabel(watched ? "Watched. Select to mark unwatched" : "Mark watched")
                    }
                    if playback.loading { Button("Cancel") { playback.stop() } }
                    if let show { ProgrammeBookmarkButton(show: show, library: library) }
                }.buttonStyle(OutlinedActionButtonStyle()).padding(.top, 10)
            }
            .frame(maxWidth: 1100, alignment: .leading)
            .padding(.horizontal, 80).padding(.vertical, 60)   // tvOS safe area
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)   // content fills the pop-up
        .beebPageBackground()
        .defaultFocus($playFocused, true)
        .onExitCommand { dismiss() }
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.environment["BEEB_UI_PREVIEW"] == "detail" { return }
            #endif
            if playImmediately, !playback.loading, !state.playing {
                // The player now opens as soon as playback starts; give this sheet a moment to finish appearing
                // first (presenting over a sheet mid-transition can fail). Not if it was closed or failed meanwhile.
                playback.start(programme, history: history, show: show) {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        if playback.loading || playback.player.currentItem != nil { state.playing = true }
                    }
                }
            }
            state.fresh = try? await PlaybackExtrasAPI().programme(programme.id)
        }
        .fullScreenCover(isPresented: $state.playing, onDismiss: { playback.stop() }) { PlaybackScreen(model: playback) }
        .onDisappear { if !state.playing { playback.stop() } }
    }
}
@MainActor final class DetailViewState: ObservableObject {
    @Published var playing = false
    @Published var fresh: Programme?
}
struct UHDListedBadge: View {
    var hdr = false
    var body: some View {
        CardBadge(text: "4K").accessibilityLabel("BBC lists a 4K version")
    }
}
/// The two card widths used by every row and grid: ordinary cards, and the larger hero / On now card.
enum CardMetrics {
    static let row: CGFloat = 380
    static let hero: CGFloat = 640
}
/// One badge style for every card (4K, WATCHED, LEAVING SOON, ON NOW): a small bold capsule, 10 pt in from a
/// corner of the artwork. Status badges sit top left, 4K top right.
struct CardBadge: View {
    let text: String
    var systemImage: String? = nil
    var foreground: Color = .white
    var background: Color = .black.opacity(0.8)
    var body: some View {
        HStack(spacing: 6) {
            if let systemImage { Image(systemName: systemImage) }
            Text(text)
        }.font(.system(size: 17, weight: .bold)).foregroundStyle(foreground)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(background, in: Capsule())
    }
}
extension Text {
    /// The title style for every card.
    func cardTitle() -> Text { font(.system(size: 26, weight: .semibold)) }
    /// The smaller secondary line under a card title.
    func cardDetail() -> Text { font(.system(size: 21)) }
}

/// Clear action buttons retain the pink mark's contrast; focus uses a stronger
/// white outline, keeping all buttons the same height even when focused.
struct OutlinedActionButtonStyle: ButtonStyle {
    var square = false
    func makeBody(configuration: Configuration) -> some View {
        OutlinedActionSurface(content: configuration.label, pressed: configuration.isPressed, square: square)
    }
}
// focused = solid white + dark text + lift; unfocused = faint fill.
private struct OutlinedActionSurface<Content: View>: View {
    let content: Content
    let pressed: Bool
    let square: Bool
    @Environment(\.isFocused) private var focused
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        // tvOS-sized labels: one line, same height as the Play button, so a row of actions lines up.
        content.font(.system(size: 26, weight: .semibold)).foregroundStyle(focused ? Color.black : Color.white)
            .lineLimit(1).minimumScaleFactor(0.85)
            .padding(.horizontal, square ? 0 : 30).frame(width: square ? 66 : nil, height: 66)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(focused ? Color.white : Color.white.opacity(0.1)))
            .scaleEffect(pressed ? 0.97 : focused ? 1.06 : 1)
            .shadow(color: .black.opacity(focused ? 0.45 : 0), radius: 16, y: 8)
            .opacity(enabled ? 1 : 0.4)
            .animation(.easeOut(duration: 0.15), value: focused)
            .focusEffectDisabled()
    }
}
/// the main Play button.
struct PrimaryPlayButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        PrimaryPlaySurface(content: configuration.label, pressed: configuration.isPressed)
    }
}
private struct PrimaryPlaySurface<Content: View>: View {
    let content: Content
    let pressed: Bool
    @Environment(\.isFocused) private var focused
    var body: some View {
        content.font(.system(size: 28, weight: .semibold)).foregroundStyle(.white)
            .lineLimit(1).fixedSize()   // never truncate "Resume 1:02:03"
            .padding(.horizontal, 32).frame(minWidth: 220, minHeight: 66)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.pink.opacity(focused ? 1 : 0.5)))
            .scaleEffect(pressed ? 0.97 : focused ? 1.08 : 1)
            .shadow(color: .pink.opacity(focused ? 0.55 : 0), radius: 22, y: 6)
            .animation(.easeOut(duration: 0.15), value: focused)
            .focusEffectDisabled()
    }
}

extension View {
    /// Long-press (hold Select) menu shared by programme cards: save or remove the programme.
    func programmeMenu(_ show: CatalogueShow, library: Library) -> some View {
        contextMenu {
            Button(library.contains(show) ? "Remove from Saved" : "Save programme",
                   systemImage: library.contains(show) ? "bookmark.slash" : "bookmark") { library.toggle(show) }
        }
    }
}
struct ProgrammeBookmarkButton: View {
    let show: CatalogueShow
    @ObservedObject var library: Library
    var body: some View {
        Button { library.toggle(show) } label: {
            Image(systemName: library.contains(show) ? "bookmark.fill" : "bookmark")
                .font(.system(size: 26, weight: .semibold))
        }.buttonStyle(OutlinedActionButtonStyle(square: true))
            .accessibilityLabel(library.contains(show) ? "Remove saved programme" : "Save programme")
    }
}

// small text link (More/Less).
struct TextLinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { TextLinkSurface(content: configuration.label) }
}
private struct TextLinkSurface<Content: View>: View {
    let content: Content
    @Environment(\.isFocused) private var focused
    var body: some View {
        content.font(.system(size: 24, weight: .semibold)).textCase(.uppercase)
            .foregroundStyle(focused ? Color.black : Color.pink)
            .padding(.horizontal, 18).padding(.vertical, 8)
            .background(Capsule().fill(focused ? Color.white : Color.clear))
            .scaleEffect(focused ? 1.06 : 1).animation(.easeOut(duration: 0.15), value: focused)
            .focusEffectDisabled()
    }
}
// series selector tile (pink bar under the selected series).
struct SeriesTabStyle: ButtonStyle {
    var selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        SeriesTabSurface(content: configuration.label, selected: selected, pressed: configuration.isPressed)
    }
}
private struct SeriesTabSurface<Content: View>: View {
    let content: Content
    let selected: Bool
    let pressed: Bool
    @Environment(\.isFocused) private var focused
    var body: some View {
        content.font(.system(size: 30, weight: .semibold))
            .foregroundStyle(focused ? Color.black : Color.white.opacity(selected ? 1 : 0.7))
            .padding(.horizontal, 44).frame(minWidth: 240, minHeight: 88)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(focused ? Color.white : Color.black.opacity(0.5)))
            .overlay(alignment: .bottom) {
                if selected { Capsule().fill(Color.pink).frame(height: 6).padding(.horizontal, 4).offset(y: 3) }
            }
            .scaleEffect(pressed ? 0.97 : focused ? 1.05 : 1)
            .shadow(color: .black.opacity(focused ? 0.4 : 0), radius: 12, y: 6)
            .animation(.easeOut(duration: 0.15), value: focused)
            .focusEffectDisabled()
    }
}
